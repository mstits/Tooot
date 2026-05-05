/*
 *  NextGenTracker (LegacyTracker 2026)
 *  Copyright (c) 2026. All rights reserved.
 *
 *  Timeline — UI sync loop and transport controller.
 *
 *  Concurrency contract:
 *    • All methods are @MainActor.
 *    • sequencerSnapshot.didSet no longer writes to AudioEngine.songData directly
 *      (that was the data race).  Instead it calls renderNode.swapSnapshot(), which
 *      does a single atomic pointer exchange — safe from any thread.
 *    • syncEngineToUI() reads from sharedStatePtr (a plain C struct of Int32/Float),
 *      which are naturally atomic on arm64 aligned word stores.
 */

import Foundation
import ToooT_Core
import ToooT_Plugins
import SwiftUI
import Combine

private final class TimerContainer: @unchecked Sendable {
    var cancellable: AnyCancellable?
    func invalidate() { cancellable?.cancel(); cancellable = nil }
}

@MainActor
public final class Timeline {
    private let state: PlaybackState
    internal weak var audioEngine: AudioEngine?
    internal weak var renderNode:   AudioRenderNode?   // for atomic snapshot swap
    public let hostManager = AUv3HostManager()
    private let timerContainer = TimerContainer()
    private var lastBPM: Int = 0

    /// Set by ProjectToooTApp on launch; fired every 60 s of real time to write
    /// an autosave snapshot. Decoupled from the 30 Hz UI sync loop so the
    /// MADWriter IO cost never lands on a rendering frame.
    public var onAutosaveTick: (() -> Void)?

    /// Called when BPM changes mid-playback so the host can update the MIDI clock rate.
    public var onBPMChange: ((Int) -> Void)?

    private var lastAutosaveTime: TimeInterval = Date().timeIntervalSinceReferenceDate

    public init(state: PlaybackState, engine: AudioEngine, renderNode: AudioRenderNode? = nil) {
        self.state      = state
        self.audioEngine = engine
        self.renderNode  = renderNode

        // Kick AUv3 plugin discovery off the main thread. The scan can take
        // 1–3 s on a cold AVAudioUnitComponentManager cache; doing it lazily
        // here means cold launch isn't blocked. UI sees an empty plugin list
        // for a moment, then populated once the Task finishes.
        Task.detached(priority: .utility) { [hostManager] in
            await hostManager.discoverPluginsAsync()
        }

        // UI state throttling: Pipeline published engine metrics through Combine throttle
        timerContainer.cancellable = Timer.publish(every: 0.016, on: .main, in: .common)
            .autoconnect()
            .throttle(for: .seconds(0.033), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in
                guard let self else { return }
                self.syncEngineToUI()

                // Autosave cadence: 60 s of wall-clock time.
                let now = Date().timeIntervalSinceReferenceDate
                if now - self.lastAutosaveTime >= 60.0 {
                    self.lastAutosaveTime = now
                    self.onAutosaveTick?()
                }
            }
    }

    deinit { timerContainer.invalidate() }

    // MARK: - Transport

    public func play() {
        guard let engine = audioEngine else { return }
        renderNode?.resetForPlayback()
        state.isPlaying = true
        engine.sharedStatePtr.pointee.isPlaying = 1
    }

    public func stop() {
        state.isPlaying = false
        if let engine = audioEngine {
            engine.sharedStatePtr.pointee.isPlaying         = 0
            engine.sharedStatePtr.pointee.currentEngineRow  = 0
            engine.sharedStatePtr.pointee.currentOrder      = 0
            engine.sharedStatePtr.pointee.samplesProcessed  = 0
            // Don't reset currentPattern — preserve user's editing position
        }
        state.currentEngineRow = 0
        state.currentUIRow     = 0
        state.currentOrder     = 0
        // Note: intentionally NOT resetting currentPattern so user stays on editing position
    }

    // MARK: - Snapshot publishing

    /// Atomically hands the current sequencer + instrument data to the render thread.
    /// Called whenever sequencerSnapshot or any instrument changes.
    public func publishSnapshot() {
        // Promote any session-grid launches whose quantized atBeat has been
        // reached. Runs at UI tick rate (~30 Hz) so the longest a launch waits
        // beyond its quantized boundary is one tick — well under the typical
        // bar duration at any project tempo.
        if let grid = state.sessionGrid {
            _ = grid.advanceLaunches(nowBeat: Beats(currentProjectBeat()))
        }

        // Sync UI dict to RT slab before publishing (safe to index 0...255)
        for (id, inst) in state.instruments {
            if id >= 0 && id < 256 {
                state.instrumentBank[id] = inst
            }
        }

        renderNode?.swapSnapshot(SongSnapshot(
            events:      state.sequencerData.events,
            instruments: state.instrumentBank,
            orderList:   state.orderList,
            songLength:  state.songLength,
            volEnv:      state.volEnvEnabledPtr,
            panEnv:      state.panEnvEnabledPtr,
            pitchEnv:    state.pitchEnvEnabledPtr,
            arrangement: state.arrangement,
            sessionLive: Self.buildSessionLive(from: state.sessionGrid),
            takeLanes:   Self.buildTakeLanes(from: state.takeLanes)))

        // PlaybackState.automationLanes uses BezierAutomationLane (UI-editor type).
        // Convert to the Core lane type that the render evaluator consumes:
        // parameter → targetID, time → beat, value → Float, controlPoint origin →
        // linear curve (anything else → sCurve).
        var perChannel: [Int: [ToooT_Core.AutomationLane]] = [:]
        for (ch, uiLanes) in state.automationLanes {
            perChannel[ch] = uiLanes.map { ui -> ToooT_Core.AutomationLane in
                var core = ToooT_Core.AutomationLane(targetID: ui.parameter)
                for p in ui.points {
                    core.setPoint(beat: p.time, value: Float(p.value),
                                  curveOut: p.controlPoint == .zero ? .linear : .sCurve)
                }
                return core
            }
        }
        renderNode?.swapAutomationSnapshot(AutomationSnapshot.build(from: perChannel))
    }

