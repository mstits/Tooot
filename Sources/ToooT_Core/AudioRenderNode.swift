/*
 *  PROJECT ToooT (ToooT_Core)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *
 *  AudioRenderNode — Swift 6 strict-concurrency, zero-heap-allocation mixing core.
 */

import Foundation
import AVFoundation
import Accelerate
import Synchronization

public typealias SpatialPushCallback = @Sendable (Int, UnsafePointer<Float>, Int) -> Void

// MARK: - TakeLaneSnapshot

/// Render-thread-safe snapshot of one channel's comp regions. Built by
/// `Timeline.publishSnapshot` from `TakeLane` + cached bank offsets, so
/// `processTickSequencer` can trigger take playback at region starts
/// without touching Swift class state on the audio thread.
public struct TakeLaneSnapshot: Sendable {
    public struct Region: Sendable, Hashable {
        public let startBeat: Double
        public let endBeat: Double
        /// Bank offset of the take's PCM. 0 means the take wasn't cached
        /// (e.g. a project that loaded but hasn't been auditioned yet) —
        /// region is silent.
        public let bankOffset: Int
        public let bankLength: Int
        public init(startBeat: Double, endBeat: Double,
                    bankOffset: Int, bankLength: Int) {
            self.startBeat = startBeat; self.endBeat = endBeat
            self.bankOffset = bankOffset; self.bankLength = bankLength
        }
    }
    public let channel: Int
    public let regions: [Region]
    public init(channel: Int, regions: [Region]) {
        self.channel = channel; self.regions = regions
    }
}

// MARK: - SessionLiveSnapshot

/// Render-thread-safe snapshot of currently-playing session cells.
/// Built on the main thread from `SessionGrid.livePlayback` at publish
/// time — `processTickSequencer` reads it lock-free as part of `SongSnapshot`.
/// Each cell behaves like a looping arrangement clip on its track's channel.
public struct SessionLiveSnapshot: Sendable {
    public struct Cell: Sendable, Hashable {
        /// Tracker channel this cell drives (matches the session-grid column).
        public let channel: Int
        /// Project beat at which this cell went live. Loop math uses
        /// `(beatNow - liveSinceBeat) modulo loopBeats`.
        public let liveSinceBeat: Double
        /// Loop length in beats (the clip's `duration` for pattern/midi,
        /// the audio sample length for `.audio`).
        public let loopBeats: Double
        public let kind: ClipKind
        /// For `.pattern` cells: pattern index. For `.audio`: bank offset.
        /// For `.midi`: ignored (events live on `midiEvents`).
        public let sourceIndex: Int
        public let sourceLength: Int
        public let gainLinear: Float
        public let midiEvents: [ClipMIDIEvent]

        public init(channel: Int, liveSinceBeat: Double, loopBeats: Double,
                    kind: ClipKind, sourceIndex: Int, sourceLength: Int,
                    gainLinear: Float, midiEvents: [ClipMIDIEvent] = []) {
            self.channel = channel; self.liveSinceBeat = liveSinceBeat
            self.loopBeats = loopBeats; self.kind = kind
            self.sourceIndex = sourceIndex; self.sourceLength = sourceLength
            self.gainLinear = gainLinear; self.midiEvents = midiEvents
        }
    }
    public let cells: [Cell]
    public init(cells: [Cell]) { self.cells = cells }
    public static let empty = SessionLiveSnapshot(cells: [])
}

// MARK: - SongSnapshot

/// Owns the per-publish copy of the instrument bank that a `SongSnapshot`'s
/// `instruments` pointer aliases. Snapshots used to alias the live
/// `PlaybackState.instrumentBank` slab directly, so the main actor's in-place
/// 1.5 KB Instrument writes (instrument edits, publishes) raced the render
/// thread's `snap.instruments[instID]` struct copies — a torn SampleRegion
/// could pair an old offset with a new length and read out of bounds of the
/// bank slab. Every snapshot now copies all 256 instruments into a private
/// slab at construction; ARC frees it when the last copy of the snapshot
/// dies — for published snapshots that is the grace-queued SnapshotBox, so
/// the slab outlives every render block that loaded it, exactly like the
/// box itself.
final class InstrumentSlabOwner: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<Instrument>
    init(copying source: UnsafeMutablePointer<Instrument>) {
        pointer = .allocate(capacity: 256)
        // Instrument is a fixed-layout value struct (no references, no COW
        // fields) — a flat block copy is safe, the same pattern the undo
        // stack uses for TrackerEvent slabs.
        memcpy(pointer, source, 256 * MemoryLayout<Instrument>.stride)
    }
    deinit { pointer.deallocate() }
}

/// Owns the per-publish copy of the tracker-event slab that a `SongSnapshot`'s
/// `events` pointer aliases. Snapshots used to alias the live
/// `PlaybackState.sequencerData` slab directly, so the main actor's in-place
/// event writes (grid edits, undo/redo's slab-wide memcpy, script bridge
/// writes) raced the render thread's per-row `snap.events[idx]` reads — a torn
/// 24-byte TrackerEvent could pair a new effect command with an old parameter
/// and corrupt the row. Snapshots published from the live slab copy its
/// reachable span into private storage at construction (`copyEvents: true`);
/// ARC frees the copy when the last copy of the snapshot dies — for published
/// snapshots that is the grace-queued SnapshotBox, so the slab outlives every
/// render block that loaded it, exactly like the box itself.
final class EventSlabOwner: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<TrackerEvent>
    /// Initialized event count at `pointer` — the bound render-side event
    /// reads clamp against (`SongSnapshot.eventCapacity`).
    let count: Int
    /// `count` must not exceed the source slab's own capacity. Publishers
    /// pass the reachable span of the 100-pattern `SequencerData` slab.
    init(copying source: UnsafeMutablePointer<TrackerEvent>, count: Int) {
        pointer = .allocate(capacity: count)
        memcpy(pointer, source, count * MemoryLayout<TrackerEvent>.stride)
        self.count = count
    }
    deinit { pointer.deallocate() }
}

public struct SongSnapshot: @unchecked Sendable {
    public let events:      UnsafeMutablePointer<TrackerEvent>
    /// Initialized event count render-side event reads may index. Snapshots
    /// published from the live slab set it to their copied reachable span
    /// (`copyEvents: true`); snapshots that alias a caller slab keep the full
    /// 100-pattern bound the pre-span guards used.
    public let eventCapacity: Int
    public let instruments: UnsafeMutablePointer<Instrument>
    public let orderList:   [Int]
    public let songLength:  Int
    /// Value snapshot of the linear arrangement. When non-nil,
    /// processTickSequencer consults it per channel: an active pattern clip
    /// on a track overrides the order-list lookup for that track's
    /// channelIndex, playing the clip's referenced pattern instead. When nil
    /// (the default), classic pattern-grid playback applies. Stored as a
    /// value copy built at construction — never the live `Arrangement` class,
    /// whose in-place mutation must not race the render thread.
    public let arrangement: ArrangementSnapshot?
    /// Optional session-view live cells. When non-nil and a cell's
    /// `channel` matches the dispatch channel, the cell takes priority
    /// over arrangement and order-list lookups (matches the Ableton
    /// "session overrides arrangement" rule).
    public let sessionLive: SessionLiveSnapshot?
    /// Optional comp regions per channel. When the playhead crosses a
    /// region's `startBeat`, the engine triggers a one-shot voice into
    /// the referenced take's bank PCM — same shape as audio clips.
    public let takeLanes: [TakeLaneSnapshot]?
    /// Per-channel freeze markers, derived at construction from the events
    /// slab: channel `ch` is marked frozen when every event on it across the
    /// exact union of dispatchable pattern indices is either empty or a
    /// freeze anchor — a noteOn whose `value1` either derives a note outside
    /// 0...127 or matches the region's content rate within 0.1% (the 1×
    /// condition; see `isFreezeAnchor`), the documented freeze-anchor
    /// convention (`freezeChannel` bakes the channel's played content into
    /// one sample, clears the reachable patterns, and leaves exactly that
    /// anchor). The union — not the contiguous prefix up to the highest
    /// reachable pattern — is the scan scope, mirroring what
    /// `AudioHost.reachablePatternIndices` clears, so stale ghost events in
    /// unreachable gap patterns cannot defeat the marker.
    /// The additive dispatch paths gate on this mask: arrangement audio/MIDI
    /// clips, take-lane comp regions and session-live audio/MIDI cells were
    /// baked into the frozen PCM, so re-triggering them would double the
    /// content on top of the baked sample.
    public let frozenChannels: ChannelMask

    // Per-instrument envelope enable flags (raw pointers for RT safety)
    public let volEnvEnabled:   UnsafeMutablePointer<Int32>
    public let panEnvEnabled:   UnsafeMutablePointer<Int32>
    public let pitchEnvEnabled: UnsafeMutablePointer<Int32>
    /// Keeps the snapshot-private instrument copy alive (see
    /// `InstrumentSlabOwner`); `instruments` aliases its slab.
    let instrumentOwner: InstrumentSlabOwner
    /// Keeps the snapshot-private events copy alive (see `EventSlabOwner`);
    /// `events` aliases its slab. Nil when the snapshot aliases a caller slab.
    let eventOwner: EventSlabOwner?

    // Static pointers for the empty snapshot to prevent leaks and re-allocations.
    nonisolated(unsafe) private static let emptyEvents: UnsafeMutablePointer<TrackerEvent> = {
        let p = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: kMaxChannels * 64 * 100)
        p.initialize(repeating: .empty, count: kMaxChannels * 64 * 100)
        return p
    }()
    nonisolated(unsafe) private static let emptyInsts: UnsafeMutablePointer<Instrument> = {
        let p = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
        p.initialize(repeating: Instrument(), count: 256)
        return p
    }()
    nonisolated(unsafe) private static let emptyEnvs: UnsafeMutablePointer<Int32> = {
        let p = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
        p.initialize(repeating: 0, count: 256)
        return p
    }()

    /// Creates a transient empty snapshot using static pointers.
    public static func createEmpty() -> SongSnapshot {
        return SongSnapshot(
            events:      emptyEvents,
            instruments: emptyInsts,
            orderList:   [0],
            songLength:  1,
            volEnv:      emptyEnvs,
            panEnv:      emptyEnvs,
            pitchEnv:    emptyEnvs
        )
    }

    public init(events: UnsafeMutablePointer<TrackerEvent>,
                instruments: UnsafeMutablePointer<Instrument>,
                orderList: [Int],
                songLength: Int,
                volEnv: UnsafeMutablePointer<Int32>,
                panEnv: UnsafeMutablePointer<Int32>,
                pitchEnv: UnsafeMutablePointer<Int32>,
                arrangement: Arrangement? = nil,
                sessionLive: SessionLiveSnapshot? = nil,
                takeLanes: [TakeLaneSnapshot]? = nil,
                copyEvents: Bool = false) {
        // Copy the instrument bank into snapshot-private storage (see
        // InstrumentSlabOwner): the caller's slab may be the live
        // PlaybackState bank that the main actor keeps mutating.
        let owner = InstrumentSlabOwner(copying: instruments)
        // With copyEvents, also copy the events slab's reachable span into
        // snapshot-private storage (see EventSlabOwner) so the render thread
        // never reads the live slab the main actor keeps mutating. Without
        // it — test/runner snapshots over private, non-mutated slabs — alias
        // the caller's slab, preserving the pre-span semantics.
        let eventOwner: EventSlabOwner? = copyEvents
            ? EventSlabOwner(copying: events,
                             count: Self.reachableEventCount(orderList: orderList,
                                                             arrangement: arrangement,
                                                             sessionLive: sessionLive))
            : nil
        self.events      = eventOwner?.pointer ?? events
        self.eventCapacity = eventOwner?.count ?? kMaxChannels * 64 * 100
        self.eventOwner  = eventOwner
        self.instruments = owner.pointer
        self.instrumentOwner = owner
        self.orderList   = orderList
        self.songLength  = songLength
        self.volEnvEnabled   = volEnv
        self.panEnvEnabled   = panEnv
        self.pitchEnvEnabled = pitchEnv
        // Snapshot the arrangement at construction time, on the publishing
        // thread — the render thread only ever sees the value copy.
        self.arrangement = arrangement.map(ArrangementSnapshot.init)
        self.sessionLive = sessionLive
        self.takeLanes   = takeLanes
        // Derive the freeze markers with one pass over the EXACT union of
        // pattern indices the engine can dispatch — the same set
        // `AudioHost.reachablePatternIndices` clears at freeze time (order
        // entries in 0..99, arrangement/session pattern-clip source indices,
        // plus 0 when songLength runs past the order list). Scanning the old
        // contiguous prefix [0, maxReachable] made stale ghost events in
        // unreachable gap patterns (normal after deleting a clip or
        // reordering a sparse order list) count as live content and defeat
        // the marker, re-arming the additive paths the freeze was meant to
        // kill. Frozen = at least one freeze anchor and no other live event
        // on the channel. Bitmasks only: no heap allocation beyond the
        // union set on the publishing path.
        var reachable = Set<Int>()
        for p in orderList where p >= 0 && p < 100 { reachable.insert(p) }
        if let arrangement {
            for track in arrangement.tracks {
                for clip in track.clips where clip.kind == .pattern {
                    if clip.sourceIndex >= 0 && clip.sourceIndex < 100 {
                        reachable.insert(clip.sourceIndex)
                    }
                }
            }
        }
        if let sessionLive {
            for cell in sessionLive.cells where cell.kind == .pattern {
                if cell.sourceIndex >= 0 && cell.sourceIndex < 100 {
                    reachable.insert(cell.sourceIndex)
                }
            }
        }
        if songLength > orderList.count { reachable.insert(0) }
        var anchored = ChannelMask()
        var others   = ChannelMask()
        let patternSpan = 64 * kMaxChannels
        for pattern in reachable {
            let base = pattern * patternSpan
            guard base + patternSpan <= self.eventCapacity else { continue }
            for i in base..<(base + patternSpan) {
                let ev = self.events[i]
                if ev.type == .empty && ev.effectCommand == 0
                    && ev.effectParam == 0 && ev.instrument == 0 { continue }
                let ch = i % kMaxChannels
                let isAnchor = Self.isFreezeAnchor(ev, instruments: self.instruments)
                if isAnchor { anchored.set(ch) } else { others.set(ch) }
            }
        }
        var frozen = ChannelMask()
        for ch in 0..<kMaxChannels where anchored.isSet(ch) && !others.isSet(ch) {
            frozen.set(ch)
        }
        self.frozenChannels = frozen
    }

    /// The freeze-anchor test shared by the snapshot derivation above, the
    /// V27-2 override punch-through and the noteOn dispatch gates. A noteOn
    /// anchors when either leg holds:
    /// - its `value1` derives a note outside 0...127 (the historical
    ///   convention — true whenever the baked engine rate sits above the
    ///   note range), or
    /// - `value1` matches the triggered region's content rate
    ///   (`SampleRegion.naturalRateHz`) within 0.1% — the 1× condition.
    ///   This leg keeps the convention true at engine rates below ~12.5 kHz,
    ///   where the baked rate derives an IN-RANGE note (8000 Hz → note 119,
    ///   11025 → 125, 12000 → 126) and the note-range test alone would
    ///   transpose the anchor ~30× sharp/fast and refuse to mark the
    ///   channel frozen.
    @inline(__always)
    static func isFreezeAnchor(_ ev: TrackerEvent,
                               instruments: UnsafeMutablePointer<Instrument>) -> Bool {
        guard ev.type == .noteOn, ev.instrument > 0,
              ev.value1.isFinite, ev.value1 > 0 else { return false }
        let note = Int(round(12.0 * log2(Double(ev.value1) / 440.0) + 69.0))
        if note < 0 || note > 127 { return true }
        guard Int(ev.instrument) < 256 else { return false }
        let rateHz = instruments[Int(ev.instrument)].region(for: note)?.naturalRateHz ?? 0
        return matchesContentRate(ev.value1, rateHz)
    }

    /// True when `value1` equals a region's content rate within 0.1% — the
    /// 1× freeze-anchor condition (see `isFreezeAnchor`). A musical note
    /// event collides only when its frequency sits within 0.1% of the
    /// engine rate itself: impossible at 44.1/48 kHz (the rate is far above
    /// the note range) and confined to sub-12.5 kHz device rates whose
    /// value lands on a ~11 kHz note — in that degenerate case the note
    /// plays 1× instead of transposed.
    @inline(__always)
    static func matchesContentRate(_ value1: Float, _ rateHz: Float) -> Bool {
        guard rateHz.isFinite, rateHz > 0, value1.isFinite else { return false }
        return abs(value1 - rateHz) <= rateHz * 0.001
    }

    /// Number of events the render thread can reach through a snapshot: the
    /// union of pattern indices the order list, the arrangement's pattern
    /// clips, and the session's pattern cells can dispatch, clamped to the
    /// 100-pattern slab layout. `songLength` is deliberately NOT part of the
    /// union — it bounds order positions, not pattern indices (the
    /// dispatched pattern always comes from `orderList[orderIdx]`, or 0 past
    /// the list's end, and audio/MIDI clips and takes never index the events
    /// slab), so including it would only inflate copies for songs whose
    /// order list is shorter than their song length.
    ///
    /// Public so the .mad save paths (Timeline.saveDocument,
    /// AudioHost.autosave) size their events copy with this same count:
    /// whatever the render thread can play must land in the file's pattern
    /// data, or a pattern reachable only through an arrangement clip or a
    /// live session cell — outside the order list and songLength — would be
    /// emptied by the save.
    public static func reachableEventCount(orderList: [Int],
                                           arrangement: Arrangement?,
                                           sessionLive: SessionLiveSnapshot?) -> Int {
        var span = 1
        for p in orderList where p > 0 { span = max(span, min(p, 99) + 1) }
        if let arrangement {
            for track in arrangement.tracks {
                for clip in track.clips where clip.kind == .pattern {
                    span = max(span, min(max(clip.sourceIndex, 0), 99) + 1)
                }
            }
        }
        if let sessionLive {
            for cell in sessionLive.cells where cell.kind == .pattern {
                span = max(span, min(max(cell.sourceIndex, 0), 99) + 1)
            }
        }
        return min(span, 100) * 64 * kMaxChannels
    }
}

/// Managed container for a snapshot. Memory management of raw pointers
/// is handled by the owner (SequencerData) to prevent premature freeing.
internal final class SnapshotBox {
    let snapshot: SongSnapshot
    init(_ snapshot: SongSnapshot) { self.snapshot = snapshot }
}

// MARK: - RenderResources

/// Number of aux/group buses available. Bump in tandem with RenderResources if you raise it.
/// Each bus is a stereo accumulator with its own master gain; sends from any channel to any
/// bus are set via PlaybackState.setSend(channel:bus:amount:).
public let kAuxBusCount: Int = 4

public final class RenderResources: @unchecked Sendable {
    public let voices:             UnsafeMutablePointer<SynthVoice>
    public let channelVolumes:     UnsafeMutablePointer<Float>
    public let channelPans:        UnsafeMutablePointer<Float>
    public let channelMidiFlags:   UnsafeMutablePointer<Int32>
    public let channelMemory:      UnsafeMutablePointer<Int>
    public let scratchL:           UnsafeMutablePointer<Float>
    public let scratchR:           UnsafeMutablePointer<Float>
    public let sumL:               UnsafeMutablePointer<Float>
    public let sumR:               UnsafeMutablePointer<Float>
    public let gainVector:         UnsafeMutablePointer<Float>
    public let interpScratch:      UnsafeMutablePointer<Float>
    public let positionsScratch:   UnsafeMutablePointer<Float>
    public let envelopeScratch:    UnsafeMutablePointer<EnvelopePoint>
    public let scratchMono:        UnsafeMutablePointer<Float>

    // Aux buses: per-bus stereo accumulators + per-bus master gain + per-channel send amounts.
    // Layout of sendAmounts: row-major [channel * kAuxBusCount + bus].
    public let busL:          UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    public let busR:          UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    public let busVolumes:    UnsafeMutablePointer<Float>
    public let sendAmounts:   UnsafeMutablePointer<Float>

    // Per-voice scratch buffers for the multi-core offline render path
    // (renderOfflineConcurrent). One slot per voice — sized to kMaxChannels —
    // so `concurrentPerform` can run every voice.process() call against its
    // own buffers without collisions. The earlier "8 round-robin slots"
    // design was incorrect: with N>8 active voices, two iterations could
    // collide on the same slot since concurrentPerform doesn't pin
    // iterations to threads.
    public static let voiceThreadSlots: Int = kMaxChannels
    public let threadScratchL:      UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    public let threadScratchR:      UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    public let threadScratchMono:   UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    public let threadInterpScratch: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    public let threadPositionsScratch: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    // PDC: Plugin Delay Compensation buffers
    public let delayBuffersL:      UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    public let delayBuffersR:      UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    public let delayIndices:       UnsafeMutablePointer<Int>
    public let channelLatencies:   UnsafeMutablePointer<Int>
    public let maxDelayFrames:     Int = 44100 // 1 second maximum PDC

