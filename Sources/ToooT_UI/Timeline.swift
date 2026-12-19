/*
 *  PROJECT ToooT (ToooT_UI)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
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
import AppKit
import UniformTypeIdentifiers
import ToooT_Core
import ToooT_IO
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
    /// Fingerprint of `state.automationLanes` at the last automation-snapshot
    /// publish — see the fingerprint check in syncEngineToUI.
    private var lastAutomationFingerprint = ""

    /// Set by ProjectToooTApp on launch; fired every 60 s of real time to write
    /// an autosave snapshot. Decoupled from the 30 Hz UI sync loop so the
    /// MADWriter IO cost never lands on a rendering frame.
    public var onAutosaveTick: (() -> Void)?

    /// Called when BPM changes mid-playback so the host can update the MIDI clock rate.
    public var onBPMChange: ((Int) -> Void)?

    private var lastAutosaveTime: TimeInterval = Date().timeIntervalSinceReferenceDate
    /// Registration token for the "SaveDocument" (⌘S) observer — removed in deinit.
    /// Written once in init and read only in deinit, so no access can overlap.
    nonisolated(unsafe) private var saveObserverToken: (any NSObjectProtocol)?

    public init(state: PlaybackState, engine: AudioEngine, renderNode: AudioRenderNode? = nil) {
        self.state      = state
        self.audioEngine = engine
        self.renderNode  = renderNode

        // File ▸ Save (⌘S). ProjectToooTApp's menu posts "SaveDocument"; this
        // Timeline — one per open document window, already holding the
        // PlaybackState and the host — runs the same NSSavePanel + MADWriter
        // flow as the workspace toolbar's save icon. (TrackerWorkspace owns the
        // toolbar copy of that flow and is outside the session-ui edit scope;
        // it should converge on this method when its owner next touches it.)
        //
        // D-90 routing: per-window surfaces — and now app-menu/app-scope
        // palette commands, resolved through WindowDocumentRegistry — post
        // with `object` = the target window's AudioHost.instanceID; this
        // observer answers only its own instance's posts. `object == nil`
        // stays a legacy/global broadcast (no mapped window at post time).
        saveObserverToken = NotificationCenter.default.addObserver(
            forName: NSNotification.Name("SaveDocument"), object: nil, queue: .main
        ) { [weak self] note in
            let target = note.object as? UUID
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let routed = target {
                    guard routed == self.audioHost?.instanceID else { return }
                }
                self.saveDocument()
            }
        }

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

    deinit {
        timerContainer.invalidate()
        if let token = saveObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Transport

    /// True between `pause()` and `resume()`/`play()`/`stop()`. Lets the UI
    /// distinguish paused (Space resumes) from stopped (Space starts fresh):
    /// both states have `state.isPlaying == false`, but only paused still has
    /// engine row/order/voice state worth continuing from.
    public private(set) var isPaused = false

    public func play() {
        guard let engine = audioEngine else { return }
        // An offline export owns the shared RenderResources while it runs (the
        // export render loops execute off the MainActor, so this method can
        // now be reached mid-bounce); resetForPlayback would deactivate the
        // export's voices mid-pass. Play stays a no-op until the export's
        // live-render restore lowers the gate.
        guard audioHost?.isExportInProgress != true else { return }
        renderNode?.resetForPlayback()
        state.isPlaying = true
        isPaused = false
        engine.sharedStatePtr.pointee.isPlaying = 1
    }

    /// Pauses playback while keeping the playhead. Deliberately does NOT call
    /// `audioHost?.stop()`: AudioOutputUnitStop kills the render block entirely,
    /// so ringing voice tails would be cut off and resume would require
    /// `AudioOutputUnitStart` (AudioHost.start). Instead the render block keeps
    /// running and only the engine's `isPlaying` gate drops — tails ring out
    /// naturally and `resume()` picks up exactly where the engine left off (row
    /// state lives in the engine's shared state and is never touched here).
    /// `stop()` remains the full reset (playhead → row 0, engine transport
    /// gate dropped) — it also never stops the output unit.
    public func pause() {
        guard audioEngine != nil, state.isPlaying else { return }
        state.isPlaying = false
        isPaused = true
        audioEngine?.sharedStatePtr.pointee.isPlaying = 0
        // Deliberately preserve currentEngineRow / currentOrder /
        // samplesProcessed — that IS the pause — and deliberately do not
        // stop the output unit (see doc comment above).
    }

    /// Resumes from `pause()`. Unlike `play()` this must NOT call
    /// `resetForPlayback()` — that would zero the tick accumulator and kill
    /// still-ringing voices, turning the pause into a restart — and must not
    /// touch the host: the output unit was never stopped.
    public func resume() {
        guard let engine = audioEngine, isPaused else { return }
        isPaused = false
        state.isPlaying = true
        engine.sharedStatePtr.pointee.isPlaying = 1
    }

    public func stop() {
        state.isPlaying = false
        isPaused = false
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
        // stop() rewinds the playhead to order 0 / row 0, so launch boundaries
        // quantized from the previous position no longer describe the next
        // boundary — drop them (SessionGridView's per-column stop drops its
        // column's pending the same way).
        state.sessionGrid?.pendingLaunches.removeAll()
    }

    // MARK: - Document save (⌘S)

    /// File ▸ Save — same flow as the workspace toolbar's save icon:
    /// NSSavePanel → MADWriter with the live plugin states and sample bank.
    /// Also updates the document URL so a subsequent save round-trips in place
    /// (the toolbar flow never did this — see the contract note in
    /// ProjectToooTApp's File menu).
    @MainActor
    public func saveDocument() {
        let panel = NSSavePanel()
        // UTType(exportedAs:) only resolves once LaunchServices has registered
        // the bundle's exported UTI (com.tooot.ToooT.mad — see bundle.sh), so
        // it fails in unbundled `swift run` sessions. Fall back to the
        // filename-extension type, the same pattern TrackerUI/TrackerWorkspace
        // use for .mad.
        let madType = (try? UTType(exportedAs: "com.tooot.ToooT.mad"))
            ?? UTType(filenameExtension: "mad")!
        panel.allowedContentTypes = [madType]
        panel.nameFieldStringValue = state.songTitle
        guard panel.runModal() == .OK, let url = panel.url else { return }

        // Snapshot the events slab into private memory BEFORE detaching the
        // writer task. `state.sequencerData.events` is the LIVE slab: grid
        // edits mutate it on the main actor while the write runs, and a
        // loadSong/newDocument during the write hands it to
        // AudioRenderNode.queueRawDeallocationGraced, whose epoch grace only
        // covers a single render block — the slow disk write would read freed
        // memory. The copy covers the ENTIRE 100-pattern slab — exactly
        // SequencerData's own allocation — because a document save must
        // preserve every pattern the user can navigate to and edit, not just
        // the ones a dispatch path references: the earlier sizing (the
        // SongSnapshot.reachableEventCount union of order-list entries,
        // arrangement .pattern-clip sourceIndexes and live session
        // .pattern-cell sourceIndexes) silently emptied any pattern edited
        // outside those paths, and the file then restored with that pattern's
        // data gone. MADWriter writes numPat = 100 for every ⌘S'd file and
        // derives the transport length from the order list, so the extra
        // (usually empty) patterns round-trip as empty rows. Worst case
        // (full slab) ~39 MB — acceptable for an explicit ⌘S; the detached
        // task deallocates it. (The 60 s autosave keeps a bounded copy — see
        // AudioHost.autosave's edited-pattern watermark.)
        //
        // Other captured state:
        //   • instruments — value-typed [Int: Instrument] copied here on the
        //     main actor; its SampleRegions are plain (offset, length) values.
        //   • sample bank — treated the way exportAudio treats it: the
        //     UnifiedSampleBank object is retained by the task so the slab
        //     stays alive, and MADWriter's region reads are accepted to race
        //     with live reserve()/edit traffic (a torn sample in a saved file,
        //     never memory unsafety — the slab itself is never reallocated).
        let count = kMaxChannels * 64 * 100
        let eventsCopy = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: count)
        memcpy(eventsCopy, state.sequencerData.events, count * MemoryLayout<TrackerEvent>.stride)

        let insts  = state.instruments
        let order  = state.orderList
        let len    = state.songLength
        let title  = state.songTitle
        // Transport snapshot so bpm/ticksPerRow round-trip (writer embeds them
        // in the TOOO trailer's "transport" key).
        let bpm    = Double(state.bpm)
        let ticks  = state.ticksPerRow
        // Plugin-state bag: the live AUv3 capture plus every
        // PlaybackState-owned export (see buildStateBag) — state.pluginStates
        // holds the arrangement / session payloads the views merge in, and
        // without this merge ⌘S silently dropped them.
        let states = Timeline.buildStateBag(from: state, hostStates: audioHost?.getPluginStates() ?? [:])
        let bank   = audioEngine?.sampleBank

        Task.detached(priority: .utility) {
            defer { eventsCopy.deallocate() }
            do {
                try MADWriter().write(events: eventsCopy, eventCount: count,
                                      instruments: insts, orderList: order,
                                      songLength: len, sampleBank: bank,
                                      songTitle: title, pluginStates: states,
                                      bpm: bpm, ticksPerRow: ticks, to: url)
            } catch {
                // Report the real outcome — a silently-failed save is worse
                // than no message (the user believes the file exists).
                let reason = error.localizedDescription
                Task { @MainActor in self.state.showStatus("Save FAILED: \(reason)") }
                return
            }
            // V25-3: documentURL/songTitle commit AFTER the write succeeded —
            // the old optimistic update stood even when the save failed, so a
            // failed ⌘S still re-targeted the document and a later save would
            // round-trip to the never-written URL.
            Task { @MainActor in
                self.state.documentURL = url
                self.state.songTitle = url.deletingPathExtension().lastPathComponent
                self.state.showStatus("Saved \(url.lastPathComponent)")
            }
        }
    }

    // MARK: - Snapshot publishing

    /// Builds the full render snapshot from live `PlaybackState` — the ONE
    /// path every publisher (UI tick, exports, freeze, take commit) must go
    /// through, so a snapshot can never drop a field the render thread
    /// consumes (arrangement clips, session-live cells, comp takes) or alias
    /// the live events slab the main actor keeps mutating.
    ///
    /// Syncs the UI instrument dict into the RT bank first (safe to index
    /// 0...255) — `SongSnapshot.init` copies the bank into snapshot-private
    /// storage, so the sync's only job is to make the copy see the current
    /// dict state. `copyEvents: true` gives the snapshot a private copy of
    /// the events slab's reachable span (see `EventSlabOwner`).
    ///
    /// Deliberately side-effect-free with respect to
    /// `state.eventsRepublishPending` (V9-1): the offline snapshot builds
    /// (exportAudio / exportStems / freezeChannel) come through here without
    /// publishing to the live engine, so a flag clear inside the builder let
    /// an offline build consume a pending edit's republish request. Clearing
    /// is the publishing caller's job — `publishSnapshot` and
    /// `AudioHost.republishRenderSnapshot` both clear AFTER their own swap.
    static func buildSongSnapshot(from state: PlaybackState) -> SongSnapshot {
        for (id, inst) in state.instruments {
            if id >= 0 && id < 256 {
                state.instrumentBank[id] = inst
            }
        }
        return SongSnapshot(
            events:      state.sequencerData.events,
            instruments: state.instrumentBank,
            orderList:   state.orderList,
            songLength:  state.songLength,
            volEnv:      state.volEnvEnabledPtr,
            panEnv:      state.panEnvEnabledPtr,
            pitchEnv:    state.pitchEnvEnabledPtr,
            arrangement: state.arrangement,
            sessionLive: Self.buildSessionLive(from: state.sessionGrid),
            takeLanes:   Self.buildTakeLanes(from: state.takeLanes),
            copyEvents:  true)
    }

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

        renderNode?.swapSnapshot(Self.buildSongSnapshot(from: state))
        // V9-1: the pending-republish flag is cleared HERE — after the swap
        // that consumes it — not inside the snapshot builder (see
        // buildSongSnapshot's doc). AudioHost.republishRenderSnapshot carries
        // the same caller-side clear for its own swap.
        state.eventsRepublishPending = false
        publishAutomationSnapshot()
    }

    /// Publishes ONLY the automation snapshot (V27-3). An automation drag with
    /// no pattern/session edit used to republish the full SongSnapshot pair —
    /// paying the events-span memcpy and the instrument-bank copy at up to
    /// 30 Hz just to refresh lanes. Callers that know only the lanes changed
    /// call this instead: the lane conversion and the atomic swap, nothing
    /// else. When the song content changed too, call `publishSnapshot()`,
    /// which swaps both (the song snapshot and this).
    public func publishAutomationSnapshot() {
        // PlaybackState.automationLanes uses BezierAutomationLane (UI-editor
        // type); coreLanes(from:) converts it into the Core lane type the
        // render evaluator consumes — the same conversion the TOOO-chunk
        // export uses, so rendered and saved lanes can never diverge.
        renderNode?.swapAutomationSnapshot(
            AutomationSnapshot.build(from: Self.coreLanes(from: state.automationLanes,
                                                          songLength: state.songLength)))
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

    /// Converts the UI editor's Bezier lanes (`PlaybackState.automationLanes`)
    /// into the Core lane type both the render evaluator and the TOOO-chunk
    /// export consume: parameter → targetID, time → beat, value → Float,
    /// zero control point → linear curve (anything else → sCurve).
    ///
    /// The editor stores `time` as a 0…1 fraction of the song while the
    /// engine evaluates lanes in project beats (4 rows = 1 beat), so `time`
    /// scales by `songLength * 64 / 4` beats. The `tempo.bpm` target consumes
    /// BPM values in [20, 999] (`AudioRenderNode.applyTarget` clamps there);
    /// every other target's editor value is already the engine's 0…1 range,
    /// so only tempo remaps.
    static func coreLanes(from uiLanes: [Int: [BezierAutomationLane]],
                          songLength: Int) -> [Int: [ToooT_Core.AutomationLane]] {
        let songLengthBeats = Double(max(1, songLength)) * 16.0
        var perChannel: [Int: [ToooT_Core.AutomationLane]] = [:]
        for (ch, lanes) in uiLanes {
            perChannel[ch] = lanes.map { ui -> ToooT_Core.AutomationLane in
                var core = ToooT_Core.AutomationLane(targetID: ui.parameter)
                for p in ui.points {
                    let value: Float = ui.parameter == "tempo.bpm"
                        ? Float(20.0 + p.value * 979.0)   // 0…1 editor fraction → BPM [20, 999]
                        : Float(p.value)
                    core.setPoint(beat: p.time * songLengthBeats, value: value,
                                  curveOut: p.controlPoint == .zero ? .linear : .sCurve)
                }
                return core
            }
        }
        return perChannel
    }

    /// Builds the complete TOOO-chunk state bag a save must carry: the live
    /// AUv3 host capture plus every PlaybackState-owned export — the feature
    /// payloads the views merge into `state.pluginStates` (arrangement,
    /// session grid), the scene bank, and the automation / CC lanes. A
    /// pluginStates key colliding with a live AUv3 capture keeps the fresh
    /// capture; the scene export of an empty bank adds no keys, and the
    /// automation / CC keys are only emitted when lanes exist, so re-saving
    /// a freshly loaded document never erases what the file already carries.
    /// Public so the UAT suite can exercise the same bag both save paths use.
    public static func buildStateBag(from state: PlaybackState, hostStates: [String: Data]) -> [String: Data] {
        var bag = hostStates
        bag.merge(state.pluginStates) { fresh, _ in fresh }
        bag.merge(state.sceneBank.exportAsPluginStateData()) { _, new in new }
        if !state.automationLanes.isEmpty {
            let bank = AutomationBank()
            for (_, lanes) in coreLanes(from: state.automationLanes, songLength: state.songLength) {
                for lane in lanes { bank.upsert(lane) }
            }
            bag.merge(bank.exportAsPluginStateData()) { _, new in new }
        }
        if !state.ccLanes.isEmpty, let data = try? JSONEncoder().encode(state.ccLanes) {
            bag["ccLanes"] = data
        }
        return bag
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
        // Autosave copy watermark: the editor's open pattern is where every
        // editing surface writes, so the highest pattern opened this session
        // bounds the span the 60 s autosave must copy — even when no dispatch
        // path (order list / arrangement / session) references it.
        audioHost?.notePatternVisited(state.currentPattern)
        // Slab content changed without an explicit publish since the last
        // tick (undo/redo's slab memcpy, script bridge writes — anything
        // that bumps textureInvalidationTrigger), or session-grid launches
        // are waiting on their quantized boundary. publishSnapshot builds
        // through buildSongSnapshot, which clears the pending flag, and its
        // advanceLaunches promotes launches whose boundary the playhead has
        // crossed into livePlayback, so one publish per tick both advances
        // the queue and hands the new live cells to the render thread.
        //
        // Re-anchor launches queued for beats the playhead can never sit on.
        // The transport occupies one half-open span per played pattern
        // (pattern p spans [p*16, p*16+16) — 1 pattern = 64 rows = 16 beats;
        // pattern 0 joins whenever the order list is shorter than songLength
        // or empty, because order indices past the list fall back to it), so
        // two kinds of pending can never promote at their queued beat:
        //
        //   • a boundary at or past the reachable ceiling (the highest
        //     span's upper bound) — the playhead wraps to a lower span at
        //     that moment, so it never crosses the boundary (V25-1's
        //     dropped paused single-pattern launch);
        //   • a boundary inside a skipped pattern's span after an order-list
        //     edit (V23-0) — the playhead jumps over the gap, then promotes
        //     the launch only many bars later with liveSinceBeat anchored in
        //     the skipped past, so the clip starts mid-loop while the entry
        //     holds this per-tick publish open the whole time.
        //
        // Launches quantize into a played pattern's span at source
        // (SessionGridView hands launchCell the playable spans), so entries
        // needing re-anchoring are ones stranded after queueing. Wrap
        // eligibility (product decision, V25-1): a stranded launch is not
        // dropped — it re-anchors to the first playable span that starts at
        // or after its queued beat, falling back to the song start (the
        // lowest playable span) when no span remains ahead, i.e. the launch
        // fires when playback wraps to the top. A boundary below the lowest
        // span is left alone: it promotes on the first playing publish once
        // the playhead passes it, so dropping or moving it would change
        // stopped-launch semantics.
        if let grid = state.sessionGrid, !grid.pendingLaunches.isEmpty {
            let length = max(0, state.songLength)
            var played = Set(state.orderList.prefix(length).map { max(0, $0) })
            if state.orderList.count < length || played.isEmpty {
                played.insert(0)
            }
            let spans = played.map { Double($0) * 16.0 ..< Double($0) * 16.0 + 16.0 }
            let lowestPlayableBeat = spans.map(\.lowerBound).min() ?? 0
            grid.pendingLaunches = grid.pendingLaunches.mapValues { pending in
                let at = pending.atBeat.value
                if at < lowestPlayableBeat || spans.contains(where: { $0.contains(at) }) {
                    return pending
                }
                let nextSpanStart = spans
                    .filter { $0.lowerBound >= at }
                    .map(\.lowerBound)
                    .min()
                return (row: pending.row, atBeat: Beats(nextSpanStart ?? lowestPlayableBeat))
            }
        }
        // Pendings gate the publish only while the transport advances: with
        // the playhead frozen (stopped / paused) a queued boundary cannot be
        // crossed, so the trigger would fire every tick without draining.
        // Queued launches survive pause and promote once playback resumes.
        let launchesPending = state.isPlaying
            && !(state.sessionGrid?.pendingLaunches.isEmpty ?? true)
        // Fingerprint the UI automation lanes: the editor (TrackerWorkspace)
        // mutates state.automationLanes directly without setting
        // eventsRepublishPending, and the engine is the single evaluator of
        // native channel lanes — a new, moved or dragged lane must reach
        // AudioRenderNode.applyAutomation within one tick, or the automated
        // channel sits at its last static mirror value until an unrelated
        // publish. The fingerprint covers every point's time/value/control
        // offset so drags republish too; one publish per tick maximum.
        var laneFingerprint = ""
        for (ch, lanes) in state.automationLanes.sorted(by: { $0.key < $1.key }) {
            laneFingerprint += "[\(ch)]"
            for lane in lanes {
                laneFingerprint += lane.parameter
                for p in lane.points {
                    laneFingerprint += "|\(p.time),\(p.value),\(p.controlPoint.x),\(p.controlPoint.y)"
                }
            }
        }
        // V27-3: split the republish. A song-content change (slab edit, pending
        // launch) needs the full pair; an automation-only change (a lane drag
        // with no pattern/session edit) needs only the automation swap —
        // republishing the full SongSnapshot here paid the events-span memcpy
        // and instrument-bank copy at up to 30 Hz during drags. Both branches
        // record the fingerprint so the next change is detected either way.
        let songPublishPending = state.eventsRepublishPending || launchesPending
        if songPublishPending {
            lastAutomationFingerprint = laneFingerprint
            publishSnapshot()
        } else if laneFingerprint != lastAutomationFingerprint {
            lastAutomationFingerprint = laneFingerprint
            publishAutomationSnapshot()
        }

        // D-92 (consumer wiring): the spatial drag writes
        // `state.channelPositions` and MetalSpatialRenderer reads it for
        // display — the PHASE scene never heard it. Publish the positions at
        // UI tick rate through the host-side producer
        // (AudioHost.publishSpatialPositions → SpatialManager.updateVoicePosition);
        // the render thread's half of the loop (node.spatialPush →
        // SpatialManager.pushAudio) is wired at host setup, so a dragged
        // channel is now both seen and heard. The decision documented in
        // AudioHost: spatialization stays in PHASE — the positional
        // render-path consumer (distance/pan law inside the mixer) rides the
        // unbuilt ChannelInsertSnapshot-family contract and is out of scope.
        if !state.channelPositions.isEmpty {
            audioHost?.publishSpatialPositions(state.channelPositions)
        }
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
        //
        // Skipped while an offline export is in progress: the detached export
        // task owns the render-side channel slabs then (exportStems solos one
        // channel at a time by rewriting engine.channelVolumesPtr — the same
        // memory node.channelVolumesPtr exposes) and the export render reads
        // them every block. Writing here would stomp the solo mask into the
        // running export; the UI mirror (state.channelVolumesPtr) is never
        // written from the render side, so the on-screen values stay truthful.
        if audioHost?.isExportInProgress != true {
            let anySolo = state.anySolo

            // Channels whose volume/pan the engine automates: lane parameters
            // are the engine's target IDs ("ch.<N>.volume" / "ch.<N>.pan") and
            // only lanes with points publish (the same filter
            // AutomationSnapshot.build applies). AudioRenderNode.applyAutomation
            // evaluates those lanes at every row boundary in project beats —
            // the single evaluation for native channel params — so the mirror
            // copy below must leave those RT values alone: writing the static
            // fader value over them 30×/s erased the automation mid-playback.
            var automatedVolumes = Set<Int>()
            var automatedPans    = Set<Int>()
            for (_, lanes) in state.automationLanes {
                for lane in lanes where !lane.points.isEmpty {
                    // V27-1: the ONE lane-ID grammar — the same parser the
                    // engine's compileTarget routes through — replaces the
                    // mirror's own `parts.count == 3` split, so a producer the
                    // engine rejects (wrong arity, trailing junk like
                    // "ch.5.volume.x", out-of-range channel) can no longer be
                    // accepted here and mirrored while the engine drops it.
                    switch AudioRenderNode.parseAutomationTarget(lane.parameter) {
                    case .channelVolume(let ch): automatedVolumes.insert(ch)
                    case .channelPan(let ch):    automatedPans.insert(ch)
                    default: break
                    }
                }
            }

            // Volume/pan/MIDI pointer writes. The mute kill still zeroes the
            // volume unconditionally — the engine has no mute state of its own
            // — only the unmuted mirror copy is skipped for automated channels.
            if let node = renderNode {
                for i in 0..<kMaxChannels {
                    let muted = (state.channelMutesPtr[i] != 0) || (anySolo && state.channelSolosPtr[i] == 0)
                    if muted {
                        node.channelVolumesPtr[i] = 0.0
                    } else if !automatedVolumes.contains(i) {
                        node.channelVolumesPtr[i] = state.channelVolumesPtr[i]
                    }
                    if !automatedPans.contains(i) {
                        node.channelPansPtr[i] = state.channelPansPtr[i]
                    }
                    node.midiEnabledPtr[i] = state.midiChannelsPtr[i]
                }
                // V27-0: publish the mute/solo matrix into the engine's
                // masks. The render paths gate the mix stage through
                // `isChannelAudible` AFTER the volume read, so an automation
                // lane writing a channel's volume can no longer resurrect a
                // muted channel within one row — the zero-write above only
                // held until the next automation write. Voices keep
                // processing, so un-mute resumes mid-note.
                node.publishMuteSolo(mutes: state.channelMutesPtr, solos: state.channelSolosPtr)
            }
        }

        // D-77: mirror the rack's master-EQ toggle into shared state every
        // tick. The wrapper's master chain reads `isMasterEQEnabled` each
        // block; before this mirror (plus `setMasterEQEnabled`, the
        // immediate write path) the flag had no writer and the EQ stage was
        // dead code.
        audioHost?.setMasterEQEnabled(state.isMasterEQEnabled)
    }
}