    /// Engine playhead in project beats (4 rows = 1 beat in tracker convention).
    private func currentProjectBeat() -> Double {
        guard let engine = audioEngine else { return 0 }
        let s = engine.sharedStatePtr.pointee
        let absRow = Int(s.currentPattern) * 64 + Int(s.currentEngineRow)
        return Double(absRow) / 4.0
    }

    /// Builds per-channel comp-region snapshots. A lane with no regions and
    /// no active take is dropped; an active take with no regions becomes a
    /// single full-duration region anchored at its `startBeat`. Takes
    /// without a cached `bankOffset` produce zero-length regions which the
    /// engine ignores — caller should `cacheInBank` after recording.
    static func buildTakeLanes(from lanes: [Int: TakeLane]) -> [TakeLaneSnapshot]? {
        var out: [TakeLaneSnapshot] = []
        for (ch, lane) in lanes {
            var regions: [TakeLaneSnapshot.Region] = []
            if !lane.regions.isEmpty {
                for r in lane.regions {
                    guard let take = lane.takes.first(where: { $0.id == r.takeID }) else { continue }
                    regions.append(TakeLaneSnapshot.Region(
                        startBeat: r.startBeat,
                        endBeat:   r.endBeat,
                        bankOffset: take.bankOffset ?? 0,
                        bankLength: take.bankLength
                    ))
                }
            } else if let take = lane.activeTake, take.bankLength > 0 {
                let dur = Double(take.bankLength) / max(1, take.sampleRate) * 2.0 // beats at 120 BPM as default
                regions.append(TakeLaneSnapshot.Region(
                    startBeat: take.startBeat,
                    endBeat:   take.startBeat + dur,
                    bankOffset: take.bankOffset ?? 0,
                    bankLength: take.bankLength
                ))
            }
            if !regions.isEmpty {
                out.append(TakeLaneSnapshot(channel: ch, regions: regions))
            }
        }
        return out.isEmpty ? nil : out
    }

    /// Builds a render-thread-safe snapshot from the SessionGrid's mutable
    /// `livePlayback` + `liveSinceBeat` maps. Each live cell becomes one
    /// `SessionLiveSnapshot.Cell` keyed by tracker channel; the engine
    /// treats it as a looping clip override on that channel.
    static func buildSessionLive(from grid: SessionGrid?) -> SessionLiveSnapshot? {
        guard let grid, !grid.livePlayback.isEmpty else { return nil }
        var cells: [SessionLiveSnapshot.Cell] = []
        for (col, row) in grid.livePlayback {
            guard let cell = grid.cell(row: row, col: col), let clip = cell.clip else { continue }
            let since = grid.liveSinceBeat[col] ?? 0
            cells.append(SessionLiveSnapshot.Cell(
                channel: col,
                liveSinceBeat: since,
                loopBeats: max(0.001, clip.duration.value),
                kind: clip.kind,
                sourceIndex: clip.sourceIndex,
                sourceLength: clip.sourceLength,
                gainLinear: clip.gainLinear,
                midiEvents: clip.midiEvents
            ))
        }
        return SessionLiveSnapshot(cells: cells)
    }
    
    // MARK: - Tempo Overrides
    
    public func setBPM(_ bpm: Int) {
        state.bpm = bpm
        if let engine = audioEngine {
            engine.sharedStatePtr.pointee.bpm = Int32(bpm)
        }
        if bpm != lastBPM {
            lastBPM = bpm
            onBPMChange?(bpm)
        }
    }
    
    public func setTicksPerRow(_ ticks: Int) {
        state.ticksPerRow = ticks
        if let engine = audioEngine {
            engine.sharedStatePtr.pointee.ticksPerRow = Int32(ticks)
        }
    }

    // MARK: - UI sync (30 Hz poll)

    /// Host accessor — set by AudioHost so syncEngineToUI can drive plugin
    /// parameter automation at UI tick rate (~30 Hz).
    public weak var audioHost: AudioHost?