    /// Flat float slab for modulation source values, one slot per source.
    /// Sized at `kModSlotCount`; allocated at init, never resized.
    public let modBuffer:          UnsafeMutablePointer<Float>
    public static let kModSlotCount: Int = 128

    // Per-channel pending effect storage for cross-tick effects (ECx, EDx, EEx)
    public let pendingEffect:      UnsafeMutablePointer<UInt8>   // effect command
    public let pendingParam:       UnsafeMutablePointer<UInt8>   // effect param
    /// Per-channel override-aware event row (V21-0): the row tick-0 dispatch
    /// actually read for each channel after session/arrangement overrides —
    /// the raw absolute row is NOT enough, because a delayed EDx retrigger
    /// must re-read the same event tick-0 dispatched, not a different
    /// pattern's event at the same absolute row.
    public let overrideRows:       UnsafeMutablePointer<Int32>
    /// Per-channel MPE note id (D-53): the noteId the live UMP note-on was
    /// assigned, so per-note pitch-bend / pressure events route back to the
    /// voice that owns the note. 0 = no MPE note on this channel.
    public let voiceNoteIds:       UnsafeMutablePointer<UInt16>
    /// Per-channel hosted-instrument mask (D-35): 1 = the channel's
    /// instrument slot is a hosted plugin (music-device kind), so sequencer
    /// and UI-ring note events route to the node's `hostedMIDI` ring as raw
    /// MIDI instead of triggering the internal voice. Published by AudioHost
    /// in `publishInstrumentSlot` (the mask follows the slot kind) at slot
    /// install/unload; only the main thread writes it, the render paths only
    /// read it. Zeroed at allocation and never reset — mask lifetime is the
    /// slot's, not the transport's.
    public let hostedInstrumentChannels: UnsafeMutablePointer<UInt8>
    /// Per-channel last note pushed to a hosted instrument (D-35): the
    /// note-off dispatch needs the note number the hosted AU must release;
    /// tracker note-off rows usually carry no note byte. 0 = none pending.
    public let hostedNoteIds:      UnsafeMutablePointer<Int32>
    public let activeChannelIndices: UnsafeMutablePointer<Int>
    public var activeChannelCount: Int = 0
    public var baseTicksPerRow:    Int32 = 0   // saved value before EEx expands ticksPerRow
    public var currentRowIndex:    Int = 0
    /// Sub-tick phase owned by the render resources (D-52): the tick index
    /// within the current row [0, ticksPerRow). Replaces the old
    /// `samplesProcessed % ticksPerRow` derivation — samplesProcessed wrapped
    /// at 1e6, so after ~6 hours the modulo jumped mid-row, and any live
    /// ticksPerRow change relocated the tick boundary. The phase now advances
    /// and wraps against the LIVE ticksPerRow with no wrapped counter behind
    /// it. (`state.samplesProcessed` remains as an unbounded tick mirror for
    /// UI/tests; nothing derives timing from it anymore.)
    public var tickPhase:          Int32 = 0
    /// Metronome pitch (D-51): phase advance per sample in radians. The
    /// downbeat accent is a real frequency change (one octave up), not a
    /// phase preset — the old `metronomePhase = 1600 vs 800` rendered the
    /// same frequency half a cycle off while claiming a higher pitch.
    public var metronomePhaseIncrement: Float = 0.01
    /// Capacity of every pointer-backed scratch/sum/bus slab in this class and
    /// the hard ceiling of the engine↔wrapper maxFrames contract: the render
    /// block sub-chunks any host frame count into ≤maxFrames pieces (engine
    /// side of the contract, see `AudioRenderNode.renderBlock`), while
    /// RenderBlockWrapper must clamp the frames it forwards into
    /// plugin-facing buffers — instrumentScratch and the bus AudioBufferLists
    /// point at these same maxFrames-sized slabs (wrapper side of the
    /// contract, owned by AudioHost.swift).
    public let maxFrames: Int
    
    // Metronome and Limiter state
    public var metronomeAmplitude: Float = 0.0
    public var metronomePhase:     Float = 0.0
    public var limiterGain:        Float = 1.0
    /// Envelope for the offline render's master safety stage (see the
    /// limiter branch in `renderOffline` / `renderOfflineConcurrent`). Kept
    /// separate from `limiterGain` so an offline bounce never perturbs the
    /// realtime envelope and vice versa; reset to 1.0 at each offline
    /// session start (see `resetOfflineTickPhase`) and at playback start
    /// (see `resetForPlayback`) so bounces are deterministic.
    public var offlineLimiterGain: Float = 1.0
    public var sidechainPeak:      Float = 0.0

    public init(maxFrames: Int = 4096) {
        self.maxFrames = maxFrames
        voices           = .allocate(capacity: kMaxChannels)
        voices.initialize(repeating: SynthVoice(), count: kMaxChannels)
        channelVolumes   = .allocate(capacity: kMaxChannels)
        channelVolumes.initialize(repeating: 1.0, count: kMaxChannels)
        channelPans      = .allocate(capacity: kMaxChannels)
        channelPans.initialize(repeating: 0.5, count: kMaxChannels)
        channelMidiFlags = .allocate(capacity: kMaxChannels)
        channelMidiFlags.initialize(repeating: 0, count: kMaxChannels)
        channelMemory    = .allocate(capacity: kMaxChannels)
        channelMemory.initialize(repeating: 1, count: kMaxChannels)
        scratchL         = .allocate(capacity: maxFrames)
        scratchL.initialize(repeating: 0, count: maxFrames)
        scratchR         = .allocate(capacity: maxFrames)
        scratchR.initialize(repeating: 0, count: maxFrames)
        sumL             = .allocate(capacity: maxFrames)
        sumL.initialize(repeating: 0, count: maxFrames)
        sumR             = .allocate(capacity: maxFrames)
        sumR.initialize(repeating: 0, count: maxFrames)
        gainVector       = .allocate(capacity: kMaxChannels)
        gainVector.initialize(repeating: 1.0, count: kMaxChannels)
        interpScratch    = .allocate(capacity: maxFrames)
        interpScratch.initialize(repeating: 0, count: maxFrames)
        positionsScratch = .allocate(capacity: maxFrames)
        positionsScratch.initialize(repeating: 0, count: maxFrames)
        envelopeScratch  = .allocate(capacity: 32) // max points
        envelopeScratch.initialize(repeating: EnvelopePoint(pos: 0, val: 0), count: 32)
        scratchMono      = .allocate(capacity: maxFrames)
        scratchMono.initialize(repeating: 0, count: maxFrames)
        modBuffer        = .allocate(capacity: RenderResources.kModSlotCount)
        modBuffer.initialize(repeating: 0, count: RenderResources.kModSlotCount)
        pendingEffect    = .allocate(capacity: kMaxChannels)
        pendingEffect.initialize(repeating: 0, count: kMaxChannels)
        pendingParam     = .allocate(capacity: kMaxChannels)
        pendingParam.initialize(repeating: 0, count: kMaxChannels)
        overrideRows     = .allocate(capacity: kMaxChannels)
        overrideRows.initialize(repeating: 0, count: kMaxChannels)
        voiceNoteIds     = .allocate(capacity: kMaxChannels)
        voiceNoteIds.initialize(repeating: 0, count: kMaxChannels)
        hostedInstrumentChannels = .allocate(capacity: kMaxChannels)
        hostedInstrumentChannels.initialize(repeating: 0, count: kMaxChannels)
        hostedNoteIds    = .allocate(capacity: kMaxChannels)
        hostedNoteIds.initialize(repeating: 0, count: kMaxChannels)
        activeChannelIndices = .allocate(capacity: kMaxChannels)
        activeChannelIndices.initialize(repeating: 0, count: kMaxChannels)
        
        delayBuffersL = .allocate(capacity: kMaxChannels)
        delayBuffersR = .allocate(capacity: kMaxChannels)
        delayIndices  = .allocate(capacity: kMaxChannels)
        channelLatencies = .allocate(capacity: kMaxChannels)
        for i in 0..<kMaxChannels {
            delayBuffersL[i] = .allocate(capacity: maxDelayFrames)
            delayBuffersL[i].initialize(repeating: 0, count: maxDelayFrames)
            delayBuffersR[i] = .allocate(capacity: maxDelayFrames)
            delayBuffersR[i].initialize(repeating: 0, count: maxDelayFrames)
            delayIndices[i] = 0
            channelLatencies[i] = 0
        }

        // Aux buses
        busL        = .allocate(capacity: kAuxBusCount)
        busR        = .allocate(capacity: kAuxBusCount)
        busVolumes  = .allocate(capacity: kAuxBusCount)
        busVolumes.initialize(repeating: 1.0, count: kAuxBusCount)
        for b in 0..<kAuxBusCount {
            busL[b] = .allocate(capacity: maxFrames)
            busL[b].initialize(repeating: 0, count: maxFrames)
            busR[b] = .allocate(capacity: maxFrames)
            busR[b].initialize(repeating: 0, count: maxFrames)
        }
        sendAmounts = .allocate(capacity: kMaxChannels * kAuxBusCount)
        sendAmounts.initialize(repeating: 0, count: kMaxChannels * kAuxBusCount)

        // Per-thread voice scratch pool for concurrent offline render.
        threadScratchL         = .allocate(capacity: Self.voiceThreadSlots)
        threadScratchR         = .allocate(capacity: Self.voiceThreadSlots)
        threadScratchMono      = .allocate(capacity: Self.voiceThreadSlots)
        threadInterpScratch    = .allocate(capacity: Self.voiceThreadSlots)
        threadPositionsScratch = .allocate(capacity: Self.voiceThreadSlots)
        for t in 0..<Self.voiceThreadSlots {
            threadScratchL[t]         = .allocate(capacity: maxFrames)
            threadScratchL[t].initialize(repeating: 0, count: maxFrames)
            threadScratchR[t]         = .allocate(capacity: maxFrames)
            threadScratchR[t].initialize(repeating: 0, count: maxFrames)
            threadScratchMono[t]      = .allocate(capacity: maxFrames)
            threadScratchMono[t].initialize(repeating: 0, count: maxFrames)
            threadInterpScratch[t]    = .allocate(capacity: maxFrames)
            threadInterpScratch[t].initialize(repeating: 0, count: maxFrames)
            threadPositionsScratch[t] = .allocate(capacity: maxFrames)
            threadPositionsScratch[t].initialize(repeating: 0, count: maxFrames)
        }
    }

    deinit {
        for i in 0..<kMaxChannels {
            delayBuffersL[i].deallocate()
            delayBuffersR[i].deallocate()
        }
        delayBuffersL.deallocate()
        delayBuffersR.deallocate()
        delayIndices.deallocate()
        channelLatencies.deallocate()
        for b in 0..<kAuxBusCount {
            busL[b].deallocate()
            busR[b].deallocate()
        }
        busL.deallocate()
        busR.deallocate()
        busVolumes.deallocate()
        sendAmounts.deallocate()
        for t in 0..<Self.voiceThreadSlots {
            threadScratchL[t].deallocate()
            threadScratchR[t].deallocate()
            threadScratchMono[t].deallocate()
            threadInterpScratch[t].deallocate()
            threadPositionsScratch[t].deallocate()
        }
        threadScratchL.deallocate()
        threadScratchR.deallocate()
        threadScratchMono.deallocate()
        threadInterpScratch.deallocate()
        threadPositionsScratch.deallocate()
        voices.deallocate()
        channelVolumes.deallocate()
        channelPans.deallocate()
        channelMidiFlags.deallocate()
        channelMemory.deallocate()
        scratchL.deallocate()
        scratchR.deallocate()
        sumL.deallocate()
        sumR.deallocate()
        gainVector.deallocate()
        interpScratch.deallocate()
        positionsScratch.deallocate()
        envelopeScratch.deallocate()
        scratchMono.deallocate()
        modBuffer.deallocate()
        pendingEffect.deallocate()
        pendingParam.deallocate()
        overrideRows.deallocate()
        voiceNoteIds.deallocate()
        hostedInstrumentChannels.deallocate()
        hostedNoteIds.deallocate()
        activeChannelIndices.deallocate()
    }
}

// MARK: - Compiled Automation

/// One pre-parsed automation target plus its lane. Built on the publishing
/// thread inside `swapAutomationSnapshot` so the audio thread never sees the
/// target-ID string: no `split`, no `Int` parsing, no dictionary walk — just
/// a switch over `kind` into pre-validated indices. The `.mad` target-ID
/// string format itself is unchanged; only the audio-thread representation
/// differs.
internal struct CompiledAutomationEntry {
    enum Kind: UInt8 {
        case ignore        = 0   // non-native target (e.g. `plugin.*`) — UI-rate only
        case masterVolume  = 1
        case tempoBPM      = 2
        case channelVolume = 3
        case channelPan    = 4
        case channelSend   = 5
        case busVolume     = 6
    }
    var kind: Kind
    /// `.channel*` → channel index; `.busVolume` → bus index. Pre-validated
    /// at compile time against `kMaxChannels` / `kAuxBusCount`.
    var index: Int32
    /// `.channelSend` → destination bus; 0 otherwise.
    var bus: Int32
    var lane: AutomationLane
}

/// The atomic-swap payload for automation. The public API stays
/// `swapAutomationSnapshot(_: AutomationSnapshot)`; the render thread
/// evaluates only this parsed form.
internal final class CompiledAutomationSnapshot {
    let entries: ContiguousArray<CompiledAutomationEntry>
    /// The source snapshot, kept alive so lifetime semantics for any external
    /// holder are unchanged.
    let source: AutomationSnapshot

    init(_ snapshot: AutomationSnapshot) {
        var compiled: ContiguousArray<CompiledAutomationEntry> = []
        compiled.reserveCapacity(snapshot.lanes.count)
        for (target, lane) in snapshot.lanes {
            let (kind, index, bus) = AudioRenderNode.compileTarget(target)
            compiled.append(CompiledAutomationEntry(kind: kind, index: index, bus: bus, lane: lane))
        }
        self.entries = compiled
        self.source = snapshot
    }
}

// MARK: - Snapshot Grace Reclamation

/// Grace-queued release entry for a retired snapshot (song box, compiled
/// automation, or mod graph) or — with `isRawSlab == true` — for a retired
/// raw event slab freed via `queueRawDeallocationGraced`. One
/// `BitwiseCopyable` value keeps the SPSC grace queue allocation-free.
internal struct SnapshotGraceEntry: BitwiseCopyable {
    var raw: UInt          // pointer bit pattern (snapshot producers always non-zero; release is nil-safe)
    var epoch: UInt64      // `_audioEpoch` value read just after the swap
    var tries: UInt32      // MainActor drain passes this entry has waited
    /// false → `raw` is a retained Swift object, freed with `Unmanaged.release`.
    /// true  → `raw` is an owned raw allocation, freed with `deallocate()`.
    var isRawSlab: Bool
}

/// Bounded fallback: an entry whose grace epoch is never acked — audio thread
/// hung, or no render block ever ends because the engine is stopped — is
/// released after this many drain passes. A multi-second hang is unrecoverable
/// anyway, and an unbounded leak is the worse failure. At the 30 Hz Timeline
/// drain cadence this is ~8 s.
private let kGraceMaxDrainPasses: UInt32 = 240

// MARK: - AudioRenderNode

/// One sequencer→hosted-instrument MIDI event (D-35). `sampleOffset` is
/// relative to the START of the current output block; the consumer clamps it
/// into the block and time-orders its AURenderEvent chain, so a hosted note
/// lands at the same intra-block sample the internal voices trigger at.
/// `trackerChannel` is the full tracker channel the event is addressed to
/// (0...255 — the status nibble only holds 0...15, so the host's per-slot
/// routing keys on this field). -1 marks physical-MIDI input from the
/// host's CoreMIDI mirror, which carries no tracker channel.
public struct HostedMIDIEvent: BitwiseCopyable, Sendable {
    public var status: UInt8
    public var d1: UInt8
    public var d2: UInt8
    public var trackerChannel: Int32
    public var sampleOffset: Int32
    public init(status: UInt8, d1: UInt8, d2: UInt8, trackerChannel: Int32, sampleOffset: Int32) {
        self.status = status; self.d1 = d1; self.d2 = d2
        self.trackerChannel = trackerChannel
        self.sampleOffset = sampleOffset
    }
}

