/*
 *  PROJECT ToooT (ToooT_UI)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 */

import SwiftUI
import ToooT_Core
import AVFoundation

public struct HostedPlugin: Identifiable, @unchecked Sendable {
    public let id = UUID(); public let name: String; public let component: AudioComponentDescription; public var au: AUAudioUnit?
}

/// Owns the LIVE tracker-event slab — the single editing surface every UI
/// mutator writes in place on the main actor. The render thread never reads
/// it: `Timeline.publishSnapshot` hands the engine a `SongSnapshot` built
/// with `copyEvents: true`, whose private copy carries the slab's reachable
/// span, so in-place edits (including undo/redo's slab-wide memcpy) can
/// never tear a render-side read. Replacing `events` (project load /
/// newDocument) still publishes first and grace-frees the old slab.
public final class SequencerData: @unchecked Sendable {
    public var events: UnsafeMutablePointer<TrackerEvent>
    public init() { self.events = .allocate(capacity: kMaxChannels * 64 * 100); self.events.initialize(repeating: .empty, count: kMaxChannels * 64 * 100) }
    deinit { events.deallocate() }
}

@MainActor @Observable
public final class PlaybackState: @unchecked Sendable {
    public var isPlaying: Bool = false
    public var currentOrder: Int = 0
    /// Pattern the editor has on screen, 0…99. The write clamp is the source
    /// of truth for slab indexing: every raw `currentPattern * 64` index
    /// (PluginDialogs, Scripting, TrackerWorkspace, JITConsoleView) stays in
    /// range without per-site guards, because a `currentPattern` that was
    /// never out of range cannot be read out of range.
    public var currentPattern: Int = 0 {
        didSet {
            let clamped = currentPattern.clamped(to: 0...99)
            if clamped != currentPattern { currentPattern = clamped }
        }
    }
    public var currentEngineRow: Int = 0
    public var currentUIRow: Int = 0
    public var fractionalRow: Float = 0.0
    public var orderList: [Int] = [0]
    public var songLength: Int = 1
    
    public var selectedChannel: Int = 0
    public var selectedRow: Int = 0
    public var cursorX: Int = 0; public var cursorY: Int = 0; public var cursorCol: Int = 0 
    
    public var selectedInstrument: Int = 1
    public var activeTab: WorkbenchTab = .dashboard
    public enum InspectorMode { case instrument, channel, browser }; public var inspectorMode: InspectorMode = .instrument
    public func selectInstrument(_ id: Int) { selectedInstrument = id; inspectorMode = .instrument }
    public func selectChannel(_ id: Int) { selectedChannel = id; inspectorMode = .channel }
    