    private func syncEngineToUI() {
        renderNode?.processDeallocations()
        // Plugin-parameter automation: walk PlaybackState lanes, evaluate at
        // the current normalized beat, write to the matching AUParameter.
        // Native engine params (volume / pan / send / bus / master) are
        // automated on the audio thread by AudioRenderNode.applyAutomation;
        // plugin-tree params live at UI rate where AUParameter.setValue is
        // documented thread-safe.
        if let host = audioHost,
           !host.pluginParamRegistry.isEmpty,
           !state.automationLanes.isEmpty {
            let totalRows = max(1, state.songLength * 64)
            let beatNorm = Double(state.fractionalRow + Float(state.currentEngineRow + state.currentPattern * 64)) / Double(totalRows)
            host.applyPluginAutomation(lanes: state.automationLanes, beatNormalized: beatNorm)
        }
        guard let engine = audioEngine else { return }

        // ── Push UI values → engine shared state ────────────────────────────
        engine.sharedStatePtr.pointee.masterVolume        = Float(state.masterVolume)
        engine.sharedStatePtr.pointee.isStereoWideEnabled = state.isStereoWideEnabled ? 1 : 0
        engine.sharedStatePtr.pointee.isReverbEnabled     = state.isReverbEnabled ? 1 : 0
        engine.sharedStatePtr.pointee.isMetronomeEnabled  = state.isMetronomeEnabled ? 1 : 0
        engine.sharedStatePtr.pointee.isMasterLimiterEnabled = state.isMasterLimiterEnabled ? 1 : 0
        engine.sharedStatePtr.pointee.sidechainChannel = Int32(state.sidechainChannel)
        engine.sharedStatePtr.pointee.sidechainAmount = state.sidechainAmount
        if !state.isPlaying {
            // Only push UI values when stopped — engine owns these during playback
            engine.sharedStatePtr.pointee.bpm         = Int32(state.bpm)
            engine.sharedStatePtr.pointee.ticksPerRow = Int32(state.ticksPerRow)
        } else {
            // Read engine values back so UI reflects in-song tempo changes
            let eb = Int(engine.sharedStatePtr.pointee.bpm)
            if state.bpm != eb { state.bpm = eb }
            let et = Int(engine.sharedStatePtr.pointee.ticksPerRow)
            if state.ticksPerRow != et { state.ticksPerRow = et }
            if state.bpm != lastBPM { lastBPM = state.bpm; onBPMChange?(state.bpm) }
        }

        // ── Pull atomic values ← engine shared state ─────────────────────────
        let es = engine.sharedStatePtr.pointee
        
        // Only update observable properties if they've actually changed to minimize AttributeGraph pressure
        if state.currentOrder != Int(es.currentOrder) { state.currentOrder = Int(es.currentOrder) }
        if state.currentEngineRow != Int(es.currentEngineRow) { state.currentEngineRow = Int(es.currentEngineRow) }
        // Only sync pattern from engine during playback — don't clobber manual Tab navigation
        if state.isPlaying && Int(es.currentPattern) != state.currentPattern {
            state.currentPattern = Int(es.currentPattern)
            state.textureInvalidationTrigger += 1
        }
        
        // Threshold guards: avoid invalidating @Observable observers when values haven't meaningfully changed.
        let newPeak = es.peakLevel
        if abs(state.peakLevel - newPeak) > 0.01 { state.peakLevel = newPeak }
        let newVox = Int(es.activeVoices)
        if state.activeVoices != newVox { state.activeVoices = newVox }

        let pos     = es.playheadPosition
        let newFrac = pos.isFinite ? max(0, min(1, pos - Float(Int(pos)))) : 0
        if abs(state.fractionalRow - newFrac) > 0.001 {
            state.fractionalRow = newFrac
        }

        if state.currentUIRow != state.currentEngineRow {
            state.currentUIRow = state.currentEngineRow
        }

        // algSeed: poll each row boundary and update so NeuralIntelligenceView can react
        let newSeed = es.algSeed
        if state.algSeed != newSeed { state.algSeed = newSeed }

        // ── Automation & Mute/Solo matrix ──────────────────────────────────────
        // Writes go directly to engine pointers — zero SwiftUI overhead.
        let patternPos = Double(state.currentEngineRow) / 64.0 + Double(newFrac) / 64.0
        let anySolo = state.anySolo

        // Only iterate channels with active automation (avoids kMaxChannels dict lookups when empty).
        for (i, lanes) in state.automationLanes {
            for lane in lanes {
                let v = Float(lane.evaluate(at: patternPos))
                if lane.parameter == "Volume"  { state.channelVolumesPtr[i] = v }
                else if lane.parameter == "Panning" { state.channelPansPtr[i] = v }
            }
        }

        // Volume/pan/MIDI pointer writes.
        if let node = renderNode {
            for i in 0..<kMaxChannels {
                let muted = (state.channelMutesPtr[i] != 0) || (anySolo && state.channelSolosPtr[i] == 0)
                node.channelVolumesPtr[i]  = muted ? 0.0 : state.channelVolumesPtr[i]
                node.channelPansPtr[i]     = state.channelPansPtr[i]
                node.midiEnabledPtr[i]     = state.midiChannelsPtr[i]
            }
        }
    }
}