public final class AudioRenderNode: Sendable {
    private let _snapshotPtr: Atomic<UInt>
    /// Atomic pointer to the current `CompiledAutomationSnapshot`. The render
    /// thread reads it via `Unmanaged.takeUnretainedValue` with NO retain —
    /// lifetime is grace-guaranteed by `_audioEpoch` (see below). Main thread
    /// publishes via `swapAutomationSnapshot`, which pre-parses the lanes.
    private let _automationPtr: Atomic<UInt> = .init(0)
    /// Atomic pointer to the current `ModSnapshot`. Same no-retain read as
    /// automation; grace-released like the rest.
    private let _modPtr: Atomic<UInt> = .init(0)
    public let resources:  RenderResources
    nonisolated(unsafe) public let statePtr: UnsafeMutablePointer<EngineSharedState>
    public let sampleBank: UnifiedSampleBank
    public let eventBuffer: AtomicRingBuffer<TrackerEvent>
    /// D-35: sequencer→hosted-instrument staging ring. Producer = the render
    /// thread ONLY (the render block and the live-ring dispatch push note
    /// events for hosted-instrument channels here), keeping the SPSC
    /// discipline — physical-MIDI input stages through AudioHost's separate
    /// mirror ring, and the IO thread is the single consumer that drains
    /// BOTH rings into one event chain. Capacity 1024 — sized for a full
    /// tick of notes with headroom; a full ring drops the event (same
    /// overflow policy as the engine's eventBuffer).
    public let hostedMIDI = AtomicRingBuffer<HostedMIDIEvent>(capacity: 1024)
    /// Project sample rate in Hz. Fixed at render-node init — used in tick math
    /// (`samplesPerTick = sampleRate * 2.5 / bpm`), voice resampling, LUFS filters.
    public let sampleRate: Double
    /// Sized at 2048 entries — `push` silently drops when full, which would leak
    /// retained snapshots. 2048 absorbs realistic main-thread bursts (UI drag at
    /// 60 Hz between 30 Hz Timeline drains accumulates ~2 entries; project load
    /// might burst a handful) with multiple orders of magnitude of headroom.
    /// Carries legacy ungraced raw-pointer deallocations (`queueRawDeallocation`)
    /// only — retired *snapshots* AND epoch-graced raw event slabs
    /// (`queueRawDeallocationGraced`) go through the grace queue below.
    private let deallocationQueue: AtomicRingBuffer<UInt> = .init(capacity: 2048)
    /// SPSC grace queue for retired snapshots (song / automation / mod).
    /// Producer (the publishing thread, at swap time) and consumer (MainActor
    /// `processDeallocations`) both run off the render thread. Entries wait
    /// here until the audio thread's epoch proves the render block that could
    /// still have been using them has finished. Capacity 2048 — on overflow
    /// the retired snapshot leaks (never freed while possibly in use).
    private let snapshotDealloc: AtomicRingBuffer<SnapshotGraceEntry> = .init(capacity: 2048)
    /// Audio-thread grace epoch. The protocol that makes unretained snapshot
    /// reads safe. The counter ticks twice per render block, so the even
    /// values are exactly the block-END values:
    ///   • Render block ENTER: `_audioEpoch.add(1, .acquiring)` — MUST precede
    ///     the block's first snapshot load. The acquire is load-bearing: it
    ///     orders the snapshot load after the enter tick in both the compiler
    ///     and the hardware sense (a relaxed RMW could be reordered after the
    ///     later acquiring load, which would let a block's load escape its
    ///     own epoch bracket).
    ///   • Render block EXIT (defer): `_audioEpoch.add(1, .releasing)` — every
    ///     snapshot use in the block happened-before this store.
    ///   • Publisher: exchange the atomic pointer, then load the epoch and
    ///     stamp the retired snapshot with that raw value (parity is the
    ///     drain's business).
    ///   • MainActor drain: release ONLY when it observes an EVEN epoch
    ///     ≥ stamp + 2 — i.e. a render block that STARTED after the swap has
    ///     ENDED. There is deliberately no "even stamp ⇒ free immediately"
    ///     fast path; see the correctness argument.
    ///
    /// Correctness — the release condition guarantees every render block that
    /// could have loaded the retired pointer has ENDED:
    ///   • All `add(1)`s form one monotonic modification order. A block in
    ///     flight occupies [enter, exit] with exit = enter + 1, and every
    ///     even value is produced by some block's exit (a release). Observing
    ///     an even epoch V therefore proves that the block whose exit made V
    ///     — and, the audio thread being serial, every block before it — has
    ///     fully ended (the release exit publishes to the drain's acquire
    ///     read, so the block's whole snapshot use happened-before the free).
    ///   • Load-before-or-after: a block whose snapshot load returned the
    ///     retired pointer either (i) was in flight at the swap, or (ii)
    ///     started after it. In both parities the earliest even value ≥
    ///     stamp + 2 that can come into existence after the swap is the exit
    ///     of the FIRST block that starts after it (stamp even: its enter is
    ///     stamp+1, exit stamp+2; stamp odd: the unobserved-or-observed
    ///     in-flight block exits at stamp+1 — below the bar — and the
    ///     post-swap block enters stamp+2, exits stamp+3). So the release
    ///     cannot fire before that first post-swap block has ended — and
    ///     every block that was in flight at the swap ended even earlier
    ///     (serial thread, exits before the post-swap block's enter).
    ///   • No missed epoch: staleness can only make a read SMALLER. The
    ///     publisher's stamp (read after the exchange) may miss recent enter
    ///     increments — a smaller stamp LOWERS the bar (bar = stamp + 2) and
    ///     hastens the release. For the one-tick miss that is reachable —
    ///     the read missing a just-executed enter — that stays safe on its
    ///     own: the stamp lands on the missed block's pre-enter value, so
    ///     the bar (stamp + 2) is exactly the missed block's own exit store,
    ///     and the release cannot fire before the drain observes it. A
    ///     DEEPER stamp lag (missing several block ticks) has no such
    ///     structural guard — its exclusion rests on the documented
    ///     bounded-hardware-staleness assumption (see "What no epoch can
    ///     prove" below): a read would have to lag by multiple render
    ///     blocks (~1–20 ms), orders of magnitude past what cache
    ///     coherence allows (~100 ns). The drain's epochNow may likewise
    ///     lag the true counter, but any even value it observes was
    ///     produced by a real exit store, so what it proves (that block
    ///     ended) holds regardless of lag.
    ///   • Why the old even-stamp fast path was unsound: "I read an even
    ///     epoch" does NOT prove the audio thread is idle. The enter tick and
    ///     the publisher's read do not synchronize, so the read can miss a
    ///     just-executed enter and stamp an even value while a block is in
    ///     flight; the dangerous interleaving is exactly that block then
    ///     loading the retired pointer after the swap, with the drain freeing
    ///     on the even stamp. Waiting for an even epoch ≥ stamp + 2 closes
    ///     it: the unobserved in-flight block exits at stamp + 2 — the bar
    ///     lands exactly on its own exit store — so the earliest epoch the
    ///     release can fire on is that block's exit, which proves it ended.
    ///   • What no epoch can prove is that no FUTURE load is stale. That
    ///     rests on bounded hardware staleness — the same assumption every
    ///     RCU-style grace period makes: a load returning the retired pointer
    ///     must be coherence-ordered before the exchange's store, which
    ///     propagates through the coherence point in ~100 ns, far less than
    ///     the ≥ one render block (~1–20 ms) between the swap and the
    ///     earliest possible release point. By the time the drain frees, no
    ///     later load can still read the retired pointer.
    ///   • No ABA: retired pointers are never re-published — every swap
    ///     installs a freshly allocated box — so a stamp can never match a
    ///     different snapshot's lifetime. Even/odd never wraps in practice
    ///     (UInt64).
    private let _audioEpoch: Atomic<UInt64> = .init(0)
    private let tickAccumulator: Atomic<Double> = .init(0.0)
    /// Sub-tick phase for the offline render paths (`renderOffline` /
    /// `renderOfflineConcurrent`), packed like `tickAccumulator`: integer part
    /// = samples still owed to the current tick, fraction = tick-clock drift.
    /// Export loops call the offline render once per ~4096-frame buffer, so the
    /// phase must survive across calls — function locals reset it at every
    /// buffer boundary and the export runs fast and short. Kept separate from
    /// the realtime accumulator so an offline pass can never shift live
    /// playback timing. Zeroed by `resetForPlayback` and, per export session,
    /// by `resetOfflineTickPhase`.
    private let offlineTickAccumulator: Atomic<Double> = .init(0.0)
    /// Master-bus loudness + true-peak + phase metering. Writes back into
    /// `sharedState.{truePeak, lufsMomentary, lufsShortTerm, lufsIntegrated, phaseCorrelation}`
    /// at the end of every render block. Thread-safe by confinement: only the
    /// render thread touches it.
    public let masterMeter: MasterMeter = MasterMeter()

    /// Optional worker pool driving the parallel voice path inside the realtime
    /// render block. PRE-ARMED at init (D-56): threads and the fixed voice-pass
    /// body exist before the first render block, so enabling multicore never
    /// spawns threads or allocates on the audio thread. Lives for the engine's
    /// lifetime; `stop()` is called from `deinit`.
    public let voiceScheduler: RTVoiceScheduler = RTVoiceScheduler()
    /// Per-tick parameters for the pre-armed voice-pass body (D-56). The audio
    /// thread writes them immediately before `voiceScheduler.run(total:)`; the
    /// workers read them after their go-semaphore fires, which establishes
    /// happens-before with no locks. Plain fields — no allocation, no atomics.
    nonisolated(unsafe) var voicePassFrameCount: Int = 0
    nonisolated(unsafe) var voicePassSidechainSource: Int32 = 0
    nonisolated(unsafe) var voicePassSampleRate: Float = 0

    /// Flag-deferred meter reset (D-55): `resetForPlayback` runs on the main
    /// thread and can no longer call `masterMeter.reset()` directly — the
    /// render thread owns `masterMeter` (it processes it every block), so
    /// clearing its arrays from the main actor raced the per-block writes.
    /// The reset is requested here and consumed by the NEXT render block,
    /// which performs it between blocks on the thread that owns the meter.
    private let meterResetPending = Atomic<Bool>(false)

    nonisolated(unsafe) public var midiOut: (@Sendable (UInt8, UInt8, UInt8) -> Void)?
    nonisolated(unsafe) public var spatialPush: SpatialPushCallback?

    public var channelVolumesPtr: UnsafeMutablePointer<Float> { resources.channelVolumes }
    public var channelPansPtr: UnsafeMutablePointer<Float> { resources.channelPans }
    public var midiEnabledPtr: UnsafeMutablePointer<Int32> { resources.channelMidiFlags }

    public init(resources: RenderResources,
                statePtr: UnsafeMutablePointer<EngineSharedState>,
                bank: UnifiedSampleBank,
                eventBuffer: AtomicRingBuffer<TrackerEvent>,
                sampleRate: Double = 44100) {
        self.resources    = resources
        self.statePtr     = statePtr
        self.sampleBank   = bank
        self.eventBuffer  = eventBuffer
        self.sampleRate   = sampleRate
        self._snapshotPtr = Atomic<UInt>(0)

        // Pre-arm the multicore voice pool (D-56): workers and the fixed
        // voice-pass body are created HERE, off the audio thread. Spawning
        // them lazily from the render block put thread creation and a fresh
        // capturing closure on the RT thread at every flag flip. Spawning
        // cores-1 workers leaves one core for the audio thread itself; the
        // idle pool costs only semaphored threads until the opt-in flag is
        // set.
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount - 1)
        voiceScheduler.start(workerCount: min(cores, 8)) { [weak self] idx in
            self?.processParallelVoicePass(idx)
        }