    public var browserPath: URL = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: "/")
    
    public var horizontalScrollX: Float = 0.0; public var xZoom: CGFloat = 1.0; public var draggedPointIndex: Int? = nil
    public var instruments: [Int: Instrument] = [:] { didSet { for (id, inst) in instruments { if id >= 0 && id < 256 { instrumentBank[id] = inst } } } }
    public var sequencerData = SequencerData()
    nonisolated(unsafe) public let instrumentBank: UnsafeMutablePointer<Instrument>
    
    public var peakLevel: Float = 0.0; public var activeVoices: Int = 0; public var algSeed: UInt32 = 0
    public var isRecording: Bool = false; public var recordedSamplesL: [Float] = []; public var recordedSamplesR: [Float] = []
    /// Per-channel take stacks. Each `TakeLane` owns the recorded passes
    /// for one channel. Replace mode clears the lane on each new record;
    /// overdub mode appends. Loop mode appends one take per loop pass.
    public var takeLanes: [Int: TakeLane] = [:]
    /// Linear arrangement (timeline of clips on tracks). Owned here so
    /// `Timeline.publishSnapshot` can thread it into `SongSnapshot` —
    /// without that, the render path's arrangement consumption never
    /// fires in live playback (only in tests). Nil = pure pattern-grid
    /// playback through the order list.
    public var arrangement: Arrangement? = nil
    /// Session-view (clip launcher) state. Live cells are translated into
    /// a render-thread-safe `SessionLiveSnapshot` at publish time and
    /// dispatched alongside arrangement clips.
    public var sessionGrid: SessionGrid? = nil
    /// Mode for the next `startRecording` call. Defaults to .replace —
    /// the legacy behavior. Overdub leaves prior takes intact and stacks
    /// the new one on top.
    public var recordingMode: RecordingMode = .replace
    /// Channel whose take stack the next recording lands in. -1 means
    /// "no channel — just capture into recordedSamplesL/R as before".
    public var recordingChannel: Int = -1
    
    public var masterVolume: Double = 0.8; public var isStereoWideEnabled: Bool = false; public var isReverbEnabled: Bool = false; public var isMasterEQEnabled: Bool = false
    /// 10 master-EQ band gains in dB (0 = flat). Bands: 31/62/125/250/500/1k/2k/4k/8k/16k Hz.
    public var masterEQBandsDB: [Float] = Array(repeating: 0, count: 10)
    public var isMetronomeEnabled: Bool = false; public var isMasterLimiterEnabled: Bool = true
    public var sidechainChannel: Int = -1; public var sidechainAmount: Float = 0.0
    public var bpm: Int = 125; public var ticksPerRow: Int = 6; public var activeTier: SynthesisTier = .studio

    /// Studio tier — clean / classic. Two knobs:
    ///   • corruption: 0 = pristine, 1 = signal noise / data drops
    ///   • glitchRate: 0 = stable, 1 = frequent random retriggers
    public var studioCorruption: Float = 0.0
    public var studioGlitchRate: Float = 0.0
    /// Organic tier — humanized.
    ///   • timingDrift: micro-timing variance per voice
    ///   • breathiness: throat-resonance amount on sustained notes
    public var organicTimingDrift: Float = 0.0
    public var organicBreathiness: Float = 0.0
    /// Generative tier — experimental.
    ///   • fractalDim: 1 = octave doubling, 2 = chaotic
    ///   • voidThreshold: probability of unexpected silence / artifacts
    public var generativeFractalDim: Float = 1.0
    public var generativeVoidThreshold: Float = 0.5
    
    public var channelVolumes: [Float] { (0..<kMaxChannels).map { channelVolumesPtr[$0] } }
    
    public var isDocumentLoaded: Bool = false; public var documentURL: URL? = nil; public var songTitle: String = "Untitled Song"
    
    nonisolated(unsafe) public let channelVolumesPtr: UnsafeMutablePointer<Float>
    nonisolated(unsafe) public let channelPansPtr:    UnsafeMutablePointer<Float>
    nonisolated(unsafe) public let channelMutesPtr:   UnsafeMutablePointer<Int32>
    nonisolated(unsafe) public let channelSolosPtr:   UnsafeMutablePointer<Int32>
    nonisolated(unsafe) public let midiChannelsPtr:   UnsafeMutablePointer<Int32>
    nonisolated(unsafe) public let volEnvEnabledPtr:   UnsafeMutablePointer<Int32>
    nonisolated(unsafe) public let panEnvEnabledPtr:   UnsafeMutablePointer<Int32>
    nonisolated(unsafe) public let pitchEnvEnabledPtr: UnsafeMutablePointer<Int32>

    /// One undo-history entry. `.pattern` carries the 64-row × kMaxChannels
    /// grid of a single pattern — 16,384 events (~393 KB) — for edits scoped
    /// to the pattern on screen; `.slab` carries the whole 100-pattern slab
    /// (~39 MB) for mutators that span patterns. The label travels with the
    /// entry so redo can re-pair it with `undoLabels`.
    private enum EditSnapshot {
        case slab(label: String, events: [TrackerEvent])
        case pattern(label: String, pattern: Int, grid: [TrackerEvent])
        /// One pattern's CC-lane dictionary entries (`"pat.<p>."`-prefixed
        /// keys). CC lanes live outside the event slab, so the grid cases
        /// above never cover them; CC-lane drag edits capture this shape.
        case ccLanes(label: String, pattern: Int, lanes: [String: [Int: Float]])
        /// Returns the `label` associated value of whichever case `self` is,
        /// so redo can re-pair the restored entry with `undoLabels`.
        var label: String {
            switch self {
            case .slab(let label, _): return label
            case .pattern(let label, _, _): return label
            case .ccLanes(let label, _, _): return label
            }
        }
    }
    private var undoStack: [EditSnapshot] = []; private var redoStack: [EditSnapshot] = []
    /// Parallel array to undoStack — same length, holds a human-readable label for each
    /// snapshot (e.g. "Paint note", "Fill channel 3", "Shuffle", "Humanize"). The Undo
    /// History Browser surfaces these so the user can jump back N steps meaningfully.
    public private(set) var undoLabels: [String] = []
    public var textureInvalidationTrigger: Int = 0 { didSet { eventsRepublishPending = true } }; public var mixerGeneration: Int = 0; public var activePluginDialog: PluginType? = nil; public var statusMessage: String? = nil
    /// Set by every `textureInvalidationTrigger` bump — the codebase-wide
    /// "song content changed" signal — and cleared by every snapshot build
    /// (`Timeline.buildSongSnapshot`). `Timeline.syncEngineToUI` republishes
    /// when it is set, so slab mutators that never call `publishSnapshot`
    /// (undo/redo's memcpy, script bridge writes) reach the render thread
    /// within one 30 Hz UI tick instead of relying on the snapshot aliasing
    /// the live slab. Bounded to one publish per tick.
    public var eventsRepublishPending: Bool = false

    // MARK: - Non-Destructive Offline DSP undo
    /// Snapshot of PCM data captured before the last OfflineDSP operation.
    public var dspUndoBuffer: [Float]? = nil
    public var dspUndoOffset: Int = 0
    public var dspUndoInstrument: Int = 0
    public var canUndoDSP: Bool { dspUndoBuffer != nil }

    public func snapshotDSPUndo(bank: UnifiedSampleBank, offset: Int, length: Int, instrument: Int) {
        guard length > 0 else { return }
        let ptr = bank.samplePointer.advanced(by: offset)
        dspUndoBuffer = Array(UnsafeBufferPointer(start: ptr, count: length))
        dspUndoOffset = offset
        dspUndoInstrument = instrument
    }

    public func restoreDSPUndo(bank: UnifiedSampleBank) {
        guard let buf = dspUndoBuffer else { return }
        buf.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            memcpy(bank.samplePointer.advanced(by: dspUndoOffset), base, buf.count * MemoryLayout<Float>.size)
        }
        dspUndoBuffer = nil
        textureInvalidationTrigger += 1
    }

    // MARK: - AUv3 Plugin State Persistence (keyed by PluginType.rawValue → JSON Data)
    public var pluginStates: [String: Data] = [:]

    /// Per-project scene bank. Scenes are saved into the .mad TOOO chunk alongside
    /// plugin states (SceneBank.exportAsPluginStateData is merged into pluginStates
    /// at save time; imported on load).
    public let sceneBank = SceneBank()

    /// Markers + time-signature changes. Persisted alongside scenes in the
    /// `.mad` `TOOO` chunk. Render-path consumption of time-sig changes is
    /// not yet wired (mid-song meter changes affect bar boundaries
    /// non-trivially); markers are seek targets.
    public let timingMap = TimingMap()

    /// Seeks the playhead to a named marker. No-op if the marker is missing.
    /// Tracker convention: 4 rows per beat → row = beat * 4, with order
    /// derived as row / 64.
    public func seekToMarker(named name: String) {
        guard let m = timingMap.marker(named: name) else { return }
        let absRow = Int((m.beat * 4.0).rounded())
        currentOrder = max(0, min(songLength - 1, absRow / 64))
        currentEngineRow = absRow % 64
        currentUIRow = currentEngineRow
        fractionalRow = 0
    }

    /// CC-lane storage keyed by "pat.<pattern>.ch.<channel>.cc.<cc>" → [col:value].
    /// Persists through the `.mad` TOOO chunk via `pluginStates` merge at save time.
    /// Values are 0…1 normalized (translated to MIDI 0–127 on output).
    public var ccLanes: [String: [Int: Float]] = [:]

    public func ccLaneValue(pattern p: Int, ch: Int, col: Int, cc: Int) -> Float {
        ccLanes["pat.\(p).ch.\(ch).cc.\(cc)"]?[col] ?? 0
    }
    public func setCCLaneValue(pattern p: Int, ch: Int, col: Int, cc: Int, value: Float) {
        let key = "pat.\(p).ch.\(ch).cc.\(cc)"
        var lane = ccLanes[key] ?? [:]
        lane[col] = value
        ccLanes[key] = lane
    }

    /// Snapshots the current mixer state into a SceneSnapshot.
    public func captureCurrentScene(name: String = "Scene") -> SceneSnapshot {
        let nb = kAuxBusCount
        let sends: [Float] = engineRenderResources.map { rr in
            (0..<(kMaxChannels * nb)).map { rr.sendAmounts[$0] }
        } ?? Array(repeating: 0, count: kMaxChannels * nb)
        let busVols: [Float] = engineRenderResources.map { rr in
            (0..<nb).map { rr.busVolumes[$0] }
        } ?? Array(repeating: 1.0, count: nb)
        return SceneSnapshot(
            name:           name,
            channelVolumes: (0..<kMaxChannels).map { channelVolumesPtr[$0] },
            channelPans:    (0..<kMaxChannels).map { channelPansPtr[$0] },
            channelMutes:   (0..<kMaxChannels).map { channelMutesPtr[$0] },
            channelSolos:   (0..<kMaxChannels).map { channelSolosPtr[$0] },
            sendAmounts:    sends,
            busVolumes:     busVols,
            masterVolume:   Float(masterVolume),
            bpm:            bpm,
            sidechainChannel: Int32(sidechainChannel),
            sidechainAmount:  sidechainAmount)
    }

    /// Recalls a scene — applies all its fields to the current engine state.
    public func recallScene(_ scene: SceneSnapshot) {
        for i in 0..<min(kMaxChannels, scene.channelVolumes.count) { channelVolumesPtr[i] = scene.channelVolumes[i] }
        for i in 0..<min(kMaxChannels, scene.channelPans.count)    { channelPansPtr[i]    = scene.channelPans[i] }
        for i in 0..<min(kMaxChannels, scene.channelMutes.count)   { channelMutesPtr[i]   = scene.channelMutes[i] }
        for i in 0..<min(kMaxChannels, scene.channelSolos.count)   { channelSolosPtr[i]   = scene.channelSolos[i] }
        if let rr = engineRenderResources {
            let nb = kAuxBusCount
            for i in 0..<min(kMaxChannels * nb, scene.sendAmounts.count) {
                rr.sendAmounts[i] = scene.sendAmounts[i]
            }
            for i in 0..<min(nb, scene.busVolumes.count) {
                rr.busVolumes[i] = scene.busVolumes[i]
            }
        }
        masterVolume      = Double(scene.masterVolume)
        bpm               = scene.bpm
        sidechainChannel  = Int(scene.sidechainChannel)
        sidechainAmount   = scene.sidechainAmount
        mixerGeneration  += 1
    }

    /// Writes an empty Instrument into all 256 RT bank slots. The
    /// `instruments` didSet only overwrites slots the dict defines, so a
    /// session that replaces its instrument set — New Project, a loaded file
    /// defining fewer instruments than the previous song — must call this
    /// before assigning the new dict; otherwise the previous song's
    /// instruments stay resident and keep triggering their samples. The
    /// vol/pan/pitch envelope-enable slabs are zeroed with the bank: a
    /// replacement session inherits no flags, so a cleared bank cannot keep
    /// applying the previous song's envelopes at the slots it used to own.
    /// The next publishSnapshot copies the zeroed bank and slabs into the
    /// render snapshot.
    public func zeroInstrumentBank() {
        for i in 0..<256 { instrumentBank[i] = Instrument() }
        for i in 0..<256 { volEnvEnabledPtr[i] = 0; panEnvEnabledPtr[i] = 0; pitchEnvEnabledPtr[i] = 0 }
    }

    public init() {
        instrumentBank = .allocate(capacity: 256); instrumentBank.initialize(repeating: Instrument(), count: 256)
        channelVolumesPtr = .allocate(capacity: kMaxChannels); channelVolumesPtr.initialize(repeating: 1.0, count: kMaxChannels)
        channelPansPtr    = .allocate(capacity: kMaxChannels); channelPansPtr.initialize(repeating: 0.5, count: kMaxChannels)
        channelMutesPtr   = .allocate(capacity: kMaxChannels); channelMutesPtr.initialize(repeating: 0, count: kMaxChannels)
        channelSolosPtr   = .allocate(capacity: kMaxChannels); channelSolosPtr.initialize(repeating: 0, count: kMaxChannels)
        midiChannelsPtr   = .allocate(capacity: kMaxChannels); midiChannelsPtr.initialize(repeating: 0, count: kMaxChannels)
        volEnvEnabledPtr   = .allocate(capacity: 256); volEnvEnabledPtr.initialize(repeating: 0, count: 256)
        panEnvEnabledPtr   = .allocate(capacity: 256); panEnvEnabledPtr.initialize(repeating: 0, count: 256)
        pitchEnvEnabledPtr = .allocate(capacity: 256); pitchEnvEnabledPtr.initialize(repeating: 0, count: 256)
    }
    deinit {
        instrumentBank.deallocate(); channelVolumesPtr.deallocate(); channelPansPtr.deallocate(); channelMutesPtr.deallocate(); channelSolosPtr.deallocate(); midiChannelsPtr.deallocate(); volEnvEnabledPtr.deallocate(); panEnvEnabledPtr.deallocate(); pitchEnvEnabledPtr.deallocate()
    }
    /// Per-bus names (user-facing). Stored on PlaybackState, not in the RT render path.
    public var busNames: [String] = (0..<kAuxBusCount).map { "Bus \($0 + 1)" }

    /// Returns (send amount 0…∞, bus master volume 0…∞). Reads the RT-visible arrays.
    public func getSend(channel ch: Int, bus b: Int) -> Float {
        guard ch >= 0, ch < kMaxChannels, b >= 0, b < kAuxBusCount,
              let render = engineRenderResources else { return 0 }
        return render.sendAmounts[ch * kAuxBusCount + b]
    }

    /// Sets the post-fader send amount from `channel` to `bus` (0 = none, 1 = unity).
    public func setSend(channel ch: Int, bus b: Int, amount: Float) {
        guard ch >= 0, ch < kMaxChannels, b >= 0, b < kAuxBusCount,
              let render = engineRenderResources else { return }
        render.sendAmounts[ch * kAuxBusCount + b] = max(0, amount)
        mixerGeneration += 1
    }

    /// Sets bus master volume (0 = muted, 1 = unity, >1 = gain).
    public func setBusVolume(_ v: Float, bus b: Int) {
        guard b >= 0, b < kAuxBusCount, let render = engineRenderResources else { return }
        render.busVolumes[b] = max(0, v)
        mixerGeneration += 1
    }

    /// Set by AudioHost once the AudioEngine is wired — gives PlaybackState RT-safe
    /// access to the shared bus / send arrays without the UI needing to reach through
    /// AudioEngine.renderNode.resources every call.
    public weak var engineRenderResources: RenderResources?

    public func setVolume(_ v: Float, for ch: Int) { if ch >= 0 && ch < kMaxChannels { channelVolumesPtr[ch] = v; mixerGeneration += 1 } }
    public func setPan(_ v: Float, for ch: Int) { if ch >= 0 && ch < kMaxChannels { channelPansPtr[ch] = v; mixerGeneration += 1 } }
    public func setMute(_ m: Bool, for ch: Int) { if ch >= 0 && ch < kMaxChannels { channelMutesPtr[ch] = m ? 1 : 0; mixerGeneration += 1 } }
    public func setSolo(_ s: Bool, for ch: Int) { if ch >= 0 && ch < kMaxChannels { channelSolosPtr[ch] = s ? 1 : 0; mixerGeneration += 1 } }
    public var anySolo: Bool { for i in 0..<kMaxChannels { if channelSolosPtr[i] != 0 { return true } }; return false }
    public var automationLanes: [Int: [BezierAutomationLane]] = [:]; public var channelPositions: [Int: SIMD3<Float>] = [:]
    /// How much of the event slab one undo entry captures. Explicit at the
    /// capture site — no string sentinel decides the scope.
    public enum UndoScope {
        /// The whole 100-pattern slab (~39 MB) — for mutators that span
        /// patterns (channel freeze, MIDI import).
        case slab
        /// One pattern's 64-row grid (~393 KB): `pattern` when the caller
        /// passes an index, otherwise the pattern on screen.
        case pattern(Int?)
    }
    /// Captures an undo point before the caller mutates the event slab.
    ///
    /// The scope is explicit: `.pattern(nil)` (or an explicit pattern index)
    /// captures one pattern's 64-row grid — the shape single-pattern
    /// mutators (pattern-grid edits, generators, the PatternDSP dialogs)
    /// capture. `.slab` captures the whole slab for mutators that span
    /// patterns (channel freeze, MIDI import); a new multi-pattern edit must
    /// use `.slab` or grow an explicit pattern-list parameter. Callers that
    /// resume on the main actor after an await pass the pattern they
    /// captured before the await — the user can switch patterns while the
    /// await runs, so the on-screen pattern no longer matches where the
    /// writes land.
    public func snapshotForUndo(scope: UndoScope, label: String) {
        switch scope {
        case .slab:
            let count = kMaxChannels * 64 * 100
            pushUndoEntry(.slab(label: label, events: Array(UnsafeBufferPointer(start: sequencerData.events, count: count))))
        case .pattern(let pattern):
            let pattern = (pattern ?? currentPattern).clamped(to: 0...99)
            let patternBase = pattern * 64 * kMaxChannels
            let grid = Array(UnsafeBufferPointer(start: sequencerData.events + patternBase, count: 64 * kMaxChannels))
            pushUndoEntry(.pattern(label: label, pattern: pattern, grid: grid))
        }
    }
    /// Labeled capture of one pattern's grid — the editing hot path.
    /// `pattern` selects the pattern (nil = the one on screen).
    public func snapshotForUndo(pattern: Int? = nil, label: String) {
        snapshotForUndo(scope: .pattern(pattern), label: label)
    }
    /// Labeled capture of one pattern's CC-lane entries — the CC-lane drag
    /// path. The lane keys are `"pat.<p>.ch.<c>.cc.<n>"`, so the trailing dot
    /// in the prefix keeps pattern 1 from matching pattern 12's keys.
    public func snapshotForUndoCCLanes(pattern: Int? = nil, label: String) {
        let pattern = (pattern ?? currentPattern).clamped(to: 0...99)
        let prefix = "pat.\(pattern)."
        let lanes = ccLanes.filter { $0.key.hasPrefix(prefix) }
        pushUndoEntry(.ccLanes(label: label, pattern: pattern, lanes: lanes))
    }
    /// Unlabeled whole-slab capture — the legacy call, displayed as "Edit"
    /// in the Undo History Browser. Multi-pattern mutators keep using it.
    public func snapshotForUndo() {
        snapshotForUndo(scope: .slab, label: "Edit")
    }
    /// Byte budget for the undo history's snapshots. The old 50-entry cap
    /// with whole-slab captures (~39 MB each) let retention reach
    /// order-gigabyte sizes, so memory is now bounded by bytes: oldest
    /// entries are evicted until the live total fits. The 50-entry ceiling
    /// stays as the browser-visible history depth.
    private static let undoHistoryByteCap = 256 * 1024 * 1024
    /// Live snapshot bytes across BOTH stacks — `undo` and `redo` only move
    /// entries between the stacks, so the total changes only on capture,
    /// eviction, `resetEditHistory`, and the `.ccLanes` inverse resync
    /// (whose size can differ from the popped entry).
    private var undoHistoryBytes = 0
    /// Snapshot byte size of one entry (grid rows × `TrackerEvent` stride).
    private func entryByteSize(_ entry: EditSnapshot) -> Int {
        switch entry {
        case .slab: return kMaxChannels * 64 * 100 * MemoryLayout<TrackerEvent>.stride
        case .pattern: return 64 * kMaxChannels * MemoryLayout<TrackerEvent>.stride
        case .ccLanes(_, _, let lanes):
            var bytes = 0
            for (key, lane) in lanes {
                bytes += key.utf8.count + MemoryLayout<Int>.stride
                bytes += lane.count * (MemoryLayout<Int>.stride + MemoryLayout<Float>.stride)
            }
            return bytes
        }
    }
    /// Appends a capture to the undo stack: drops the redo branch (a fresh
    /// edit always invalidates it, releasing its bytes first), then evicts
    /// oldest undo entries until the byte cap fits. A single capture larger
    /// than the cap evicts everything and is kept alone, so the newest edit
    /// is always undoable.
    private func pushUndoEntry(_ entry: EditSnapshot) {
        undoHistoryBytes -= redoStack.reduce(0) { $0 + entryByteSize($1) }
        redoStack.removeAll()
        let bytes = entryByteSize(entry)
        while !undoStack.isEmpty && undoHistoryBytes + bytes > Self.undoHistoryByteCap {
            undoHistoryBytes -= entryByteSize(undoStack.removeFirst())
            undoLabels.removeFirst()
        }
        if undoStack.count >= 50 {
            undoHistoryBytes -= entryByteSize(undoStack.removeFirst())
            undoLabels.removeFirst()
        }
        undoStack.append(entry)
        undoLabels.append(entry.label)
        undoHistoryBytes += bytes
    }
    /// Clears all edit history. Must be called whenever the events slab is
    /// replaced wholesale (document load, New Project, template apply):
    /// the stacks hold snapshots of the PREVIOUS song's slab, and undoing
    /// after opening another document would splice the old song's events
    /// into the new one. DSP undo is cleared too — its bank offsets refer
    /// to the previous document's instrument layout.
    public func resetEditHistory() {
        undoStack.removeAll(); redoStack.removeAll(); undoLabels.removeAll()
        undoHistoryBytes = 0
        dspUndoBuffer = nil; dspUndoOffset = 0; dspUndoInstrument = 0
    }
    public func undo() {
        guard let entry = undoStack.popLast() else { return }
        _ = undoLabels.popLast()
        applyEditSnapshot(entry, pushingInverseTo: &redoStack)
        resyncUndoBytes(popped: entry, inverseFrom: &redoStack)
        textureInvalidationTrigger += 1
    }
    public func redo() {
        guard let entry = redoStack.popLast() else { return }
        // Re-append the entry's label so undoLabels stays parallel to the
        // undoStack entry the restore below pushes.
        undoLabels.append(entry.label)
        applyEditSnapshot(entry, pushingInverseTo: &undoStack)
        resyncUndoBytes(popped: entry, inverseFrom: &undoStack)
        textureInvalidationTrigger += 1
    }
    /// `.ccLanes` inverses differ in byte size from the popped entry when the
    /// edit added or removed lane keys — re-sync the counter with the inverse
    /// just pushed (a no-op delta for `.slab`/`.pattern`, whose inverses match
    /// the popped entry's shape exactly).
    private func resyncUndoBytes(popped: EditSnapshot, inverseFrom stack: inout [EditSnapshot]) {
        if let inverse = stack.last {
            undoHistoryBytes += entryByteSize(inverse) - entryByteSize(popped)
        }
    }
    /// Writes `entry`'s captured events back into the live slab and pushes
    /// the slab's state at restore time — same shape, same label — onto
    /// `inverseStack` so the opposite undo/redo step can replay it.
    private func applyEditSnapshot(_ entry: EditSnapshot, pushingInverseTo inverseStack: inout [EditSnapshot]) {
        switch entry {
        case .slab(let label, let snapshot):
            let count = kMaxChannels * 64 * 100
            inverseStack.append(.slab(label: label, events: Array(UnsafeBufferPointer(start: sequencerData.events, count: count))))
            snapshot.withUnsafeBufferPointer { src in guard let srcBase = src.baseAddress else { return }; memcpy(sequencerData.events, srcBase, count * MemoryLayout<TrackerEvent>.stride) }
        case .pattern(let label, let pattern, let grid):
            let count = 64 * kMaxChannels
            let patternBase = pattern * 64 * kMaxChannels
            inverseStack.append(.pattern(label: label, pattern: pattern, grid: Array(UnsafeBufferPointer(start: sequencerData.events + patternBase, count: count))))
            grid.withUnsafeBufferPointer { src in guard let srcBase = src.baseAddress else { return }; memcpy(sequencerData.events + patternBase, srcBase, count * MemoryLayout<TrackerEvent>.stride) }
        case .ccLanes(let label, let pattern, let lanes):
            // Inverse captures the SAME prefix's keys as they are NOW —
            // including any the edit added — so restore is exact in both
            // directions: drop every prefix key, then re-insert the
            // captured set.
            let prefix = "pat.\(pattern)."
            inverseStack.append(.ccLanes(label: label, pattern: pattern, lanes: ccLanes.filter { $0.key.hasPrefix(prefix) }))
            // Snapshot the key list BEFORE mutating: removing entries while
            // iterating ccLanes.keys is undefined behavior (backward-shift
            // deletion can pull an unvisited entry into a visited bucket and
            // silently skip it).
            for key in ccLanes.keys.filter({ $0.hasPrefix(prefix) }) { ccLanes.removeValue(forKey: key) }
            for (key, lane) in lanes { ccLanes[key] = lane }
        }
    }
    public func isEnvelopeEnabled(type: Int, instrument: Int) -> Bool {
        guard instrument >= 0 && instrument < 256 else { return false }
        if type == 0 { return volEnvEnabledPtr[instrument] != 0 }
        if type == 1 { return panEnvEnabledPtr[instrument] != 0 }
        return pitchEnvEnabledPtr[instrument] != 0
    }
    public func setEnvelopeEnabled(_ enabled: Bool, type: Int, instrument: Int) {
        guard instrument >= 0 && instrument < 256 else { return }
        let val: Int32 = enabled ? 1 : 0
        if type == 0 { volEnvEnabledPtr[instrument] = val } else if type == 1 { panEnvEnabledPtr[instrument] = val } else { pitchEnvEnabledPtr[instrument] = val }
        mixerGeneration += 1
    }
    /// Displays `message` in the HUD overlay for ~5 s. Long enough for users to
    /// actually read; short enough that stale state doesn't linger across
    /// distinct actions. The message clears itself only if it hasn't been
    /// replaced by a newer status, so rapid-fire status calls don't truncate
    /// each other.
    public func showStatus(_ message: String) {
        statusMessage = message
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if statusMessage == message { statusMessage = nil }
        }
    }
}

public enum WorkbenchTab: String, CaseIterable, Identifiable {
    case dashboard = "Dashboard", patterns = "Sequencer", pianoRoll = "Piano Roll", mixer = "Mastering", automation = "Automation", spatial = "Spatial 3D", spectral = "Spectral", plugins = "DSP Rack", video = "Video Sync", midi = "MIDI I/O", neural = "Neural", instruments = "Envelopes", samples = "Waveform", takes = "Takes", help = "Help"
    public var id: String { self.rawValue }
    public var icon: String {
        switch self {
        case .dashboard: return "house.fill"; case .patterns: return "pianokeys"; case .instruments: return "waveform.path.ecg"; case .samples: return "waveform"; case .pianoRoll: return "pianokeys.inverse"; case .mixer: return "slider.vertical.3"; case .automation: return "chart.line.uptrend.xyaxis"; case .spatial: return "arkit"; case .video: return "video.fill"; case .plugins: return "fx"; case .midi: return "cable.connector"; case .neural: return "brain.head.profile"; case .spectral: return "waveform.and.magnifyingglass"
        case .takes: return "rectangle.stack"
        case .help: return "questionmark.circle"
        }
    }
}