        self.swapSnapshot(SongSnapshot.createEmpty())
    }

    deinit {
        voiceScheduler.stop()
        // The audio thread is gone by the time we're deallocating — no grace
        // protocol is needed, so current pointers release directly.
        let raw = _snapshotPtr.load(ordering: .relaxed)
        if raw != 0 { Unmanaged<SnapshotBox>.fromOpaque(UnsafeRawPointer(bitPattern: raw)!).release() }
        let aRaw = _automationPtr.load(ordering: .relaxed)
        if aRaw != 0 { Unmanaged<CompiledAutomationSnapshot>.fromOpaque(UnsafeRawPointer(bitPattern: aRaw)!).release() }
        let mRaw = _modPtr.load(ordering: .relaxed)
        if mRaw != 0 { Unmanaged<ModSnapshot>.fromOpaque(UnsafeRawPointer(bitPattern: mRaw)!).release() }
        while let entry = snapshotDealloc.pop() {
            releaseGraceEntry(entry)  // nil-safe (see its doc)
        }
        while let taggedRaw = deallocationQueue.pop() {
            let isRawPointer = (taggedRaw & 1) == 1
            let raw = taggedRaw & ~UInt(1)
            if let ptr = UnsafeMutableRawPointer(bitPattern: raw) {
                if isRawPointer { ptr.deallocate() }
                else { Unmanaged<SnapshotBox>.fromOpaque(ptr).release() }
            }
        }
    }

    public func swapSnapshot(_ new: SongSnapshot) {
        let newBox  = SnapshotBox(new)
        let newRaw  = UInt(bitPattern: Unmanaged.passRetained(newBox).toOpaque())
        let oldRaw  = _snapshotPtr.exchange(newRaw, ordering: .acquiringAndReleasing)
        if oldRaw != 0 { queueRetiredSnapshot(oldRaw) }
    }

    /// Main/publisher thread only (never the render thread). Stamps a retired
    /// snapshot pointer with the audio epoch — read AFTER the pointer exchange —
    /// and parks it on the grace queue.
    @inline(__always)
    private func queueRetiredSnapshot(_ raw: UInt) {
        let epoch = _audioEpoch.load(ordering: .acquiring)
        if !snapshotDealloc.push(SnapshotGraceEntry(raw: raw, epoch: epoch,
                                                    tries: 0, isRawSlab: false)) {
            // Grace queue full (2048 swaps while the audio thread is hung or
            // stopped). Deliberately leak rather than free: freeing here is
            // the one move that can tear a live snapshot out from under the
            // render thread.
        }
    }

    /// Publishes a new automation snapshot atomically. Pass `.empty` to clear all
    /// lanes. The publishing thread (main) pre-parses every lane's target ID
    /// into the allocation-free `CompiledAutomationSnapshot` the audio thread
    /// evaluates; the retired snapshot is grace-released on a later MainActor
    /// `processDeallocations`.
    public func swapAutomationSnapshot(_ new: AutomationSnapshot) {
        let newBox = CompiledAutomationSnapshot(new)
        let newRaw = UInt(bitPattern: Unmanaged.passRetained(newBox).toOpaque())
        let old = _automationPtr.exchange(newRaw, ordering: .acquiringAndReleasing)
        if old != 0 { queueRetiredSnapshot(old) }
    }

    /// Render-thread-only: reads the current automation snapshot WITHOUT a
    /// retain. Lifetime is grace-guaranteed: the retired snapshot is freed
    /// only after the render block that loaded it has published its closing
    /// epoch (see `_audioEpoch`).
    @inline(__always)
    fileprivate func currentAutomationSnapshot() -> CompiledAutomationSnapshot? {
        let raw = _automationPtr.load(ordering: .acquiring)
        guard raw != 0, let p = UnsafeRawPointer(bitPattern: raw) else { return nil }
        return Unmanaged<CompiledAutomationSnapshot>.fromOpaque(p).takeUnretainedValue()
    }

    /// Publishes a modulation graph atomically. Same lifecycle as automation —
    /// the audio thread reads without retaining; old snapshots wait on the
    /// grace queue and drain through `processDeallocations` on MainActor.
    public func swapModSnapshot(_ new: ModSnapshot) {
        let newRaw = UInt(bitPattern: Unmanaged.passRetained(new).toOpaque())
        let old = _modPtr.exchange(newRaw, ordering: .acquiringAndReleasing)
        if old != 0 { queueRetiredSnapshot(old) }
    }

    @inline(__always)
    fileprivate func currentModSnapshot() -> ModSnapshot? {
        let raw = _modPtr.load(ordering: .acquiring)
        guard raw != 0, let p = UnsafeRawPointer(bitPattern: raw) else { return nil }
        return Unmanaged<ModSnapshot>.fromOpaque(p).takeUnretainedValue()
    }

    /// Bounded retry budget for the validated offline retains below. A retry
    /// only happens when a swap lands inside the few-nanosecond load→retain
    /// window, so consecutive collisions are vanishingly rare. After the
    /// budget the offline pass proceeds WITHOUT the snapshot — callers treat
    /// nil as "no lanes" (see `renderOffline`) — which degrades the export
    /// instead of risking a use-after-free, and never spins unboundedly on a
    /// background thread.
    private static let kRetainedSnapshotLoadAttempts = 8

    /// Offline/background path: returns an +1 `Unmanaged` the caller must
    /// `release()`. The realtime grace epoch only covers the render block —
    /// offline renders run for minutes on a worker thread and outlive any
    /// grace window, so they hold a real retain (ARC is fine off the RT
    /// thread).
    ///
    /// A plain load→retain is NOT safe: between the two steps the publisher
    /// can swap the pointer and the MainActor drain can grace-release the
    /// retired object, leaving our retain running on freed memory (nothing
    /// defers that release for this thread — it does not participate in the
    /// epoch). This is closed with a VALIDATED retain: load → retain →
    /// re-load → compare. Soundness: if the re-load still returns the same
    /// raw value, the swap that would retire the object has not yet become
    /// visible to this thread; the drain's free is causally ordered after
    /// that swap on the publishing thread, so on arm64 (multi-copy atomic)
    /// and x86 (TSO) it cannot have been observed by us either — the
    /// refcount our retain incremented was still live. A retired object is
    /// never re-published, so a matching re-load can only mean "still
    /// current". On a mismatch we undo the retain (the retired copy is the
    /// grace queue's problem) and retry.
    @inline(__always)
    fileprivate func retainedAutomationSnapshot() -> Unmanaged<CompiledAutomationSnapshot>? {
        for _ in 0..<Self.kRetainedSnapshotLoadAttempts {
            let raw = _automationPtr.load(ordering: .acquiring)
            guard raw != 0, let p = UnsafeRawPointer(bitPattern: raw) else { return nil }
            let held = Unmanaged<CompiledAutomationSnapshot>.fromOpaque(p).retain()
            if _automationPtr.load(ordering: .acquiring) == raw { return held }
            held.release()
        }
        return nil
    }

    /// Offline/background counterpart of `retainedAutomationSnapshot` — same
    /// validated load→retain→re-load protocol, same nil-after-budget fallback.
    @inline(__always)
    fileprivate func retainedModSnapshot() -> Unmanaged<ModSnapshot>? {
        for _ in 0..<Self.kRetainedSnapshotLoadAttempts {
            let raw = _modPtr.load(ordering: .acquiring)
            guard raw != 0, let p = UnsafeRawPointer(bitPattern: raw) else { return nil }
            let held = Unmanaged<ModSnapshot>.fromOpaque(p).retain()
            if _modPtr.load(ordering: .acquiring) == raw { return held }
            held.release()
        }
        return nil
    }

    @MainActor
    public func processDeallocations() {
        MainActor.assertIsolated()
        while let taggedRaw = deallocationQueue.pop() {
            let isRawPointer = (taggedRaw & 1) == 1
            let raw = taggedRaw & ~UInt(1)
            if let ptr = UnsafeMutableRawPointer(bitPattern: raw) {
                if isRawPointer { ptr.deallocate() }
                else { Unmanaged<SnapshotBox>.fromOpaque(ptr).release() }
            }
        }
        // Grace-drain retired snapshots / raw slabs. EVERY entry is examined
        // each pass, and every unsatisfied entry is re-queued with `tries`
        // advanced — so all stuck entries age in parallel and
        // kGraceMaxDrainPasses bounds each entry's wait at ~8 s no matter how
        // many pile up behind a hung audio thread. (Aging only the queue head
        // per pass would make the bound 240·N passes for N stuck entries —
        // hours for a full 2048-entry queue.)
        // An entry is satisfied only when the drain observes an EVEN epoch
        // ≥ stamp + 2: a render block that started after the swap has ended,
        // so every block that could have loaded the retired pointer has ended
        // (full argument at the `_audioEpoch` protocol comment). There is no
        // even-stamp fast path — an observed-even epoch does not prove the
        // audio thread is idle, because the publisher's stamp read can miss a
        // just-executed enter increment. Deferred entries are re-pushed in the
        // order this pass popped them (stamp order as long as no publisher
        // interleaves; SPSC ring order may shift by pushes that happen between
        // drain passes — harmless: ordering only affects aging fairness, never
        // the release condition).
        let epochNow = _audioEpoch.load(ordering: .acquiring)
        var deferred: ContiguousArray<SnapshotGraceEntry> = []
        while let entry = snapshotDealloc.pop() {
            let satisfied = (epochNow & 1) == 0 && epochNow >= entry.epoch &+ 2
            if satisfied || entry.tries >= kGraceMaxDrainPasses {
                releaseGraceEntry(entry)
                continue
            }
            var retried = entry
            retried.tries += 1
            deferred.append(retried)
        }
        for entry in deferred {
            // Re-queue. A push can only fail if a concurrent publisher filled
            // the ring during this pass (the publisher is normally this same
            // main thread); on failure deliberately leak — never free an
            // entry whose grace epoch has not been acked. Same policy as the
            // queue-full branches in queueRetiredSnapshot below.
            _ = snapshotDealloc.push(entry)
        }
    }

    /// Frees one grace-queued artifact. Raw slabs are plain malloc memory
    /// (`deallocate`); snapshots are retained Swift classes (`release` — a
    /// class release does not depend on the static type used to form the
    /// Unmanaged).
    ///
    /// Nil-safe: a 0 bit pattern releases nothing instead of crashing. The
    /// snapshot producers can never emit 0 (`queueRetiredSnapshot` is fed
    /// only non-zero exchange results), so this guards exclusively the raw
    /// slab path — `queueRawDeallocationGraced` takes a non-optional
    /// pointer, but Swift non-optional raw pointers can still carry a NULL
    /// converted from C. Dropping the free beats faulting the main thread
    /// in `processDeallocations` (the alternative — rejecting at enqueue —
    /// cannot detect it: `UInt(bitPattern:)` of a NULL pointer is 0, which
    /// is indistinguishable from "no allocation" only after the fact).
    @inline(__always)
    private func releaseGraceEntry(_ entry: SnapshotGraceEntry) {
        guard let ptr = UnsafeMutableRawPointer(bitPattern: entry.raw) else { return }
        if entry.isRawSlab {
            ptr.deallocate()
        } else {
            Unmanaged<AnyObject>.fromOpaque(ptr).release()
        }
    }

    /// Legacy (UNGRACED) raw-pointer free — deferred only to the next
    /// MainActor drain pass, with NO epoch protection. Do NOT use this for an
    /// events slab the audio thread can still reach through a retired
    /// `SongSnapshot` — that is the exact one-block use-after-free window
    /// `queueRawDeallocationGraced` closes. Kept only for pointers that are
    /// provably unreachable from the render thread.
    public func queueRawDeallocation(_ ptr: UnsafeMutableRawPointer) {
        _ = deallocationQueue.push(UInt(bitPattern: ptr) | 1)
    }

    /// Epoch-graced raw-slab free — the contract TrackerUI (midiui) calls
    /// after every snapshot publish. Signature:
    /// `queueRawDeallocationGraced(_ ptr: UnsafeMutableRawPointer)`.
    ///
    /// Protocol (caller side, see TrackerUI.newDocument): publish the NEW
    /// snapshot FIRST (`Timeline.publishSnapshot` → `swapSnapshot`), then
    /// queue the old events slab here, on the same thread. The epoch stamp
    /// below is read after that swap in program order, so it carries the same
    /// guarantee as `queueRetiredSnapshot`: any render block still holding
    /// the retired `SongSnapshot` — and through it the old slab — published
    /// its odd enter-epoch before the swap, and the MainActor drain defers
    /// the `deallocate()` until a later render block's closing epoch store
    /// proves every block that could still reach the slab has ended (see the
    /// `_audioEpoch` protocol comment). The
    /// ungraced `queueRawDeallocation` freed on the next drain pass
    /// regardless of the epoch, leaving a one-block use-after-free window on
    /// every project load.
    ///
    /// `ptr` must be a `UnsafeMutablePointer<TrackerEvent>.allocate(capacity:
    /// kMaxChannels * 64 * 100)` slab (16-byte-aligned malloc memory) that
    /// the audio thread can no longer reach except through retired snapshots.
    /// Ownership transfers here; on grace-queue overflow the slab leaks
    /// rather than risking a tear (same policy as retired snapshots).
    public func queueRawDeallocationGraced(_ ptr: UnsafeMutableRawPointer) {
        let epoch = _audioEpoch.load(ordering: .acquiring)
        _ = snapshotDealloc.push(SnapshotGraceEntry(raw: UInt(bitPattern: ptr),
                                                    epoch: epoch, tries: 0,
                                                    isRawSlab: true))
    }

    /// Call this when starting playback so tick 0 fires at sample 0 (no startup silence).
    /// With the floor-based scheduler, 0.0 means "fire tick at next sample" — the default.
    public func resetForPlayback() {
        tickAccumulator.store(0.0, ordering: .relaxed)
        offlineTickAccumulator.store(0.0, ordering: .relaxed)
        // Reset the tick clock so playback begins at tick 0 of the first row:
        // the phase lives in RenderResources (D-52), samplesProcessed is the
        // legacy mirror.
        statePtr.pointee.samplesProcessed = 0
        // Reset per-channel state for clean start
        let res = resources
        res.baseTicksPerRow = 0
        res.tickPhase = 0
        for ch in 0..<kMaxChannels {
            res.channelMemory[ch] = 1  // Default to instrument 1 (MOD convention)
            res.pendingEffect[ch] = 0
            res.pendingParam[ch] = 0
            res.overrideRows[ch] = 0
            res.voiceNoteIds[ch] = 0
            res.hostedNoteIds[ch] = 0
            res.voices[ch].active = false
        }
        res.activeChannelCount = 0
        // Re-arm the offline master limiter envelope to unity so consecutive
        // bounces of the same project stay deterministic instead of
        // inheriting the previous pass's gain.
        res.offlineLimiterGain = 1.0
        // V12-0: re-arm the REALTIME limiter envelope too. Play is a transport
        // restart, so the next take starts from unity gain — without this,
        // attenuation left over from the previous run (which ended mid-gain)
        // persisted into the new one and the first bars played quieter. The
        // single aligned Float store cannot tear; a block in flight may apply
        // the new unity gain one sample early, bounded by the limiter's fast
        // attack — the same trade resetForPlayback already makes for every
        // other RenderResources field it resets.
        res.limiterGain = 1.0
        // Reset metering — integrated LUFS + running true-peak restart at each
        // play. Deferred (D-55): the flag is consumed by the NEXT render block,
        // which owns masterMeter and resets it between blocks.
        meterResetPending.store(true, ordering: .releasing)
    }

    /// Zeroes the offline tick phase so the next `renderOffline` /
    /// `renderOfflineConcurrent` call fires tick 0 at its first sample.
    /// Export callers invoke this once per render session (each fresh
    /// `EngineSharedState`); within a session the accumulator persists across
    /// the per-buffer calls, keeping sub-tick phase continuous. The offline
    /// master limiter envelope is re-armed here with the same per-session
    /// scope: unity gain at the first buffer, carried across the buffers of
    /// one session (see `offlineLimiterGain`).
    public func resetOfflineTickPhase() {
        offlineTickAccumulator.store(0.0, ordering: .relaxed)
        resources.offlineLimiterGain = 1.0
        // Fresh tick phase: the phase lives in RenderResources (D-52), so an
        // offline session must not inherit whatever tick index the live
        // transport stopped on.
        resources.tickPhase = 0
        // D-48 — voice quiesce at the export/freeze boundary. Every caller of
        // this method runs it AFTER the live render path is suspended (and
        // drained), so deactivating the voices here cannot race the render
        // block — while a sustained live note at the boundary would otherwise
        // ring straight into the head of the bounce. Also zeroes the
        // active-channel list the offline render loops walk.
        for ch in 0..<kMaxChannels {
            resources.voices.advanced(by: ch).pointee.active = false
        }
        resources.activeChannelCount = 0
        // Zero the click state the live path may have left decaying in the
        // shared RenderResources: the offline metronome stage reads the same
        // amplitude, so a click toggled off shortly before an export would
        // otherwise leak a residue into the head of a click-free bounce. The
        // first tick-0 dispatch re-arms the amplitude when the export's
        // metronome flag is set, so this cannot mute an intended click. The
        // pitch increment returns to its base rate too — a mid-accent pause
        // must not leave the next session's click one octave up.
        resources.metronomeAmplitude = 0.0
        resources.metronomePhase = 0.0
        resources.metronomePhaseIncrement = 0.01
    }

    // MARK: - Plugin Delay Compensation

    /// Runtime per-channel latency (samples) for the PDC delay branch.
    /// AudioHost calls this once AUv3 plugins load (or their reported latency
    /// changes); the render block reads `resources.channelLatencies[ch]` at
    /// the top of every voice pass.
    ///
    /// RT safety: a single aligned 8-byte store — single-copy-atomic on arm64
    /// and x86_64, so the render thread can never observe a torn value and no
    /// fence is needed. Worst interleaving (the store lands mid-block) just
    /// applies the new read offset from the next sample on; the delay ring's
    /// write index advances independently of `lat`, so a mid-block change can
    /// shift the read position but can never corrupt the ring. Samples are
    /// clamped to the PDC ring capacity.
    public func setChannelLatency(channel: Int, samples: Int32) {
        precondition(channel >= 0 && channel < kMaxChannels,
                     "setChannelLatency: channel \(channel) out of range (0..<\(kMaxChannels))")
        let clamped = max(0, min(Int(samples), resources.maxDelayFrames - 1))
        resources.channelLatencies[channel] = clamped
    }

    // MARK: - Mute/Solo Matrix (V27-0)

    /// Publishes the UI's mute/solo matrix into the engine-side mask consumed
    /// by every render path. Publisher thread only (main/UI); the render
    /// thread reads the masks with plain loads.
    ///
    /// Call this whenever a channel's mute or solo state changes (a 30 Hz sync
    /// from the UI's mute/solo pointers also works and is the cheapest
    /// wiring). Once the mask is published, mute/solo no longer depends on the
    /// periodic zero-write into `channelVolumesPtr`: the mask gates the mix
    /// stage itself, downstream of every volume write, so an automation lane
    /// cannot resurrect a muted channel within one row. The legacy zero-write
    /// stays harmless and can coexist with this mask.
    ///
    /// `mutes[ch] != 0` silences channel ch; if any `solos[ch] != 0`, only
    /// soloed channels sound. Offline exports build a fresh `EngineSharedState`
    /// whose masks are empty, so bounces ignore the live matrix (a frozen
    /// export renders what is actually played).
    public func publishMuteSolo(mutes: UnsafePointer<Int32>, solos: UnsafePointer<Int32>) {
        var mute = ChannelMask()
        var solo = ChannelMask()
        var anySolo: Int32 = 0
        for ch in 0..<kMaxChannels {
            if mutes[ch] != 0 { mute.set(ch) }
            if solos[ch] != 0 { solo.set(ch); anySolo = 1 }
        }
        // Multi-word store racing the render thread can at worst show a
        // transiently inconsistent matrix for one block (no torn scalar, no
        // memory unsafety) — the same benign-race class as the other
        // single-writer shared-state fields.
        statePtr.pointee.channelMuteMask = mute
        statePtr.pointee.channelSoloMask = solo
        statePtr.pointee.anyChannelSolo = anySolo
    }

    // MARK: - Offline Bounce Bounds (V8-3)

    /// Hard ceiling for a single offline bounce (export / stems / freeze).
    /// Pathological projects (songLength 999 at minimum BPM and maximum
    /// ticksPerRow) compute multi-billion-frame lengths that overflowed the
    /// callers' `UInt32` frame count and asked `freezeChannel` for multi-
    /// gigabyte buffers. The cap bounds the worst allocation at two ~512 MiB
    /// Float buffers (~50 min at 44.1 kHz, ~11 min at 192 kHz) and keeps every
    /// frame count far below the UInt32 wrap.
    public static let kMaxOfflineRenderFrames: Int = 1 << 27

    /// Computes the offline bounce length in frames for a song, saturating
    /// instead of wrapping and clamping to `kMaxOfflineRenderFrames`.
    ///
    /// The `truncated` flag is the user-visible-status hook: callers surface
    /// it (e.g. "bounce truncated at N frames") instead of letting the length
    /// arithmetic silently wrap. All three AudioHost offline paths
    /// (`exportAudio` / `exportStems` / `freezeChannel`) take `totalFrames`,
    /// their buffer sizing and their render-loop bound from this one helper,
    /// so the cap holds everywhere a bounce length is computed.
    public static func offlineBounceFrames(songLength: Int, ticksPerRow: Int,
                                           bpm: Int, sampleRate: Double) -> (frames: Int, truncated: Bool) {
        let samplesPerTick = (max(8000.0, sampleRate) * 2.5) / Double(max(32, bpm))
        let raw = Double(max(0, songLength)) * 64.0
            * samplesPerTick * Double(max(1, ticksPerRow))
        if raw <= Double(kMaxOfflineRenderFrames) {
            return (Int(raw), false)
        }
        return (kMaxOfflineRenderFrames, true)
    }

    // MARK: - Automation evaluator

    /// Walks every pre-parsed automation entry and writes its lane's value at
    /// `beat` into the matching RT-visible parameter. Called at row boundaries
    /// — fast enough to be fine inside the audio callback (single flat scan
    /// per row, ~30 Hz at 125 BPM).
    ///
    /// Target ID grammar (parsed at publish time on the main thread by
    /// `compileTarget`; never parsed on the audio thread):
    ///   ch.<N>.volume        → res.channelVolumes[N]
    ///   ch.<N>.pan           → res.channelPans[N]
    ///   ch.<N>.send.<bus>    → res.sendAmounts[N * kAuxBusCount + bus]
    ///   bus.<B>.volume       → res.busVolumes[B]
    ///   master.volume        → state.pointee.masterVolume
    ///
    /// Unknown target IDs are ignored — callers can stash custom IDs (e.g. plugin
    /// parameter automation) in the same bank and route them elsewhere.
    /// Evaluates the modulation graph: populates `res.modBuffer` for each
    /// source, then sweeps slots and accumulates `source × amount` into the
    /// corresponding destination. Bipolar slots scale to `[-amount, +amount]`,
    /// unipolar to `[0, amount]`. Called once per row tick from
    /// `processTickSequencer` immediately after automation, so modulation
    /// stacks on top of automation values rather than overwriting them.
    @inline(__always)
    fileprivate static func evaluateModulation(
        _ mod: ModSnapshot,
        beat: Double,
        sampleRate: Double,
        res: RenderResources,
        state: UnsafeMutablePointer<EngineSharedState>
    ) {
        // Phase 1 — populate sources into res.modBuffer.
        // beat-time = beat / (bpm/60), but we already have `beat` so derive seconds.
        let secs = beat * 60.0 / Double(max(1, state.pointee.bpm))
        for (i, src) in mod.sources.enumerated() where i < RenderResources.kModSlotCount {
            switch src.kind {
            case .lfo:
                let rate = Float(bitPattern: src.param)
                res.modBuffer[i] = sinf(2.0 * .pi * rate * Float(secs))
            case .sidechainPeak:
                res.modBuffer[i] = res.sidechainPeak
            case .envelope:
                // Reserved — not driven yet. Stays at last-written value.
                break
            case .midiCC:
                // CC values arrive on the eventBuffer; for v1 we leave the slot
                // as last-known. A future MIDI dispatcher will write into it.
                break
            }
        }
        // Phase 2 — apply slots in pre-sorted order.
        guard let slotsPtr = mod.slotsPtr else { return }
        for i in 0..<mod.slots.count {
            let s = slotsPtr[i]
            let srcIdx = Int(s.sourceIndex)
            guard srcIdx >= 0 && srcIdx < RenderResources.kModSlotCount else { continue }
            let raw = res.modBuffer[srcIdx]
            // Unipolar shifts [-1,1] → [0,1] so a sin LFO modulates positive-only.
            let value = s.bipolar ? raw * s.amount : (raw + 1) * 0.5 * s.amount
            switch s.destinationKind {
            case .channelVolume:
                let ch = Int(s.destinationIndex)
                if ch >= 0 && ch < kMaxChannels {
                    res.channelVolumes[ch] = max(0, res.channelVolumes[ch] + value)
                }
            case .channelPan:
                let ch = Int(s.destinationIndex)
                if ch >= 0 && ch < kMaxChannels {
                    res.channelPans[ch] = max(0, min(1, res.channelPans[ch] + value))
                }
            case .channelSend:
                let packed = Int(s.destinationIndex)
                let ch  = packed / kAuxBusCount
                let bus = packed % kAuxBusCount
                if ch >= 0 && ch < kMaxChannels && bus >= 0 && bus < kAuxBusCount {
                    let idx = ch * kAuxBusCount + bus
                    res.sendAmounts[idx] = max(0, min(1, res.sendAmounts[idx] + value))
                }
            case .busVolume:
                let bus = Int(s.destinationIndex)
                if bus >= 0 && bus < kAuxBusCount {
                    res.busVolumes[bus] = max(0, res.busVolumes[bus] + value)
                }
            case .masterVolume:
                state.pointee.masterVolume = max(0, state.pointee.masterVolume + value)
            }
        }
    }

    // MARK: - Shared Automation Target Grammar (V27-1)

    /// Parsed automation lane target ID — the ONE grammar for lane IDs, shared
    /// by the engine's publisher-side compiler and by any UI that needs to
    /// know which parameter a lane drives (Timeline's automated-channel
    /// mirror previously re-parsed the string with a diverging
    /// `parts.count == 3` + default-splitting rule while the engine kept
    /// empty subsequences and accepted `count >= 3`, so the two disagreed on
    /// malformed IDs like `"ch..volume"` or trailing junk).
    ///
    /// Grammar (exact component match, empty components dropped — an empty
    /// component is never a wildcard):
    ///   master.volume          → .masterVolume
    ///   tempo.bpm              → .tempoBPM
    ///   ch.<N>.volume          → .channelVolume(ch: N)
    ///   ch.<N>.pan             → .channelPan(ch: N)
    ///   ch.<N>.send.<bus>      → .channelSend(ch: N, bus: bus)
    ///   bus.<B>.volume         → .busVolume(bus: B)
    /// Anything else — wrong arity, non-numeric index, out-of-range channel/
    /// bus, unknown attribute — is `.unrecognized`.
    public enum AutomationTargetID: Equatable, Sendable {
        case masterVolume
        case tempoBPM
        case channelVolume(ch: Int)
        case channelPan(ch: Int)
        case channelSend(ch: Int, bus: Int)
        case busVolume(bus: Int)
        case unrecognized
    }

    /// Parses one automation target ID. Publishing/UI thread only — it splits
    /// and parses the string, so it must never run on the render thread (the
    /// audio thread sees only the pre-parsed `CompiledAutomationEntry`s).
    public static func parseAutomationTarget(_ target: String) -> AutomationTargetID {
        if target == "master.volume" { return .masterVolume }
        if target == "tempo.bpm" { return .tempoBPM }
        let parts = target.split(separator: ".")
        guard (parts.count == 3 || parts.count == 4),
              let idx = Int(parts[1]) else { return .unrecognized }
        switch (parts[0], parts.count) {
        case ("ch", 3):
            guard idx >= 0, idx < kMaxChannels else { return .unrecognized }
            switch parts[2] {
            case "volume": return .channelVolume(ch: idx)
            case "pan":    return .channelPan(ch: idx)
            default:       return .unrecognized
            }
        case ("ch", 4):
            guard idx >= 0, idx < kMaxChannels, parts[2] == "send",
                  let bus = Int(parts[3]), bus >= 0, bus < kAuxBusCount else { return .unrecognized }
            return .channelSend(ch: idx, bus: bus)
        case ("bus", 3):
            guard idx >= 0, idx < kAuxBusCount, parts[2] == "volume" else { return .unrecognized }
            return .busVolume(bus: idx)
        default:
            return .unrecognized
        }
    }

    /// Parses one automation target ID into its audio-thread representation.
    /// Publishing thread ONLY (called from `CompiledAutomationSnapshot.init`
    /// during `swapAutomationSnapshot`) — it splits and parses the string, so
    /// it must never run on the render thread. Grammar shared with the UI via
    /// `parseAutomationTarget` (V27-1); `.mad` format unchanged.
    fileprivate static func compileTarget(
        _ target: String
    ) -> (CompiledAutomationEntry.Kind, Int32, Int32) {
        switch parseAutomationTarget(target) {
        case .masterVolume:
            return (.masterVolume, 0, 0)
        case .tempoBPM:
            // Global tempo automation. Lane writes a BPM in [20, 999]; the
            // sequencer reads state.pointee.bpm at the start of every row to
            // recompute samplesPerTick, so a per-row update is the natural
            // resolution. Out-of-range values are clamped at evaluation time —
            // preventing a stray lane from grinding the engine to a halt or
            // chirping it.
            return (.tempoBPM, 0, 0)
        case .channelVolume(let ch): return (.channelVolume, Int32(ch), 0)
        case .channelPan(let ch):    return (.channelPan,    Int32(ch), 0)
        case .channelSend(let ch, let bus):
            return (.channelSend, Int32(ch), Int32(bus))
        case .busVolume(let bus):    return (.busVolume, Int32(bus), 0)
        case .unrecognized:          return (.ignore, 0, 0)
        }
    }

    @inline(__always)
    fileprivate static func applyAutomation(
        _ auto: CompiledAutomationSnapshot,
        beat: Double,
        res: RenderResources,
        state: UnsafeMutablePointer<EngineSharedState>
    ) {
        // Pre-parsed entries — no dictionary walk, no string split, no Int
        // parsing, no heap traffic on the audio thread.
        let entries = auto.entries
        for i in 0..<entries.count {
            let e = entries[i]
            guard let v = e.lane.evaluate(at: beat) else { continue }
            applyTarget(e, value: v, res: res, state: state)
        }
    }

    @inline(__always)
    private static func applyTarget(
        _ t: CompiledAutomationEntry,
        value: Float,
        res: RenderResources,
        state: UnsafeMutablePointer<EngineSharedState>
    ) {
        switch t.kind {
        case .ignore:
            break
        case .masterVolume:
            state.pointee.masterVolume = max(0, value)
        case .tempoBPM:
            state.pointee.bpm = max(20, min(999, Int32(value.rounded())))
        case .channelVolume:
            res.channelVolumes[Int(t.index)] = max(0, value)
        case .channelPan:
            res.channelPans[Int(t.index)] = min(1, max(0, value))
        case .channelSend:
            res.sendAmounts[Int(t.index) * kAuxBusCount + Int(t.bus)] = max(0, value)
        case .busVolume:
            res.busVolumes[Int(t.index)] = max(0, value)
        }
    }

    // MARK: - MIDI Dispatch (shared by arrangement clips and session live cells)

    @inline(__always)
    private static func dispatchMIDI(
        ev: ClipMIDIEvent,
        ch: Int,
        snap: SongSnapshot,
        res: RenderResources,
        voicePtr: UnsafeMutablePointer<SynthVoice>,
        hostedRing: AtomicRingBuffer<HostedMIDIEvent>? = nil,
        frameOffset: Int = 0
    ) {
        switch ev.kind {
        case .noteOff:
            // D-35: hosted channels release the HOSTED note — the same rule
            // the pattern tick-0 dispatch applies: the note-off row carries
            // no reliable note byte, so the hosted AU releases the number
            // the matching note-on recorded in res.hostedNoteIds. The
            // internal-voice deactivation stays harmless for hosted channels
            // (their internal voice never triggered). Offline paths pass no
            // ring — nothing staged, the internal deactivation alone runs.
            if res.hostedInstrumentChannels[ch] != 0, let ring = hostedRing,
               res.hostedNoteIds[ch] != 0 {
                ring.push(HostedMIDIEvent(
                    status: UInt8(0x80 | (ch & 0x0F)),
                    d1: UInt8(max(0, min(127, Int(res.hostedNoteIds[ch])))),
                    d2: 0,
                    trackerChannel: Int32(ch),
                    sampleOffset: Int32(clamping: frameOffset)))
                res.hostedNoteIds[ch] = 0
            }
            voicePtr.pointee.active = false
        case .noteOn:
            let instID = ev.instrument
            guard instID > 0 && instID < 256 else { return }
            res.channelMemory[ch] = instID
            let inst = snap.instruments[instID]
            let noteNum = max(0, min(127, ev.note))
            // D-35: a hosted instrument slot replaces the internal voice —
            // the note goes to the host's MIDI staging ring as raw MIDI and
            // no internal region lookup/trigger runs. Clip events carry a
            // MIDI note number directly (unlike the pattern path's value1
            // frequency), so d1 needs no A440 re-derivation. With no ring
            // (offline export paths pass nil) the hosted channel falls
            // through to the region lookup below, which drops the note — a
            // hosted slot has no SampleRegions — matching the pre-D-35
            // offline silence.
            if res.hostedInstrumentChannels[ch] != 0, let ring = hostedRing {
                res.hostedNoteIds[ch] = Int32(noteNum)
                ring.push(HostedMIDIEvent(
                    status: UInt8(0x90 | (ch & 0x0F)),
                    d1: UInt8(noteNum),
                    d2: UInt8(max(0, min(127, ev.velocity))),
                    trackerChannel: Int32(ch),
                    sampleOffset: Int32(clamping: frameOffset)))
                return
            }
            let freq = Float(440.0 * pow(2.0, Double(noteNum - 69) / 12.0))
            guard let region = inst.region(for: noteNum) else { return }
            let velF = Float(max(0, min(127, ev.velocity))) / 127.0
            // V4-4/D-54: a region with a content-rate field is triggered
            // through the dedicated rateHz basis; the A440-derived
            // `frequency` stays the legacy fallback for regions without one.
            // note/rootNote ride ONLY with the rateHz basis — the fallback
            // frequency already encodes the note, so the root transpose would
            // double-apply. noteNum is pre-clamped to 0...127 here, so the
            // content rate alone gates the transpose.
            let rateHz = region.naturalRateHz
            let contentBasis = rateHz.isFinite && rateHz > 0
            voicePtr.pointee.trigger(
                frequency: freq,
                rateHz: rateHz,
                velocity: velF,
                offset: region.offset,
                length: region.length,
                isStereo: region.isStereo,
                loopType: region.loopType,
                loopStart: region.loopStart,
                loopLength: region.loopLength,
                volumeEnvelope: inst.volumeEnvelope,
                panningEnvelope: inst.panningEnvelope,
                pitchEnvelope: inst.pitchEnvelope,
                volumeEnvOn: snap.volEnvEnabled[instID] != 0,
                panningEnvOn: snap.panEnvEnabled[instID] != 0,
                pitchEnvOn: snap.pitchEnvEnabled[instID] != 0,
                finetune: region.finetune,
                note: contentBasis ? noteNum : 60,
                rootNote: contentBasis ? region.rootNote : 60,
                defaultPan: res.channelPans[ch]
            )
        }
    }

    // MARK: - Shared Sequencer Tick Logic

    /// Processes one sequencer tick: row advancement, event dispatch, per-tick effects, and
    /// active-channel list building. Called from both renderBlock (real-time) and renderOffline.
    ///
    /// - Parameters:
    ///   - currentTick: The tick index within the current row (0-based).
    ///   - wrapOnEnd:   `true` → loop to order 0 when song ends (live playback);
    ///                  `false` → set `isPlaying = 0` and return `true` (offline render).
    /// - Returns: `true` only when `wrapOnEnd == false` and the song has reached its end.
    @inline(__always)
    @discardableResult
    private static func processTickSequencer(
        snap:        SongSnapshot,
        state:       UnsafeMutablePointer<EngineSharedState>,
        res:         RenderResources,
        currentTick: Int,
        wrapOnEnd:   Bool,
        sampleRate:  Double = 44100,
        auto:        CompiledAutomationSnapshot? = nil,
        mod:         ModSnapshot? = nil,
        hostedRing:  AtomicRingBuffer<HostedMIDIEvent>? = nil,
        frameOffset: Int = 0
    ) -> Bool {

        if state.pointee.isPlaying != 0 && currentTick == 0 {
            if res.baseTicksPerRow > 0 {
                state.pointee.ticksPerRow = res.baseTicksPerRow
                res.baseTicksPerRow = 0
            }
            // D-50: the per-row ticksPerRow base is captured ONCE here, before
            // the channel loop — the EEx (pattern delay) handler below used to
            // re-read the already-expanded `state.ticksPerRow` per channel, so
            // a second channel's EEx on the same row stacked its expansion on
            // the first channel's. Each EEx on this row now expands the same
            // captured base; when several fire, the last one wins. The base is
            // clamped so the ×16 expansion below can never overflow Int32 on
            // the audio thread.
            let rowBaseTicks = max(1, min(state.pointee.ticksPerRow, Int32(1) << 26))
            // currentOrder is transport state that jump effects write — a
            // negative value would subscript orderList out of bounds and trap
            // on the audio thread, so floor it before the lookup. The entry
            // itself is floored too: it feeds currentPattern (every UI slab
            // index) and the UInt32 algSeed row math, where a negative value
            // would trap the conversion.
            let orderIdx      = max(0, Int(state.pointee.currentOrder))
            let patternNumber = orderIdx < snap.orderList.count ? max(0, snap.orderList[orderIdx]) : 0
            let absRow        = (patternNumber * 64) + Int(state.pointee.currentEngineRow)
            res.currentRowIndex = absRow

            // Automation: evaluate every active lane against the current beat
            // and write into RT params before voices are triggered for this row.
            // Tracker convention: 4 rows = 1 beat (16th-note grid in 4/4).
            let beatHere = Double(absRow) / 4.0
            if let auto, !auto.entries.isEmpty {
                applyAutomation(auto, beat: beatHere, res: res, state: state)
            }
            // Modulation: stack on top of automation. Evaluator populates
            // mod-source slots first, then applies slot writes additively.
            if let mod, !mod.slots.isEmpty {
                evaluateModulation(mod, beat: beatHere, sampleRate: sampleRate,
                                   res: res, state: state)
            }

            // Metronome click trigger — runs once per row when the flag is set,
            // for both realtime renderBlock and offline renderOffline. The
            // per-frame summing into the master bus lives in each render path
            // because it iterates the audio buffer.
            if state.pointee.isMetronomeEnabled != 0 && currentTick == 0 {
                res.metronomeAmplitude = 0.3
                // Downbeat accent (D-51) is a real frequency change: the first
                // row of a pattern clicks one octave up (double phase
                // increment), not "the same pitch half a cycle off" the old
                // phase presets (1600 vs 800) produced. Phase restarts at 0 so
                // every click begins at the sine's zero crossing instead of
                // jumping into the stale phase mid-cycle.
                res.metronomePhase = 0.0
                res.metronomePhaseIncrement = state.pointee.currentEngineRow == 0 ? 0.02 : 0.01
            }

            var nextRow       = state.pointee.currentEngineRow + 1
            var nextOrder     = state.pointee.currentOrder
            var jumpRow: Int32? = nil
            var didJump       = false

            // L2: Update currentPattern
            state.pointee.currentPattern = Int32(patternNumber)

            // Clear per-tick effects for all channels at the start of each row
            // (ProTracker convention: effects don't persist across rows)
            for ch in 0..<kMaxChannels {
                res.voices.advanced(by: ch).pointee.currentEffect = 0
                res.voices.advanced(by: ch).pointee.currentEffectParam = 0
                res.pendingEffect[ch] = 0
                res.pendingParam[ch] = 0
            }

            // Playback priority chain:
            //   1. Session live cell (Ableton "session overrides arrangement" rule)
            //   2. Arrangement pattern clip (per-channel override)
            //   3. Order list (default tracker playback)
            // Audio/MIDI clips on the session and the arrangement run additively
            // and are dispatched in a separate per-channel pass below.
            let beatNow = Double(absRow) / 4.0
            for ch in 0..<kMaxChannels {
                var eventRow = absRow
                var sessionRowOverride: Int? = nil
                if let sl = snap.sessionLive {
                    for cell in sl.cells where cell.channel == ch && cell.kind == .pattern {
                        let loopBeats = max(0.001, cell.loopBeats)
                        let inClip = (beatNow - cell.liveSinceBeat).truncatingRemainder(dividingBy: loopBeats)
                        if inClip >= 0 {
                            let row = Int((inClip * 4.0).rounded(.down)) % 64
                            sessionRowOverride = cell.sourceIndex * 64 + row
                            break
                        }
                    }
                }
                if let r = sessionRowOverride {
                    eventRow = r
                } else if let arr = snap.arrangement {
                    if let (trackPat, rowInClip) = arr.activePatternRow(forChannel: ch, atBeat: beatNow) {
                        eventRow = trackPat * 64 + rowInClip
                    }
                }
                // V27-2 — freeze anchors punch through session/arrangement
                // overrides. Chosen freeze-time decision (of the two triage
                // offered): ANCHOR INSIDE THE CLIP rather than dropping the
                // channel from the arrangement snapshot. Freeze bakes the
                // channel's played content — arrangement clips included —
                // into one sample and re-anchors the channel on the order
                // list with a single note-on whose value1 stores the engine
                // sample rate (the documented freeze-anchor convention: its
                // A440-derived note lands outside 0...127, which is also how
                // the noteOn dispatch below skips the root-note transpose).
                // When an override is active on this channel and the
                // override's event cell is completely idle, the order-list
                // row's freeze anchor may still fire, so the baked sample
                // sounds at the song start instead of being masked into
                // silence by the very clip that was baked. Everything else
                // stands: a non-empty override cell still wins (a clip
                // silences the pattern beneath it), and only a note-on that
                // passes the shared freeze-anchor test (`isFreezeAnchor`:
                // value1 derives a note outside 0...127, or matches the
                // region's content rate — the 1× condition that keeps the
                // test true at sub-12.5 kHz engine rates) qualifies as an
                // anchor, so no ordinary musical event can punch through.
                if eventRow != absRow {
                    let ovIdx = eventRow * kMaxChannels + ch
                    if ovIdx >= 0 && ovIdx < snap.eventCapacity {
                        let ov = snap.events[ovIdx]
                        if ov.type == .empty && ov.effectCommand == 0
                            && ov.effectParam == 0 && ov.instrument == 0 {
                            let anchorIdx = absRow * kMaxChannels + ch
                            if anchorIdx >= 0 && anchorIdx < snap.eventCapacity {
                                let anchor = snap.events[anchorIdx]
                                if anchor.type == .noteOn && anchor.instrument > 0
                                    && anchor.value1.isFinite && anchor.value1 > 0 {
                                    let anchorNote = Int(round(
                                        12.0 * log2(Double(anchor.value1) / 440.0) + 69.0))
                                    if anchorNote < 0 || anchorNote > 127 {
                                        eventRow = absRow
                                    } else if Int(anchor.instrument) < 256,
                                              let region = snap.instruments[Int(anchor.instrument)].region(for: anchorNote),
                                              SongSnapshot.matchesContentRate(anchor.value1, region.naturalRateHz) {
                                        // Rate-based anchor leg: at engine rates
                                        // below ~12.5 kHz the baked rate derives
                                        // an in-range note (8000 Hz → note 119),
                                        // and the note-range test alone would
                                        // mask the frozen channel behind the
                                        // override instead of punching through.
                                        eventRow = absRow
                                    }
                                }
                            }
                        }
                    }
                }
                // V21-0: carry the override-aware row per channel — the EDx
                // note-delay retrigger later in the tick must re-read the SAME
                // event tick-0 dispatched, not the raw absolute row (a
                // session/arrangement override plays a different pattern's
                // event there).
                res.overrideRows[ch] = Int32(eventRow)
                let idx = eventRow * kMaxChannels + ch
                guard idx >= 0 && idx < snap.eventCapacity else { continue }
                let ev = snap.events[idx]
                guard ev.type != .empty || ev.effectCommand > 0 || ev.effectParam > 0 || ev.instrument > 0 else { continue }
                let voicePtr = res.voices.advanced(by: ch)
                voicePtr.pointee.currentEffect      = ev.effectCommand
                voicePtr.pointee.currentEffectParam = ev.effectParam
                res.pendingEffect[ch] = ev.effectCommand
                res.pendingParam[ch]  = ev.effectParam
                switch ev.type {
                case .noteOn:
                    var instID = Int(ev.instrument)
                    if instID == 0 { instID = res.channelMemory[ch] }
                    else           { res.channelMemory[ch] = instID }
                    let isNoteDelay = (ev.effectCommand == 0x0E && ((ev.effectParam & 0xF0) >> 4) == 0xD)
                    let delayTicks = isNoteDelay ? Int(ev.effectParam & 0x0F) : 0
                    if instID < 256 && delayTicks == 0 {
                        let inst     = snap.instruments[instID]
                        let freqVal  = Double(ev.value1)
                        guard freqVal.isFinite && freqVal > 0 else { continue }
                        let noteNum  = Int(round(12.0 * log2(freqVal / 440.0) + 69.0))
                        // D-35: a hosted instrument slot replaces the
                        // internal voice — the note goes to the host's MIDI
                        // staging ring as raw MIDI (note number from value1's
                        // A440 derivation, velocity from value2) at this
                        // tick's offset within the output block, and no
                        // internal region lookup/trigger runs.
                        if res.hostedInstrumentChannels[ch] != 0, let ring = hostedRing {
                            let velocity = ev.value2 >= 0 ? ev.value2 : inst.defaultVolume
                            let note = max(0, min(127, noteNum))
                            res.hostedNoteIds[ch] = Int32(note)
                            ring.push(HostedMIDIEvent(
                                status: UInt8(0x90 | (ch & 0x0F)),
                                d1: UInt8(note),
                                d2: UInt8(max(0, min(1, velocity)) * 127.0),
                                trackerChannel: Int32(ch),
                                sampleOffset: Int32(clamping: frameOffset)))
                        } else if let region = inst.region(for: noteNum) {
                            let isTonePorta = ev.effectCommand == 0x03 || ev.effectCommand == 0x05
                            // V4-4/D-54: a region with a content-rate field
                            // is triggered through the dedicated rateHz
                            // basis; the A440-derived `frequency` stays the
                            // legacy fallback for regions without one.
                            // note/rootNote ride ONLY with the rateHz basis —
                            // the fallback frequency already encodes the
                            // note, so the root transpose would double-apply.
                            // The channel-freeze anchor is dispatched without
                            // a transpose so the frozen render plays 1×: it
                            // stores the engine rate in value1, which derives
                            // a note outside 0...127 at rates above ~12.5 kHz,
                            // and an IN-RANGE note below that (8000 Hz → note
                            // 119) — so the gate is rate-based, not
                            // note-range-based: value1 matching the region's
                            // content rate (see `matchesContentRate`) is the
                            // 1× condition regardless of the derived note.
                            let rateHz = region.naturalRateHz
                            let contentBasis = rateHz.isFinite && rateHz > 0
                                                && noteNum >= 0 && noteNum <= 127
                                                && !SongSnapshot.matchesContentRate(ev.value1, rateHz)
                            if isTonePorta && voicePtr.pointee.active {
                                // Porta glides the live voice to the new
                                // note: with a content-rate basis the target
                                // must be composed the same way trigger
                                // composes it (content rate × root transpose
                                // × finetune) — the raw musical Hz would
                                // drag a content-rate voice far off pitch.
                                voicePtr.pointee.targetFrequency = contentBasis
                                    ? rateHz * powf(2.0, Float(max(-96, min(96, noteNum - region.rootNote))) / 12.0)
                                            * powf(2.0, Float(region.finetune) / 96.0)
                                    : Float(ev.value1)
                            } else {
                                voicePtr.pointee.trigger(frequency: Float(ev.value1), rateHz: rateHz, velocity: ev.value2 >= 0 ? ev.value2 : inst.defaultVolume, offset: region.offset, length: region.length, isStereo: region.isStereo, loopType: region.loopType, loopStart: region.loopStart, loopLength: region.loopLength, volumeEnvelope: inst.volumeEnvelope, panningEnvelope: inst.panningEnvelope, pitchEnvelope: inst.pitchEnvelope, volumeEnvOn: snap.volEnvEnabled[instID] != 0, panningEnvOn: snap.panEnvEnabled[instID] != 0, pitchEnvOn: snap.pitchEnvEnabled[instID] != 0, finetune: region.finetune, note: contentBasis ? noteNum : 60, rootNote: contentBasis ? region.rootNote : 60, defaultPan: res.channelPans[ch])
                                // With a content-rate basis the trigger
                                // already stored the tuned target; only the
                                // legacy fallback needs the raw overwrite.
                                if isTonePorta && !contentBasis { voicePtr.pointee.targetFrequency = Float(ev.value1) }
                                if ev.effectCommand == 0x09 && ev.effectParam > 0 {
                                    voicePtr.pointee.setSampleOffset(Int(ev.effectParam) * 256)
                                }
                            }
                        }
                    }
                case .noteOff:
                    // D-35: hosted channels release the HOSTED note — the
                    // tracker note-off row usually carries no note byte, so
                    // the note number pushed with the matching note-on is
                    // what the hosted AU must release. The internal-voice
                    // deactivation stays harmless for hosted channels (their
                    // internal voice never triggered).
                    if res.hostedInstrumentChannels[ch] != 0, let ring = hostedRing,
                       res.hostedNoteIds[ch] != 0 {
                        ring.push(HostedMIDIEvent(
                            status: UInt8(0x80 | (ch & 0x0F)),
                            d1: UInt8(max(0, min(127, Int(res.hostedNoteIds[ch])))),
                            d2: 0,
                            trackerChannel: Int32(ch),
                            sampleOffset: Int32(clamping: frameOffset)))
                        res.hostedNoteIds[ch] = 0
                    }
                    res.voices.advanced(by: ch).pointee.active = false
                case .setVolume: voicePtr.pointee.velocity = Float(ev.value1)
                case .patternJump:  // Jump target is user/file data in a Float slot — a
                                    // non-finite or out-of-Float32-integer-range value would
                                    // trap the Int32 conversion, so gate and clamp to the
                                    // order range the end-of-song check below understands.
                                    // Guarded like the 0x0B/0x0D paths below: the first
                                    // jump on the row wins and later ones are ignored.
                                    if !didJump {
                                        nextOrder = ev.value1.isFinite ? Int32(ev.value1.clamped(to: 0...255)) : 0
                                        jumpRow = 0; didJump = true
                                    }
                case .patternBreak:
                    // value1 is user/file data in a Float slot — gate and
                    // clamp like the sibling .patternJump case above
                    // (V16-2/V17-2/V21-1): a non-finite or huge break param
                    // would trap the Int32 conversion on the audio thread.
                    // The break row is a row index in the next pattern, so it
                    // clamps to 0...63.
                    if !didJump {
                        nextOrder += 1
                        jumpRow = ev.value1.isFinite ? Int32(ev.value1.clamped(to: 0...63)) : 0
                        didJump = true
                    }
                default: break
                }
                // Instrument-only (no note): reset volume to instrument default
                if ev.type == .empty && ev.instrument > 0 {
                    let instID = Int(ev.instrument)
                    res.channelMemory[ch] = instID
                    if instID < 256 { voicePtr.pointee.velocity = snap.instruments[instID].defaultVolume }
                }
                if ev.effectCommand == 0x0F && ev.effectParam > 0 {
                    if ev.effectParam < 32 { state.pointee.ticksPerRow = Int32(ev.effectParam) }
                    else                   { state.pointee.bpm         = Int32(ev.effectParam) }
                }
                // Extended Effects (0x0E) - Immediate ones (E1x, E2x, EAx, EBx, EEx)
                if ev.effectCommand == 0x0E {
                    let subCmd = (ev.effectParam & 0xF0) >> 4
                    let subVal = ev.effectParam & 0x0F
                    switch subCmd {
                    case 0x1: // Fine Portamento Up
                        let clock: Float = 3546895.0
                        var period = clock / max(1.0, voicePtr.pointee.frequency)
                        period -= Float(subVal); period = max(1.0, period)
                        voicePtr.pointee.frequency = clock / period
                        voicePtr.pointee.originalFrequency = voicePtr.pointee.frequency
                    case 0x2: // Fine Portamento Down
                        let clock: Float = 3546895.0
                        var period = clock / max(1.0, voicePtr.pointee.frequency)
                        period += Float(subVal)
                        voicePtr.pointee.frequency = clock / period
                        voicePtr.pointee.originalFrequency = voicePtr.pointee.frequency
                    case 0xA: // Fine Volume Slide Up
                        voicePtr.pointee.velocity = min(1.0, voicePtr.pointee.velocity + Float(subVal)/64.0)
                    case 0xB: // Fine Volume Slide Down
                        voicePtr.pointee.velocity = max(0.0, voicePtr.pointee.velocity - Float(subVal)/64.0)
                    case 0xD: // Note Delay — instrument cache
                        var instID = Int(ev.instrument)
                        if instID == 0 { instID = res.channelMemory[ch] }
                        else           { res.channelMemory[ch] = instID }
                    case 0xE: // Pattern Delay
                        // D-50: expand the per-row base captured before the
                        // channel loop, not the (possibly already-expanded)
                        // live ticksPerRow — a second channel's EEx on the
                        // same row must not stack onto the first one's.
                        res.baseTicksPerRow = rowBaseTicks
                        state.pointee.ticksPerRow = rowBaseTicks * Int32(subVal + 1)
                    default: break
                    }
                }
                // Pattern Jump/Break: also check effectCommand (noteOn+jump combos)
                if ev.effectCommand == 0x0B && !didJump {
                    nextOrder = Int32(ev.effectParam); jumpRow = 0; didJump = true
                } else if ev.effectCommand == 0x0D && !didJump {
                    nextOrder += 1; didJump = true
                    jumpRow = Int32((ev.effectParam >> 4) * 10 + (ev.effectParam & 0x0F))
                }
            }

            // Audio + MIDI clip dispatch: runs once per row, same boundary as
            // pattern events. Pattern clips (handled above by activePatternRow)
            // override the order list; .audio and .midi clips run additively
            // and won't conflict because they trigger per-channel by clip onset
            // / explicit MIDI events rather than rewriting the row. D-57: the
            // queries return index ranges into the snapshot's pre-sorted
            // per-channel tables — no [Clip]/[ClipMIDIEvent] gather per row.
            if let arr = snap.arrangement {
                for ch in 0..<kMaxChannels {
                    // A frozen channel's arrangement audio/MIDI clips were
                    // baked into its frozen sample (see
                    // `SongSnapshot.frozenChannels`); re-triggering them
                    // would double the content on top of the baked PCM. The
                    // clip-end silencing is gated too — a baked clip's end
                    // must not kill the voice playing that sample.
                    guard !snap.frozenChannels.isSet(ch) else { continue }
                    let voicePtr = res.voices.advanced(by: ch)

                    // Audio clip end first — silence the channel at clip end so
                    // a subsequent on-row trigger lands on a quiet voice.
                    if arr.hasAudioClipEnding(forChannel: ch, atBeat: beatNow) {
                        voicePtr.pointee.active = false
                    }

                    // Audio clip start: trigger a one-shot voice into the
                    // unified bank region. Bank PCM is stored at the engine
                    // sample rate and the voice consumes step =
                    // frequency/sampleRate, so frequency == sampleRate is the
                    // 1× (natural-speed) trigger — the 440 this used to pass
                    // played every clip ~100× slow. Velocity is scaled by
                    // gainLinear so per-clip gain is honored.
                    for clipIdx in arr.audioClipStartRange(forChannel: ch, atBeat: beatNow) {
                        let clip = arr.audioClip(channel: ch, at: clipIdx)
                        guard clip.sourceLength > 0 else { continue }
                        let vel = max(0.0, min(1.0, clip.gainLinear))
                        voicePtr.pointee.trigger(
                            frequency: Float(sampleRate),
                            velocity: vel,
                            offset: clip.sourceIndex,
                            length: clip.sourceLength,
                            isStereo: false,
                            loopType: .none,
                            loopStart: 0, loopLength: 0,
                            volumeEnvelope: .empty,
                            panningEnvelope: .empty,
                            pitchEnvelope: .empty,
                            volumeEnvOn: false, panningEnvOn: false, pitchEnvOn: false,
                            finetune: 0,
                            defaultPan: res.channelPans[ch]
                        )
                    }

                    // MIDI events on this row — translate noteOn/noteOff into
                    // the same voice trigger machinery pattern noteOn uses.
                    for evIdx in arr.midiEventRange(forChannel: ch, atBeat: beatNow) {
                        AudioRenderNode.dispatchMIDI(ev: arr.midiEvent(channel: ch, at: evIdx),
                                                     ch: ch, snap: snap, res: res, voicePtr: voicePtr,
                                                     hostedRing: hostedRing, frameOffset: frameOffset)
                    }
                }
            }

            // Take lane comp regions: trigger the referenced take's PCM
            // (already copied into the unified bank by `TakeLane.cacheInBank`)
            // when the playhead first crosses each region's startBeat.
            if let lanes = snap.takeLanes {
                let rowSpan = 1.0 / 4.0
                for lane in lanes {
                    let ch = lane.channel
                    guard ch >= 0 && ch < kMaxChannels else { continue }
                    // A frozen channel's comp regions were baked into its
                    // frozen sample; re-triggering them would double the
                    // content on top of the baked PCM.
                    guard !snap.frozenChannels.isSet(ch) else { continue }
                    let voicePtr = res.voices.advanced(by: ch)
                    for r in lane.regions {
                        if r.startBeat >= beatNow && r.startBeat < beatNow + rowSpan && r.bankLength > 0 {
                            // frequency == sampleRate ⇒ step 1: bank PCM is
                            // engine-rate, so this is the 1× trigger.
                            voicePtr.pointee.trigger(
                                frequency: Float(sampleRate),
                                velocity: 1.0,
                                offset: r.bankOffset,
                                length: r.bankLength,
                                isStereo: true,
                                loopType: .none,
                                loopStart: 0, loopLength: 0,
                                volumeEnvelope: .empty,
                                panningEnvelope: .empty,
                                pitchEnvelope: .empty,
                                volumeEnvOn: false, panningEnvOn: false, pitchEnvOn: false,
                                finetune: 0,
                                defaultPan: res.channelPans[ch]
                            )
                        }
                    }
                }
            }

            // Session-live cells: audio cells trigger on each loop boundary,
            // MIDI cells dispatch their events on each loop pass. Pattern
            // cells already fed the row override above so are skipped here.
            if let sl = snap.sessionLive {
                for cell in sl.cells where cell.kind != .pattern {
                    let ch = cell.channel
                    guard ch >= 0 && ch < kMaxChannels else { continue }
                    // A frozen channel's audio/MIDI cells were baked into
                    // its frozen sample; re-triggering them would double the
                    // content on top of the baked PCM. Pattern cells are not
                    // gated here — they only feed the row override above,
                    // which the V27-2 punch-through already anchors.
                    guard !snap.frozenChannels.isSet(ch) else { continue }
                    let voicePtr = res.voices.advanced(by: ch)
                    let loopBeats = max(0.001, cell.loopBeats)
                    let inLoop = (beatNow - cell.liveSinceBeat).truncatingRemainder(dividingBy: loopBeats)
                    let rowSpan = 1.0 / 4.0
                    if cell.kind == .audio {
                        // Trigger at the start of every loop pass.
                        if inLoop >= 0 && inLoop < rowSpan && cell.sourceLength > 0 {
                            // frequency == sampleRate ⇒ step 1: bank PCM is
                            // engine-rate, so this is the 1× trigger.
                            voicePtr.pointee.trigger(
                                frequency: Float(sampleRate),
                                velocity: max(0, min(1, cell.gainLinear)),
                                offset: cell.sourceIndex,
                                length: cell.sourceLength,
                                isStereo: false,
                                loopType: .none,
                                loopStart: 0, loopLength: 0,
                                volumeEnvelope: .empty,
                                panningEnvelope: .empty,
                                pitchEnvelope: .empty,
                                volumeEnvOn: false, panningEnvOn: false, pitchEnvOn: false,
                                finetune: 0,
                                defaultPan: res.channelPans[ch]
                            )
                        }
                    } else if cell.kind == .midi {
                        for ev in cell.midiEvents {
                            // Place event at its beatOffset within the loop;
                            // dispatch when the playhead is in the corresponding row window.
                            if ev.beatOffset >= inLoop && ev.beatOffset < inLoop + rowSpan {
                                AudioRenderNode.dispatchMIDI(ev: ev, ch: ch, snap: snap, res: res, voicePtr: voicePtr,
                                                             hostedRing: hostedRing, frameOffset: frameOffset)
                            }
                        }
                    }
                }
            }

            if !didJump { if nextRow >= 64 { nextRow = 0; nextOrder += 1 } }
            else if let r = jumpRow { nextRow = r }

            if nextOrder >= Int32(snap.songLength) {
                if wrapOnEnd {
                    nextOrder = 0
                } else {
                    state.pointee.isPlaying = 0
                    return true
                }
            }
            state.pointee.currentEngineRow = nextRow
            // nextOrder comes from jump effects, so floor it — a negative
            // order would subscript orderList out of bounds on the next row.
            state.pointee.currentOrder     = max(0, nextOrder)
            // Update algSeed: upper 16 bits = absolute row (pattern*64+row), lower 16 = tempo context.
            // Written once per row — Timeline.syncEngineToUI() reads it at ~30 Hz.
            let absRowForSeed = UInt32(patternNumber * 64 + Int(nextRow))
            let tempoCtx = UInt32(state.pointee.bpm) &* UInt32(max(1, state.pointee.ticksPerRow))
            state.pointee.algSeed = (absRowForSeed << 16) | (tempoCtx & 0xFFFF)
        }

        // Per-tick effects: ECx = Note Cut, EDx = Note Delay
        if state.pointee.isPlaying != 0 {
            for ch in 0..<kMaxChannels {
                if res.pendingEffect[ch] == 0x0E {
                    let param   = res.pendingParam[ch]
                    let subCmd  = (param & 0xF0) >> 4
                    let subVal  = Int(param & 0x0F)
                    if subCmd == 0xC && currentTick == subVal { // Note Cut
                        res.voices.advanced(by: ch).pointee.active = false
                    } else if subCmd == 0xD && currentTick == subVal && currentTick > 0 { // Note Delay
                        // V21-0: re-read the override-aware row tick-0 stored
                        // for this channel — with a session/arrangement
                        // override active the raw currentRowIndex points at a
                        // different pattern's event than the one the delay is
                        // holding.
                        let idx = Int(res.overrideRows[ch]) * kMaxChannels + ch
                        if idx >= 0 && idx < snap.eventCapacity {
                            let ev = snap.events[idx]
                            if ev.type == .noteOn {
                                let voicePtr = res.voices.advanced(by: ch)
                                var instID = Int(ev.instrument)
                                if instID == 0 { instID = res.channelMemory[ch] }
                                if instID < 256 {
                                    let inst = snap.instruments[instID]
                                    let freqVal = Double(ev.value1)
                                    if freqVal.isFinite && freqVal > 0 {
                                        let noteNum = Int(round(12.0 * log2(freqVal / 440.0) + 69.0))
                                        // D-35: the delayed retrigger on a
                                        // hosted channel routes to the
                                        // staging ring too — the same
                                        // "hosted slot replaces the internal
                                        // voice" rule as the tick-0 dispatch.
                                        if res.hostedInstrumentChannels[ch] != 0, let ring = hostedRing {
                                            let velocity = ev.value2 >= 0 ? ev.value2 : inst.defaultVolume
                                            let note = max(0, min(127, noteNum))
                                            res.hostedNoteIds[ch] = Int32(note)
                                            ring.push(HostedMIDIEvent(
                                                status: UInt8(0x90 | (ch & 0x0F)),
                                                d1: UInt8(note),
                                                d2: UInt8(max(0, min(1, velocity)) * 127.0),
                                                trackerChannel: Int32(ch),
                                                sampleOffset: Int32(clamping: frameOffset)))
                                        } else if let region = inst.region(for: noteNum) {
                                            // V4-4/D-54: content-rate basis with
                                            // note/rootNote only when the rate
                                            // field is present AND value1
                                            // derives a musical note (see the
                                            // noteOn dispatch above) — the
                                            // legacy fallback frequency already
                                            // encodes the note. Same rate-based
                                            // anchor gate as the tick-0 path: a
                                            // delayed retrigger of the freeze
                                            // anchor must also play 1× when the
                                            // baked rate derives an in-range
                                            // note.
                                            let rateHz = region.naturalRateHz
                                            let contentBasis = rateHz.isFinite && rateHz > 0
                                                                && noteNum >= 0 && noteNum <= 127
                                                                && !SongSnapshot.matchesContentRate(ev.value1, rateHz)
                                            voicePtr.pointee.trigger(frequency: Float(ev.value1), rateHz: rateHz, velocity: ev.value2 >= 0 ? ev.value2 : inst.defaultVolume, offset: region.offset, length: region.length, isStereo: region.isStereo, loopType: region.loopType, loopStart: region.loopStart, loopLength: region.loopLength, volumeEnvelope: inst.volumeEnvelope, panningEnvelope: inst.panningEnvelope, pitchEnvelope: inst.pitchEnvelope, volumeEnvOn: snap.volEnvEnabled[instID] != 0, panningEnvOn: snap.panEnvEnabled[instID] != 0, pitchEnvOn: snap.pitchEnvEnabled[instID] != 0, finetune: region.finetune, note: contentBasis ? noteNum : 60, rootNote: contentBasis ? region.rootNote : 60, defaultPan: res.channelPans[ch])
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // Build active-channel index list for voice processing
        var aCount = 0
        for i in 0..<kMaxChannels {
            let vp = res.voices.advanced(by: i)
            if vp.pointee.active {
                vp.pointee.processTickEffects(tick: currentTick)
                if vp.pointee.active {
                    res.activeChannelIndices[aCount] = i
                    aCount += 1
                }
            }
        }
        res.activeChannelCount = aCount
        return false
    }

    // MARK: - Real-time Render Block

    public var renderBlock: AUInternalRenderBlock {
        let res = resources; let state = statePtr; let bank = sampleBank; let evtBuf = eventBuffer; let node = self
        return { [node] (actionFlags, timeStamp, frames, busNumber, outputData, realtimeBufferList, pullInputBlock) -> OSStatus in
            // ── Grace epoch: enter the block. This increment MUST precede the
            // snapshot load below, and the acquire ordering is what enforces
            // that in the compiler and on the hardware (see the `_audioEpoch`
            // protocol comment: retirement waits for a LATER block's exit —
            // never this block's own enter).
            _ = node._audioEpoch.add(1, ordering: .acquiring)
            defer { _ = node._audioEpoch.add(1, ordering: .releasing) }

            // D-55: consume a flag-deferred meter reset requested by
            // resetForPlayback on the main thread. The render thread owns
            // masterMeter, so the reset happens HERE, between blocks — the
            // old direct call from Timeline.play cleared the meter arrays
            // while this block could be writing them.
            if node.meterResetPending.exchange(false, ordering: .acquiring) {
                node.masterMeter.reset()
            }

            // Snapshot lifetime is grace-protected now, not retain-counted:
            // the publisher stamps the epoch at swap time and the MainActor
            // drain frees only after a later render block's closing epoch
            // store (see the `_audioEpoch` protocol comment). That closes the
            // old load→retain race window with zero ARC traffic on the audio
            // thread.
            let raw = node._snapshotPtr.load(ordering: .acquiring)
            guard raw != 0 else { return noErr }
            let snap = Unmanaged<SnapshotBox>.fromOpaque(UnsafeRawPointer(bitPattern: raw)!).takeUnretainedValue().snapshot

            let totalFrames = Int(frames)

            while let ev = evtBuf.pop() {
                let ch = min(Int(ev.channel), kMaxChannels - 1)
                let voicePtr = res.voices.advanced(by: ch)
                switch ev.type {
                case .noteOn where ev.value1 > 0:
                    let instID = ev.instrument > 0 ? Int(ev.instrument) : res.channelMemory[ch]
                    if ev.instrument > 0 { res.channelMemory[ch] = instID }
                    if instID < 256 {
                        let inst = snap.instruments[instID]
                        let freqVal = Double(ev.value1)
                        guard freqVal.isFinite && freqVal > 0 else { continue }
                        let noteNum = Int(round(12.0 * log2(freqVal / 440.0) + 69.0))
                        // D-35: on a hosted channel the live ring's note goes
                        // to the staging ring instead of the internal voice
                        // (physical-MIDI input reaches the hosted instrument
                        // through AudioHost's CoreMIDI mirror — a separate
                        // source — so the ring pushes must not double it).
                        if res.hostedInstrumentChannels[ch] != 0 {
                            let velocity = ev.value2 >= 0 ? ev.value2 : inst.defaultVolume
                            let note = max(0, min(127, noteNum))
                            res.hostedNoteIds[ch] = Int32(note)
                            node.hostedMIDI.push(HostedMIDIEvent(
                                status: UInt8(0x90 | (ch & 0x0F)),
                                d1: UInt8(note),
                                d2: UInt8(max(0, min(1, velocity)) * 127.0),
                                trackerChannel: Int32(ch),
                                sampleOffset: 0))
                            continue
                        }
                        if let region = inst.region(for: noteNum) {
                            // V4-4/D-54: content-rate basis with note/rootNote
                            // only when the rate field is present AND value1
                            // derives a musical note (see the noteOn dispatch
                            // in processTickSequencer) — the legacy fallback
                            // frequency already encodes the note. The same
                            // rate-based anchor gate rides along so all three
                            // trigger sites share one 1× convention.
                            let rateHz = region.naturalRateHz
                            let contentBasis = rateHz.isFinite && rateHz > 0
                                                && noteNum >= 0 && noteNum <= 127
                                                && !SongSnapshot.matchesContentRate(ev.value1, rateHz)
                            voicePtr.pointee.trigger(frequency: Float(ev.value1), rateHz: rateHz, velocity: ev.value2 >= 0 ? ev.value2 : inst.defaultVolume, offset: region.offset, length: region.length, isStereo: region.isStereo, loopType: region.loopType, loopStart: region.loopStart, loopLength: region.loopLength, volumeEnvelope: inst.volumeEnvelope, panningEnvelope: inst.panningEnvelope, pitchEnvelope: inst.pitchEnvelope, volumeEnvOn: snap.volEnvEnabled[instID] != 0, panningEnvOn: snap.panEnvEnabled[instID] != 0, pitchEnvOn: snap.pitchEnvEnabled[instID] != 0, finetune: region.finetune, note: contentBasis ? noteNum : 60, rootNote: contentBasis ? region.rootNote : 60, defaultPan: res.channelPans[ch])
                            // D-53: record the MPE note id this live note-on
                            // was assigned so per-note controllers route back
                            // to this voice.
                            if ev.noteId != 0 { res.voiceNoteIds[ch] = ev.noteId }
                        }
                    }
                case .noteOff:
                    // D-35: release the hosted note pushed by the matching
                    // live note-on (tracker-style note-off rows carry no note
                    // byte, so the channel's last hosted note is the one the
                    // hosted AU must release).
                    if res.hostedInstrumentChannels[ch] != 0,
                       res.hostedNoteIds[ch] != 0 {
                        node.hostedMIDI.push(HostedMIDIEvent(
                            status: UInt8(0x80 | (ch & 0x0F)),
                            d1: UInt8(max(0, min(127, Int(res.hostedNoteIds[ch])))),
                            d2: 0,
                            trackerChannel: Int32(ch),
                            sampleOffset: 0))
                        res.hostedNoteIds[ch] = 0
                    }
                    voicePtr.pointee.active = false
                    // Retire the MPE note id so late pressure/bend for the
                    // ended note cannot retune a new note on the channel.
                    if ev.noteId == 0 || res.voiceNoteIds[ch] == ev.noteId {
                        res.voiceNoteIds[ch] = 0
                    }
                case .pitchBend where ev.perNotePitchBend != 0:
                    // D-53: MPE per-note pitch bend — retune the live voice.
                    // bend is signed 14-bit, semitone-scaled (±8192 = ±1
                    // semitone); the bend base is the voice's original
                    // trigger frequency.
                    guard voicePtr.pointee.active else { continue }
                    if ev.noteId != 0 && res.voiceNoteIds[ch] != ev.noteId { continue }
                    let semitones = Float(ev.perNotePitchBend) / 8192.0
                    let bent = voicePtr.pointee.originalFrequency * powf(2.0, semitones / 12.0)
                    voicePtr.pointee.frequency = bent
                    voicePtr.pointee.targetFrequency = bent
                case .setVolume where ev.noteId != 0 || ev.perNotePressure != 0:
                    // D-53: MPE per-note pressure arrives as .setVolume (see
                    // MIDI2Manager.dispatchUMP) — applied to the matching
                    // live voice as a dedicated pressure GAIN multiplying the
                    // voice's strike velocity, never replacing it. The 7-bit
                    // pressure maps to [1.0, 2.0]: the MPE resting value (0)
                    // keeps the held note at its strike level — writing raw
                    // pressure into `velocity` muted it outright and destroyed
                    // the strike velocity until new pressure arrived — and
                    // full pressure swells it +6 dB. noteId 0 pressure
                    // degrades to channel-wide on the single channel voice.
                    guard voicePtr.pointee.active else { continue }
                    if ev.noteId != 0 && res.voiceNoteIds[ch] != ev.noteId { continue }
                    let pressure = max(0, min(127, Int(ev.perNotePressure)))
                    voicePtr.pointee.pressureGain = 1.0 + Float(pressure) / 127.0
                case .setVolume:
                    // Plain realtime volume controller (UI push).
                    voicePtr.pointee.velocity = max(0, min(1, ev.value1))
                default:
                    break
                }
            }

            let bufList = UnsafeMutableAudioBufferListPointer(outputData)
            // The wrapper (RenderBlockWrapper) guarantees a stereo buffer
            // list, but this engine block must not index bufList[1] if a host
            // ever hands it anything narrower — bail out instead of faulting
            // the audio thread.
            guard bufList.count >= 2 else { return noErr }
            let dstL = bufList[0].mData?.assumingMemoryBound(to: Float.self)
            let dstR = bufList[1].mData?.assumingMemoryBound(to: Float.self)

            // ── maxFrames contract — ENGINE side (see RenderBlockWrapper in
            // AudioHost.swift for the WRAPPER side) ──
            // Hosts may deliver more frames per block than RenderResources
            // maxFrames (e.g. 8192-frame slices). Clamping would drop audio
            // on THIS block's master path, so the block is processed in
            // maxFrames sub-chunks instead: every vDSP/memcpy call stays
            // inside the pre-allocated slabs, the tick accumulator keeps row
            // boundaries continuous across chunk seams, and limiter gain +
            // metering state carry over — the output is identical to a host
            // that happened to call us in maxFrames slices. RT-safe: no
            // allocation, no locks, strictly bounded work.
            //
            // Division of responsibility:
            //   • THIS file (engine): guarantees the master path
            //     (sumL/sumR → limiter → metering → memcpy into ioData at
            //     chunkStart) is correct for ANY `frames` value, and that no
            //     engine buffer is ever touched outside [0, maxFrames). Every
            //     engine-side consumer (voice scratch, threadScratch*, bus
            //     accumulators, interp/positions scratch, PDC rings, master
            //     meter) is sized maxFrames and only ever sees chunkFrames ≤
            //     maxFrames.
            //   • RenderBlockWrapper (AudioHost.swift, owned by the audiohost
            //     agent): CLAMPS the host frame count once —
            //     `min(inNumberFrames, res.maxFrames)` in
            //     `coreAudioRenderCallback` — and uses the clamped count for
            //     every AU stage it drives. instrumentScratchL/R and the bus
            //     AudioBufferLists point AT these same maxFrames-sized slabs
            //     (res.busL[b]/res.busR[b]), and AUv3 plugins render
            //     `inNumberFrames` samples into whatever they are handed, so
            //     the clamp is what keeps those buffers in bounds. It does
            //     NOT split/drain per sub-chunk: for a host slice >maxFrames
            //     the engine still renders and memcpy's every frame into
            //     ioData (see above), but the wrapper's instrument/bus/
            //     master-chain stages process only the leading maxFrames
            //     frames — the tail gets no AU processing, and since busL/
            //     busR hold the engine's LAST sub-chunk while the wrapper
            //     sums into the FIRST clamped frames, bus audio is also
            //     misaligned on such slices. That is a fidelity limitation,
            //     not a memory-safety hole. All mainstream hosts use ≤4096 —
            //     unchanged there.
            let packed0    = node.tickAccumulator.load(ordering: .relaxed)
            var tickRemain = Int(packed0)
            var tickFrac   = packed0 - Double(tickRemain)
            var hostPeak: Float = 0

            var chunkStart = 0
            while chunkStart < totalFrames {
                let chunkFrames = min(totalFrames - chunkStart, res.maxFrames)

                vDSP_vclr(res.sumL, 1, vDSP_Length(chunkFrames))
                vDSP_vclr(res.sumR, 1, vDSP_Length(chunkFrames))
                // Clear aux-bus accumulators for this chunk.
                for b in 0..<kAuxBusCount {
                    vDSP_vclr(res.busL[b], 1, vDSP_Length(chunkFrames))
                    vDSP_vclr(res.busR[b], 1, vDSP_Length(chunkFrames))
                }

                var samplesProcessedInBlock = 0
                while samplesProcessedInBlock < chunkFrames {
                    if tickRemain == 0 {
                        // D-52: the tick phase is owned by RenderResources —
                        // it advances once per tick and wraps against the
                        // LIVE ticksPerRow, with no wrapped counter behind it
                        // (the old `samplesProcessed % ticksPerRow` jumped
                        // mid-row when samplesProcessed wrapped at 1e6, and a
                        // live ticksPerRow change relocates the wrap point
                        // forward instead of recomputing a modulo jump).
                        let currentTick = Int(res.tickPhase)
                        // Legacy mirror: samplesProcessed stays a plain tick
                        // counter for UI/tests — nothing derives timing from
                        // it anymore. `&+` cannot trap on the audio thread.
                        state.pointee.samplesProcessed &+= 1
                        let tpr = Int32(max(1, state.pointee.ticksPerRow))
                        res.tickPhase &+= 1
                        if res.tickPhase >= tpr || res.tickPhase < 0 { res.tickPhase = 0 }

                        let autoSnap = node.currentAutomationSnapshot()
                        let modSnap  = node.currentModSnapshot()
                        AudioRenderNode.processTickSequencer(snap: snap, state: state, res: res, currentTick: currentTick, wrapOnEnd: true, sampleRate: node.sampleRate, auto: autoSnap, mod: modSnap, hostedRing: node.hostedMIDI, frameOffset: chunkStart + samplesProcessedInBlock)

                        let spt = (node.sampleRate * 2.5) / Double(max(32, state.pointee.bpm))
                        let tprTick = max(1, Int(state.pointee.ticksPerRow)); let withinRowTick = Float(currentTick) / Float(tprTick)
                        // The row the audio is sounding is the one dispatched at the
                        // last tick-0 boundary: processTickSequencer dispatches
                        // res.currentRowIndex's row and then advances currentEngineRow
                        // PAST it, so currentEngineRow reads one row ahead for that
                        // row's whole duration. currentRowIndex is rewritten only at
                        // the next dispatch, so it still holds the sounding row at
                        // every tick boundary (% 64 strips the pattern number the
                        // dispatch path folds into it). While stopped the transport's
                        // own reset value in currentEngineRow (stop() writes 0) stays
                        // the source, so stop/pause display keeps its reset position.
                        let soundingRow = state.pointee.isPlaying != 0
                            ? res.currentRowIndex % 64
                            : Int(state.pointee.currentEngineRow)
                        state.pointee.playheadPosition = Float(soundingRow) + withinRowTick
                        // Stamp host time so Metal can extrapolate at 120Hz between audio callbacks
                        state.pointee.fractionalRowHostTime = mach_absolute_time()
                        state.pointee.rowDurationSeconds = Float(spt * Double(tprTick) / node.sampleRate)
                        let ideal = spt + tickFrac
                        tickRemain = Int(ideal)
                        tickFrac   = ideal - Double(tickRemain)
                    }

                    let samplesLeft = chunkFrames - samplesProcessedInBlock
                    let toProcess   = min(samplesLeft, tickRemain)
                    if toProcess > 0 {
                        let scSource = state.pointee.sidechainChannel
                        let scAmount = state.pointee.sidechainAmount
                        let multicore = state.pointee.realtimeMulticoreEnabled != 0

                        if multicore {
                            // Pre-armed pool (D-56): carry this tick segment's
                            // parameters into plain fields and dispatch — the
                            // workers run the fixed voice-pass body stored at
                            // node init, so the audio thread never creates a
                            // closure and never heap-allocates. The go
                            // semaphores order the parameter writes before the
                            // workers' reads.
                            let activeCount = res.activeChannelCount
                            node.voicePassFrameCount = toProcess
                            node.voicePassSidechainSource = scSource
                            node.voicePassSampleRate = Float(node.sampleRate)
                            node.voiceScheduler.run(total: activeCount)

                            // Pass 2 (serial reduce, on the audio thread):
                            // accumulate each voice's PDC-applied scratch into the
                            // shared mix + bus buffers. Spatial push runs here too
                            // so the spatial sink stays single-threaded.
                            for idx in 0..<activeCount {
                                let i = res.activeChannelIndices[idx]
                                let vp = res.voices.advanced(by: i)
                                guard vp.pointee.active else { continue }
                                let sL = res.threadScratchL[idx]
                                let sR = res.threadScratchR[idx]
                                let sM = res.threadScratchMono[idx]

                                if i < 32 { node.spatialPush?(i, sM, toProcess) }
                                var vol = res.channelVolumes[i]
                                // V27-0: engine-side mute/solo mask — gates the
                                // mix stage downstream of every volume write,
                                // so automation cannot resurrect a muted
                                // channel. The voice keeps processing so
                                // un-muting resumes it mid-note.
                                if !state.pointee.isChannelAudible(i) { vol = 0 }
                                if scSource >= 0 && Int32(i) != scSource && scAmount > 0 {
                                    let duck = 1.0 - (res.sidechainPeak * scAmount)
                                    vol *= max(0.05, duck)
                                }

                                vDSP_vsma(sL, 1, &vol, res.sumL.advanced(by: samplesProcessedInBlock), 1, res.sumL.advanced(by: samplesProcessedInBlock), 1, vDSP_Length(toProcess))
                                vDSP_vsma(sR, 1, &vol, res.sumR.advanced(by: samplesProcessedInBlock), 1, res.sumR.advanced(by: samplesProcessedInBlock), 1, vDSP_Length(toProcess))

                                for b in 0..<kAuxBusCount {
                                    let sendAmt = res.sendAmounts[i * kAuxBusCount + b]
                                    if sendAmt > 0 {
                                        var sendGain = vol * sendAmt
                                        vDSP_vsma(sL, 1, &sendGain,
                                                  res.busL[b].advanced(by: samplesProcessedInBlock), 1,
                                                  res.busL[b].advanced(by: samplesProcessedInBlock), 1,
                                                  vDSP_Length(toProcess))
                                        vDSP_vsma(sR, 1, &sendGain,
                                                  res.busR[b].advanced(by: samplesProcessedInBlock), 1,
                                                  res.busR[b].advanced(by: samplesProcessedInBlock), 1,
                                                  vDSP_Length(toProcess))
                                    }
                                }
                            }
                        } else {
                        for idx in 0..<res.activeChannelCount {
                            let i = res.activeChannelIndices[idx]
                            let vp = res.voices.advanced(by: i)
                            guard vp.pointee.active else { continue }
                            vDSP_vclr(res.scratchL, 1, vDSP_Length(toProcess))
                            vDSP_vclr(res.scratchR, 1, vDSP_Length(toProcess))
                            vDSP_vclr(res.scratchMono, 1, vDSP_Length(toProcess))
                            vp.pointee.process(bufferL: res.scratchL, bufferR: res.scratchR, scratchBuffer: res.interpScratch, monoBuffer: res.scratchMono, positionsScratch: res.positionsScratch, sampleBank: bank, count: toProcess, sampleRate: Float(node.sampleRate))

                            // Track sidechain source peak
                            if Int32(i) == scSource {
                                var p: Float = 0
                                vDSP_maxmgv(res.scratchL, 1, &p, vDSP_Length(toProcess))
                                res.sidechainPeak = max(res.sidechainPeak, p)
                            }

                            // PDC: Apply per-channel delay
                            let lat = res.channelLatencies[i]
                            if lat > 0 {
                                let dBufL = res.delayBuffersL[i]
                                let dBufR = res.delayBuffersR[i]
                                let dMax = res.maxDelayFrames
                                var dIdx = res.delayIndices[i]

                                for j in 0..<toProcess {
                                    let inL = res.scratchL[j]; let inR = res.scratchR[j]
                                    dBufL[dIdx] = inL; dBufR[dIdx] = inR
                                    let rIdx = (dIdx - lat + dMax) % dMax
                                    res.scratchL[j] = dBufL[rIdx]; res.scratchR[j] = dBufR[rIdx]
                                    dIdx = (dIdx + 1) % dMax
                                }
                                res.delayIndices[i] = dIdx
                            }

                            if i < 32 { node.spatialPush?(i, res.scratchMono, toProcess) }
                            var vol = res.channelVolumes[i]
                            // V27-0: engine-side mute/solo mask — see the
                            // parallel path above for the contract.
                            if !state.pointee.isChannelAudible(i) { vol = 0 }

                            // If this is NOT the source, apply ducking
                            if scSource >= 0 && Int32(i) != scSource && scAmount > 0 {
                                let duck = 1.0 - (res.sidechainPeak * scAmount)
                                vol *= max(0.05, duck) // Clamp to -26dB floor
                            }

                            vDSP_vsma(res.scratchL, 1, &vol, res.sumL.advanced(by: samplesProcessedInBlock), 1, res.sumL.advanced(by: samplesProcessedInBlock), 1, vDSP_Length(toProcess))
                            vDSP_vsma(res.scratchR, 1, &vol, res.sumR.advanced(by: samplesProcessedInBlock), 1, res.sumR.advanced(by: samplesProcessedInBlock), 1, vDSP_Length(toProcess))

                            // Aux sends: contribute this channel's (unmastered) signal to each bus
                            // scaled by the per-(channel,bus) send amount × channel volume (post-fader).
                            for b in 0..<kAuxBusCount {
                                let sendAmt = res.sendAmounts[i * kAuxBusCount + b]
                                if sendAmt > 0 {
                                    var sendGain = vol * sendAmt
                                    vDSP_vsma(res.scratchL, 1, &sendGain,
                                              res.busL[b].advanced(by: samplesProcessedInBlock), 1,
                                              res.busL[b].advanced(by: samplesProcessedInBlock), 1,
                                              vDSP_Length(toProcess))
                                    vDSP_vsma(res.scratchR, 1, &sendGain,
                                              res.busR[b].advanced(by: samplesProcessedInBlock), 1,
                                              res.busR[b].advanced(by: samplesProcessedInBlock), 1,
                                              vDSP_Length(toProcess))
                                }
                            }
                        }
                        }

                        // Release sidechain peak slowly
                        res.sidechainPeak *= 0.999

                        // Sum Metronome
                        if res.metronomeAmplitude > 0.001 {
                            // D-51: the click pitch is the live phase increment
                            // (downbeat accent = one octave up), not a fixed rate.
                            for j in 0..<toProcess {
                                let val = sinf(res.metronomePhase * res.metronomePhaseIncrement) * res.metronomeAmplitude
                                res.sumL[samplesProcessedInBlock + j] += val
                                res.sumR[samplesProcessedInBlock + j] += val
                                res.metronomePhase += 1.0
                                res.metronomeAmplitude *= 0.9992 // Decay
                            }
                        }

                        samplesProcessedInBlock += toProcess
                        tickRemain              -= toProcess
                    }
                }

                // Bus → master summing happens in `RenderBlockWrapper.coreAudioRenderCallback`
                // AFTER per-bus AUv3 insert chains run. Leaving busL/busR populated here so the
                // wrapper can wrap them in AudioBufferLists and hand them to bus plugins.
                // Offline render (`renderOffline`, below) still sums buses inline since export
                // has no wrapper layer — bus inserts are a real-time-only feature for now.

                // activeChannelCount is already maintained by processTickSequencer — no need
                // to iterate all kMaxChannels here.
                state.pointee.activeVoices = Int32(res.activeChannelCount)
                var masterVol = Float(state.pointee.masterVolume) * 0.5
                vDSP_vsmul(res.sumL, 1, &masterVol, res.sumL, 1, vDSP_Length(chunkFrames))
                vDSP_vsmul(res.sumR, 1, &masterVol, res.sumR, 1, vDSP_Length(chunkFrames))

                // Master Safety Limiter (1ms attack, 100ms release approximation)
                if state.pointee.isMasterLimiterEnabled != 0 {
                    let release: Float = 0.9999 // Slow release
                    let attack:  Float = 0.1    // Fast attack
                    for i in 0..<chunkFrames {
                        let peak = max(abs(res.sumL[i]), abs(res.sumR[i]))
                        let targetGain: Float = peak > 1.0 ? 1.0 / peak : 1.0
                        if targetGain < res.limiterGain {
                            res.limiterGain += (targetGain - res.limiterGain) * attack
                        } else {
                            res.limiterGain += (targetGain - res.limiterGain) * (1.0 - release)
                        }
                        res.sumL[i] *= res.limiterGain
                        res.sumR[i] *= res.limiterGain
                    }
                } else {
                    // Fallback to soft clipping if limiter is off
                    for i in 0..<chunkFrames {
                        res.sumL[i] = tanhf(res.sumL[i])
                        res.sumR[i] = tanhf(res.sumR[i])
                    }
                }

                var peakL: Float = 0
                vDSP_maxmgv(res.sumL, 1, &peakL, vDSP_Length(chunkFrames))
                var peakR: Float = 0
                vDSP_maxmgv(res.sumR, 1, &peakR, vDSP_Length(chunkFrames))
                hostPeak = max(hostPeak, peakL, peakR)

                // Mastering-grade metering: K-weighted LUFS + 4× true-peak + phase correlation.
                // Runs on the post-master (post-limiter) sumL/sumR — this is what the listener hears.
                // Chunk-agnostic: its 100 ms accumulators span chunk seams.
                node.masterMeter.process(stereoL: res.sumL, stereoR: res.sumR,
                                         frames: chunkFrames, sampleRate: node.sampleRate)

                if let dstL, let dstR {
                    memcpy(dstL.advanced(by: chunkStart), res.sumL, chunkFrames * MemoryLayout<Float>.size)
                    memcpy(dstR.advanced(by: chunkStart), res.sumR, chunkFrames * MemoryLayout<Float>.size)
                }
                chunkStart += chunkFrames
            }
            node.tickAccumulator.store(Double(tickRemain) + tickFrac, ordering: .relaxed)
            state.pointee.peakLevel = hostPeak

            state.pointee.truePeak         = node.masterMeter.truePeak
            state.pointee.lufsMomentary    = node.masterMeter.momentaryLUFS
            state.pointee.lufsShortTerm    = node.masterMeter.shortTermLUFS
            state.pointee.lufsIntegrated   = node.masterMeter.integratedLUFS
            state.pointee.phaseCorrelation = node.masterMeter.phaseCorrelation
            return noErr
        }
    }

    // MARK: - Pre-armed Parallel Voice Pass (D-56)

    /// Fixed per-voice body for the pre-armed multicore pool — the closure
    /// stored once at init calls this; no per-tick closure is ever created.
    /// Runs on a worker thread; reads the per-tick parameters the audio
    /// thread wrote into `voicePassFrameCount` / `voicePassSidechainSource` /
    /// `voicePassSampleRate` immediately before `voiceScheduler.run(total:)`
    /// — the go semaphore orders those writes before these reads.
    ///
    /// Pass 1 of the two-pass mix: each worker processes its assigned voice
    /// into thread-local scratch slots. PDC mutation is per-channel so it
    /// stays safe in parallel. The sidechain source's peak is captured here;
    /// only the source voice writes `res.sidechainPeak`, so even though the
    /// field is shared there is no race.
    fileprivate func processParallelVoicePass(_ idx: Int) {
        let res = resources
        let bank = sampleBank
        let toProcess = voicePassFrameCount
        let scSource = voicePassSidechainSource
        let i = res.activeChannelIndices[idx]
        let vp = res.voices.advanced(by: i)
        guard vp.pointee.active else { return }

        let sL = res.threadScratchL[idx]
        let sR = res.threadScratchR[idx]
        let sM = res.threadScratchMono[idx]
        vDSP_vclr(sL, 1, vDSP_Length(toProcess))
        vDSP_vclr(sR, 1, vDSP_Length(toProcess))
        vDSP_vclr(sM, 1, vDSP_Length(toProcess))
        vp.pointee.process(bufferL: sL, bufferR: sR,
                           scratchBuffer: res.threadInterpScratch[idx],
                           monoBuffer: sM,
                           positionsScratch: res.threadPositionsScratch[idx],
                           sampleBank: bank, count: toProcess,
                           sampleRate: voicePassSampleRate)

        if Int32(i) == scSource {
            var p: Float = 0
            vDSP_maxmgv(sL, 1, &p, vDSP_Length(toProcess))
            res.sidechainPeak = max(res.sidechainPeak, p)
        }

        let lat = res.channelLatencies[i]
        if lat > 0 {
            let dBufL = res.delayBuffersL[i]
            let dBufR = res.delayBuffersR[i]
            let dMax = res.maxDelayFrames
            var dIdx = res.delayIndices[i]
            for j in 0..<toProcess {
                let inL = sL[j]; let inR = sR[j]
                dBufL[dIdx] = inL; dBufR[dIdx] = inR
                let rIdx = (dIdx - lat + dMax) % dMax
                sL[j] = dBufL[rIdx]; sR[j] = dBufR[rIdx]
                dIdx = (dIdx + 1) % dMax
            }
            res.delayIndices[i] = dIdx
        }
    }

    // MARK: - Offline Render

    @discardableResult
    public func renderOffline(
        frames:  Int,
        snap:    SongSnapshot,
        state:   UnsafeMutablePointer<EngineSharedState>,
        bufferL: UnsafeMutablePointer<Float>,
        bufferR: UnsafeMutablePointer<Float>
    ) -> Int {
        let res  = resources
        let bank = sampleBank
        // Hold the automation/mod snapshots for the whole offline pass. This
        // path runs on a background thread (ARC is allowed here) and is NOT
        // covered by the render block's grace epoch, so it must retain —
        // through the validated load→retain→re-load protocol (see
        // `retainedAutomationSnapshot`), since a bare load→retain races the
        // swap-and-drain that can free the object mid-acquire.
        let autoHeld = retainedAutomationSnapshot()
        let modHeld  = retainedModSnapshot()
        defer {
            autoHeld?.release()
            modHeld?.release()
        }
        // Resume the sub-tick phase left by the previous offline call — export
        // loops render one ~4096-frame buffer per call, and resetting the phase
        // per call dropped the in-flight tick's remainder at every boundary,
        // making exports run fast and truncate the song tail.
        let packedPhase = offlineTickAccumulator.load(ordering: .relaxed)
        var tickRemain  = Int(packedPhase)
        var tickFrac    = packedPhase - Double(tickRemain)
        var totalWritten = 0
        // V8-3 defense-in-depth: never render more than the offline cap per
        // call, so a caller whose length arithmetic wrapped (or a runaway
        // loop) cannot drive an unbounded pass. Callers compute their buffer
        // sizing with `offlineBounceFrames` — see its contract comment.
        let boundedFrames = min(frames, Self.kMaxOfflineRenderFrames)
        // External-reset contract (D-52): callers that zero
        // `samplesProcessed` — transport stop, and the test/stress harnesses
        // that realign tick 0 — request a fresh tick phase. Production
        // exports build a fresh EngineSharedState whose counter is already
        // zero, so this only ever re-zeroes an already-zero phase there.
        if state.pointee.samplesProcessed == 0 { res.tickPhase = 0 }

        while totalWritten < boundedFrames && state.pointee.isPlaying != 0 {
            let chunkSize = min(boundedFrames - totalWritten, res.maxFrames)
            vDSP_vclr(res.sumL, 1, vDSP_Length(chunkSize))
            vDSP_vclr(res.sumR, 1, vDSP_Length(chunkSize))
            for b in 0..<kAuxBusCount {
                vDSP_vclr(res.busL[b], 1, vDSP_Length(chunkSize))
                vDSP_vclr(res.busR[b], 1, vDSP_Length(chunkSize))
            }
            var samplesInChunk = 0

            while samplesInChunk < chunkSize {
                if tickRemain == 0 {
                    // D-52: tick phase owned by RenderResources (see the
                    // realtime block for the full contract).
                    let currentTick = Int(res.tickPhase)
                    state.pointee.samplesProcessed &+= 1
                    let tpr = Int32(max(1, state.pointee.ticksPerRow))
                    res.tickPhase &+= 1
                    if res.tickPhase >= tpr || res.tickPhase < 0 { res.tickPhase = 0 }

                    let autoSnap = autoHeld?.takeUnretainedValue()
                    let modSnap  = modHeld?.takeUnretainedValue()
                    if AudioRenderNode.processTickSequencer(snap: snap, state: state, res: res, currentTick: currentTick, wrapOnEnd: false, sampleRate: self.sampleRate, auto: autoSnap, mod: modSnap) {
                        break
                    }

                    let spt   = (self.sampleRate * 2.5) / Double(max(32, state.pointee.bpm))
                    let ideal = spt + tickFrac
                    tickRemain = Int(ideal)
                    tickFrac   = ideal - Double(tickRemain)
                }

                let remaining = chunkSize - samplesInChunk
                let toProcess = min(remaining, tickRemain)
                if toProcess > 0 {
                    for idx in 0..<res.activeChannelCount {
                        let i = res.activeChannelIndices[idx]
                        let vp = res.voices.advanced(by: i)
                        guard vp.pointee.active else { continue }
                        vDSP_vclr(res.scratchL, 1, vDSP_Length(toProcess))
                        vDSP_vclr(res.scratchR, 1, vDSP_Length(toProcess))
                        vDSP_vclr(res.scratchMono, 1, vDSP_Length(toProcess))
                        vp.pointee.process(bufferL: res.scratchL, bufferR: res.scratchR, scratchBuffer: res.interpScratch, monoBuffer: res.scratchMono, positionsScratch: res.positionsScratch, sampleBank: bank, count: toProcess, sampleRate: Float(self.sampleRate))
                        var vol = res.channelVolumes[i]
                        // V27-0: engine-side mute/solo mask (see the realtime
                        // path). Offline states carry an empty mask unless the
                        // caller raises one — freezeChannel/exportStems solo
                        // their target here so volume automation cannot
                        // resurrect the other channels (V27-1).
                        if !state.pointee.isChannelAudible(i) { vol = 0 }
                        let dst = samplesInChunk
                        vDSP_vsma(res.scratchL, 1, &vol, res.sumL.advanced(by: dst), 1,
                                  res.sumL.advanced(by: dst), 1, vDSP_Length(toProcess))
                        vDSP_vsma(res.scratchR, 1, &vol, res.sumR.advanced(by: dst), 1,
                                  res.sumR.advanced(by: dst), 1, vDSP_Length(toProcess))

                        for b in 0..<kAuxBusCount {
                            let sendAmt = res.sendAmounts[i * kAuxBusCount + b]
                            if sendAmt > 0 {
                                var sendGain = vol * sendAmt
                                vDSP_vsma(res.scratchL, 1, &sendGain,
                                          res.busL[b].advanced(by: dst), 1,
                                          res.busL[b].advanced(by: dst), 1, vDSP_Length(toProcess))
                                vDSP_vsma(res.scratchR, 1, &sendGain,
                                          res.busR[b].advanced(by: dst), 1,
                                          res.busR[b].advanced(by: dst), 1, vDSP_Length(toProcess))
                            }
                        }
                    }

                    // Sum Metronome — per tick segment, mirroring the realtime
                    // block's per-segment stage (see renderBlock). A trigger
                    // fired at a row boundary inside the chunk must not be
                    // applied to samples before that boundary: the old
                    // chunk-level stage placed click onsets at chunk starts
                    // (up to one chunk early) and retroactively reset the
                    // phase/decay for pre-trigger samples. Runs on the offline
                    // path too so exports honor the user's "render with click"
                    // preference, and so UAT can verify the trigger fired by
                    // checking the output buffer's energy.
                    if state.pointee.isMetronomeEnabled != 0 && res.metronomeAmplitude > 0.001 {
                        // D-51: the click pitch is the live phase increment
                        // (downbeat accent = one octave up), not a fixed rate.
                        for j in 0..<toProcess {
                            let val = sinf(res.metronomePhase * res.metronomePhaseIncrement) * res.metronomeAmplitude
                            res.sumL[samplesInChunk + j] += val
                            res.sumR[samplesInChunk + j] += val
                            res.metronomePhase    += 1.0
                            res.metronomeAmplitude *= 0.9992
                        }
                    }

                    samplesInChunk += toProcess
                    tickRemain     -= toProcess
                }
                if state.pointee.isPlaying == 0 { break }
            } // inner while

            for b in 0..<kAuxBusCount {
                var bvol = res.busVolumes[b]
                if bvol > 0 {
                    vDSP_vsma(res.busL[b], 1, &bvol, res.sumL, 1, res.sumL, 1, vDSP_Length(chunkSize))
                    vDSP_vsma(res.busR[b], 1, &bvol, res.sumR, 1, res.sumR, 1, vDSP_Length(chunkSize))
                }
            }

            var masterVol = Float(state.pointee.masterVolume) * 0.5
            vDSP_vsmul(res.sumL, 1, &masterVol, res.sumL, 1, vDSP_Length(chunkSize))
            vDSP_vsmul(res.sumR, 1, &masterVol, res.sumR, 1, vDSP_Length(chunkSize))

            // Same master safety stage as the realtime render block: the
            // soft-knee limiter when the caller's offlineState has the limiter
            // flag set, the tanh soft-clip fallback when it does not. The
            // envelope lives in `offlineLimiterGain` — its own state, reset at
            // each offline session start — and persists across this export
            // loop's per-buffer calls the same way `limiterGain` persists
            // across realtime render blocks.
            if state.pointee.isMasterLimiterEnabled != 0 {
                let release: Float = 0.9999 // Slow release
                let attack:  Float = 0.1    // Fast attack
                for i in 0..<chunkSize {
                    let peak = max(abs(res.sumL[i]), abs(res.sumR[i]))
                    let targetGain: Float = peak > 1.0 ? 1.0 / peak : 1.0
                    if targetGain < res.offlineLimiterGain {
                        res.offlineLimiterGain += (targetGain - res.offlineLimiterGain) * attack
                    } else {
                        res.offlineLimiterGain += (targetGain - res.offlineLimiterGain) * (1.0 - release)
                    }
                    res.sumL[i] *= res.offlineLimiterGain
                    res.sumR[i] *= res.offlineLimiterGain
                }
            } else {
                // Fallback to soft clipping if limiter is off
                for i in 0..<chunkSize {
                    res.sumL[i] = tanhf(res.sumL[i])
                    res.sumR[i] = tanhf(res.sumR[i])
                }
            }

            memcpy(bufferL.advanced(by: totalWritten), res.sumL, chunkSize * MemoryLayout<Float>.size)
            memcpy(bufferR.advanced(by: totalWritten), res.sumR, chunkSize * MemoryLayout<Float>.size)
            totalWritten += chunkSize
        }

        // Hand the in-flight tick's remainder to the next offline call so the
        // tick clock stays continuous across the export loop's buffer seams.
        offlineTickAccumulator.store(Double(tickRemain) + tickFrac, ordering: .relaxed)
        return totalWritten
    }

    // MARK: - Concurrent offline render

    /// Multi-core offline render. Voice processing is parallelized across cores via
    /// `DispatchQueue.concurrentPerform` using the pre-allocated per-thread scratch
    /// buffers on `RenderResources` — no allocation on the render path.
    ///
    /// Mixing (vsma into sumL/sumR + bus sends) happens under a spinlock per voice,
    /// which is cheap relative to the voice.process cost. For typical projects with
    /// 20–200 active voices this gives a ~4-6× speedup on an M-series 8-core vs the
    /// serial path. Realtime render stays serial — this path is offline-only.
    ///
    /// Drop-in replacement for `renderOffline(...)` when the caller can afford
    /// coarser lock contention in exchange for faster bounce times.
    @discardableResult
    public func renderOfflineConcurrent(
        frames:  Int,
        snap:    SongSnapshot,
        state:   UnsafeMutablePointer<EngineSharedState>,
        bufferL: UnsafeMutablePointer<Float>,
        bufferR: UnsafeMutablePointer<Float>
    ) -> Int {
        let res = resources
        let bank = sampleBank
        // Same as renderOffline: hold real (validated — see
        // `retainedAutomationSnapshot`) retains for the whole pass — this
        // worker-thread path is not covered by the render block's grace epoch.
        let autoHeld = retainedAutomationSnapshot()
        let modHeld  = retainedModSnapshot()
        defer {
            autoHeld?.release()
            modHeld?.release()
        }
        // Same phase persistence as renderOffline: the accumulator carries the
        // sub-tick phase across the export loop's per-buffer calls.
        let packedPhase = offlineTickAccumulator.load(ordering: .relaxed)
        var tickRemain  = Int(packedPhase)
        var tickFrac    = packedPhase - Double(tickRemain)
        var totalWritten = 0
        let mixLock = NSLock()
        // V8-3 defense-in-depth + D-52 external-reset contract — same as the
        // serial offline path above.
        let boundedFrames = min(frames, Self.kMaxOfflineRenderFrames)
        if state.pointee.samplesProcessed == 0 { res.tickPhase = 0 }

        while totalWritten < boundedFrames && state.pointee.isPlaying != 0 {
            let chunkSize = min(boundedFrames - totalWritten, res.maxFrames)
            vDSP_vclr(res.sumL, 1, vDSP_Length(chunkSize))
            vDSP_vclr(res.sumR, 1, vDSP_Length(chunkSize))
            for b in 0..<kAuxBusCount {
                vDSP_vclr(res.busL[b], 1, vDSP_Length(chunkSize))
                vDSP_vclr(res.busR[b], 1, vDSP_Length(chunkSize))
            }
            var samplesInChunk = 0

            while samplesInChunk < chunkSize {
                if tickRemain == 0 {
                    // D-52: tick phase owned by RenderResources (see the
                    // realtime block for the full contract).
                    let currentTick = Int(res.tickPhase)
                    state.pointee.samplesProcessed &+= 1
                    let tpr = Int32(max(1, state.pointee.ticksPerRow))
                    res.tickPhase &+= 1
                    if res.tickPhase >= tpr || res.tickPhase < 0 { res.tickPhase = 0 }
                    let autoSnap = autoHeld?.takeUnretainedValue()
                    let modSnap  = modHeld?.takeUnretainedValue()
                    if AudioRenderNode.processTickSequencer(snap: snap, state: state, res: res,
                                                            currentTick: currentTick, wrapOnEnd: false,
                                                            sampleRate: self.sampleRate,
                                                            auto: autoSnap, mod: modSnap) {
                        break
                    }
                    let spt   = (self.sampleRate * 2.5) / Double(max(32, state.pointee.bpm))
                    let ideal = spt + tickFrac
                    tickRemain = Int(ideal); tickFrac = ideal - Double(tickRemain)
                }

                let remaining = chunkSize - samplesInChunk
                let toProcess = min(remaining, tickRemain)
                let dst = samplesInChunk
                if toProcess > 0 {
                    let sampleRate = Float(self.sampleRate)
                    let activeCount = res.activeChannelCount

                    // Parallel voice processing. Each iteration owns a unique scratch
                    // slot indexed by `idx`; voiceThreadSlots == kMaxChannels so collisions
                    // are impossible. (An earlier "round-robin mod 8" allocation could
                    // race two iterations onto the same slot — a real bug, caught by the
                    // serial-vs-concurrent parity test in UAT 53.)
                    DispatchQueue.concurrentPerform(iterations: activeCount) { idx in
                        let i = res.activeChannelIndices[idx]
                        let vp = res.voices.advanced(by: i)
                        guard vp.pointee.active else { return }

                        let slot = idx
                        let sL = res.threadScratchL[slot]
                        let sR = res.threadScratchR[slot]
                        let sM = res.threadScratchMono[slot]
                        vDSP_vclr(sL, 1, vDSP_Length(toProcess))
                        vDSP_vclr(sR, 1, vDSP_Length(toProcess))
                        vDSP_vclr(sM, 1, vDSP_Length(toProcess))
                        vp.pointee.process(bufferL: sL, bufferR: sR,
                                           scratchBuffer: res.threadInterpScratch[slot],
                                           monoBuffer: sM,
                                           positionsScratch: res.threadPositionsScratch[slot],
                                           sampleBank: bank, count: toProcess,
                                           sampleRate: sampleRate)

                        var vol = res.channelVolumes[i]
                        // V27-0: engine-side mute/solo mask (see the realtime
                        // path). Offline states carry an empty mask unless the
                        // caller raises one — freezeChannel/exportStems solo
                        // their target here so volume automation cannot
                        // resurrect the other channels (V27-1).
                        if !state.pointee.isChannelAudible(i) { vol = 0 }
                        mixLock.lock()
                        vDSP_vsma(sL, 1, &vol, res.sumL.advanced(by: dst), 1,
                                  res.sumL.advanced(by: dst), 1, vDSP_Length(toProcess))
                        vDSP_vsma(sR, 1, &vol, res.sumR.advanced(by: dst), 1,
                                  res.sumR.advanced(by: dst), 1, vDSP_Length(toProcess))
                        for b in 0..<kAuxBusCount {
                            let sendAmt = res.sendAmounts[i * kAuxBusCount + b]
                            if sendAmt > 0 {
                                var sendGain = vol * sendAmt
                                vDSP_vsma(sL, 1, &sendGain, res.busL[b].advanced(by: dst), 1,
                                          res.busL[b].advanced(by: dst), 1, vDSP_Length(toProcess))
                                vDSP_vsma(sR, 1, &sendGain, res.busR[b].advanced(by: dst), 1,
                                          res.busR[b].advanced(by: dst), 1, vDSP_Length(toProcess))
                            }
                        }
                        mixLock.unlock()
                    }

                    // Sum Metronome — per tick segment, mirroring the realtime
                    // block and `renderOffline` above (see the note there for
                    // why the old chunk-level stage misaligned click onsets).
                    // Runs after the mixLock-parallel voice pass, so it is
                    // single-threaded like the realtime stage.
                    if state.pointee.isMetronomeEnabled != 0 && res.metronomeAmplitude > 0.001 {
                        // D-51: the click pitch is the live phase increment
                        // (downbeat accent = one octave up), not a fixed rate.
                        for j in 0..<toProcess {
                            let val = sinf(res.metronomePhase * res.metronomePhaseIncrement) * res.metronomeAmplitude
                            res.sumL[samplesInChunk + j] += val
                            res.sumR[samplesInChunk + j] += val
                            res.metronomePhase    += 1.0
                            res.metronomeAmplitude *= 0.9992
                        }
                    }

                    samplesInChunk += toProcess
                    tickRemain     -= toProcess
                }
                if state.pointee.isPlaying == 0 { break }
            }

            for b in 0..<kAuxBusCount {
                var bvol = res.busVolumes[b]
                if bvol > 0 {
                    vDSP_vsma(res.busL[b], 1, &bvol, res.sumL, 1, res.sumL, 1, vDSP_Length(chunkSize))
                    vDSP_vsma(res.busR[b], 1, &bvol, res.sumR, 1, res.sumR, 1, vDSP_Length(chunkSize))
                }
            }

            var masterVol = Float(state.pointee.masterVolume) * 0.5
            vDSP_vsmul(res.sumL, 1, &masterVol, res.sumL, 1, vDSP_Length(chunkSize))
            vDSP_vsmul(res.sumR, 1, &masterVol, res.sumR, 1, vDSP_Length(chunkSize))

            // Same master safety stage as the realtime render block (see the
            // identical branch in `renderOffline`): limiter when the caller's
            // offlineState flag is set, tanh soft-clip fallback when not. The
            // envelope lives in `offlineLimiterGain`, shared with the serial
            // offline path so a serial render and a concurrent render of the
            // same session follow the same gain trajectory.
            if state.pointee.isMasterLimiterEnabled != 0 {
                let release: Float = 0.9999 // Slow release
                let attack:  Float = 0.1    // Fast attack
                for i in 0..<chunkSize {
                    let peak = max(abs(res.sumL[i]), abs(res.sumR[i]))
                    let targetGain: Float = peak > 1.0 ? 1.0 / peak : 1.0
                    if targetGain < res.offlineLimiterGain {
                        res.offlineLimiterGain += (targetGain - res.offlineLimiterGain) * attack
                    } else {
                        res.offlineLimiterGain += (targetGain - res.offlineLimiterGain) * (1.0 - release)
                    }
                    res.sumL[i] *= res.offlineLimiterGain
                    res.sumR[i] *= res.offlineLimiterGain
                }
            } else {
                // Fallback to soft clipping if limiter is off
                for i in 0..<chunkSize {
                    res.sumL[i] = tanhf(res.sumL[i])
                    res.sumR[i] = tanhf(res.sumR[i])
                }
            }

            memcpy(bufferL.advanced(by: totalWritten), res.sumL, chunkSize * MemoryLayout<Float>.size)
            memcpy(bufferR.advanced(by: totalWritten), res.sumR, chunkSize * MemoryLayout<Float>.size)
            totalWritten += chunkSize
        }

        // Hand the in-flight tick's remainder to the next offline call so the
        // tick clock stays continuous across the export loop's buffer seams.
        offlineTickAccumulator.store(Double(tickRemain) + tickFrac, ordering: .relaxed)
        return totalWritten
    }
}
