/*
 *  PROJECT ToooT (ToooT_UI)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *  Enterprise-grade AUv3 Hosting and Hardware Routing.
 *
 *  AudioRenderNode integration:
 *    • AudioRenderNode.renderBlock replaces AudioEngine.internalRenderBlock
 *      as the CoreAudio callback — eliminating the SongData data race.
 *    • AudioEngine is still registered as an AUAudioUnit (required for AUv3 hosting),
 *      and its sharedStatePtr is shared with AudioRenderNode (single source of truth
 *      for playback counters, master volume, mute flags etc.).
 *    • swapSnapshot() is the ONLY legal way to update song data during playback.
 */

import Foundation
import CoreAudio
import AudioToolbox
import AVFoundation
import CoreMIDI
import Accelerate
import os.log
import Synchronization
import ToooT_Core
import ToooT_Plugins
import ToooT_IO
import ToooT_VST3
import ToooT_CLAP

private let hostLog = Logger(subsystem: "com.apple.ProjectToooT", category: "AudioHost")

/// Routing kind for a hosted instrument slot (see `RenderBlockWrapper`).
///   empty            — no block installed
///   musicDevice      — AUv3 instrument: a SOURCE. It renders into its own
///                      stereo scratch, which is summed into the master (a
///                      music device WRITES its output buffer, so handing it
///                      the master ioData would overwrite the whole mix).
///   inPlaceProcessor — VST3/CLAP slot: processes the buffer in place; on the
///                      master that is an honest master-insert placement.
private enum InstrumentSlotKind: UInt8 {
    case empty = 0
    case musicDevice = 1
    case inPlaceProcessor = 2
}

/// One raw MIDI 1.0 message staged for hosted AUv3 instruments:
/// `ToooT_Core.HostedMIDIEvent` (D-35). Producer: the hosted-instrument
/// CoreMIDI mirror port (delivery thread) via `hostedMidiRing`, and the
/// engine's sequencer/UI feed via `engineHostedMIDI` — one ring per
/// producer keeps the SPSC discipline. Consumer: the CoreAudio IO thread,
/// which converts each event into an `AUMIDIEvent` in the per-block event
/// chain, partitioned one chain per tracker channel (D-83/D-85). The status
/// byte carries the MIDI channel (0x90 | ch …), so plugins that filter by
/// channel can do so themselves; the drain routes on
/// `HostedMIDIEvent.trackerChannel` instead — the nibble cannot hold tracker
/// channels above 15.

/// Which hosting surface a saved plugin slot came from (see
/// `HostedPluginDescriptor` and the "pluginManifest" TOOO key).
private enum HostedPluginKind: String, Codable {
    case auv3Effect
    case auv3Instrument
    case auv3Bus
    case vst3
    case clap
}

/// Everything needed to re-create one loaded plugin slot after a process
/// restart, serialized as JSON under the reserved "pluginManifest" key of
/// the TOOO chunk. Plugin state alone is dead data — without the descriptor
/// nothing re-instantiates the AU before `setPluginStates` runs, so a
/// reloaded document restored state into an empty `insertPlugins` dict and
/// the plugins came back silent. Encoded as JSON (not a plist) so the
/// manifest stays human-inspectable in the base64-decoded trailer.
private struct HostedPluginDescriptor: Codable {
    var id: String                    // slot key, e.g. "3_inst" / "3_2" / "bus0_1"
    var channel: Int                  // tracker channel, or bus index for .auv3Bus
    var kind: HostedPluginKind
    var componentType: UInt32?        // AudioComponentDescription (AUv3 kinds)
    var componentSubType: UInt32?
    var componentManufacturer: UInt32?
    var vst3Path: String?             // .vst3 loader path (VST3 SDK not vendored yet)
    var clapBundlePath: String?       // .clap bundle path (CLAP kind)
    var clapPluginID: String?         // factory plugin id (CLAP kind)
}

/// Immutable per-generation table of instrument slots, published through a
/// single atomic pointer word (see `RenderBlockWrapper.publishInstrumentSlot`).
/// Every slot's block and routing kind live in ONE immutable object, so the
/// IO thread can never pair a block from one generation with a kind from
/// another — any table it reads is internally consistent by construction,
/// with no epoch validation and no retry loop.
private final class InstrumentSlotTable {
    let slots: [(block: AUInternalRenderBlock?, kind: InstrumentSlotKind)]
    init(slots: [(block: AUInternalRenderBlock?, kind: InstrumentSlotKind)]) {
        self.slots = slots
    }
}

// MARK: - Render callback wrapper (lives on the CoreAudio real-time thread)

/// NOTE on placement: this wrapper runs POST-sum. By the time it sees ioData,
/// AudioRenderNode.renderBlock has already mixed every channel into the
/// master, so per-channel AUv3 INSERT effects cannot be applied here (the old
/// code cascaded every channel's chain over the full mix N times, and handed
/// instruments the master buffer). Per-channel insert chains are installed
/// into the slot tables below and consumed by the AudioRenderNode pre-sum
/// hook once it lands in ToooT_Core (contract: `ChannelInsertSnapshot` +
/// `AudioRenderNode.swapChannelInserts(_:)`, hooking the per-channel loop
/// between fader and the sum/bus sends). Until then the wrapper deliberately
/// bypasses them and AudioHost logs that at load time.
private final class RenderBlockWrapper: @unchecked Sendable {
    // engineBlock is now AudioRenderNode.renderBlock — race-free.
    let engineBlock:    AUInternalRenderBlock
    let stereoWideBlock: AUInternalRenderBlock?
    let reverbBlock:    AUInternalRenderBlock?
    let masterEQBlock:   AUInternalRenderBlock?
    let statePtr:       UnsafeMutablePointer<EngineSharedState>
    let renderResources: RenderResources  // access to bus buffers + bus volumes

    // Hosted AUv3 slot tables. Fixed-size arrays of block pointers so the
    // render path never allocates. kMaxChannels channels, max 4 plugins per
    // channel + 1 instrument slot; kAuxBusCount buses, max 4 plugins per bus.
    // Published RT-safely — see `publishSlotUpdate`.
    nonisolated(unsafe) let pluginBlocks: UnsafeMutablePointer<AUInternalRenderBlock?>
    /// Instrument slots: ONE atomic word holding an `Unmanaged` pointer to
    /// the current immutable `InstrumentSlotTable` (block + routing kind per
    /// channel). 0 = nothing published yet. The whole table travels in a
    /// single word, so a reader can never observe a torn (block, kind)
    /// combination — an acquire load either sees the whole old table or the
    /// whole new one. See `publishInstrumentSlot` / `loadInstrumentSlot`.
    let instrumentTable: Atomic<UInt> = .init(0)
    nonisolated(unsafe) let pluginCounts: UnsafeMutablePointer<Int32>

    // Per-bus AUv3 insert chains. Up to 4 slots per bus. The insert block reads + writes
    // the bus buffer via a pre-allocated AudioBufferList hand-crafted to point at
    // `res.busL[b]` / `res.busR[b]`. After the whole bus chain runs, the wrapper sums
    // the (now-processed) bus buffers into the master ioData.
    nonisolated(unsafe) let busInsertBlocks: UnsafeMutablePointer<AUInternalRenderBlock?>  // kAuxBusCount * 4
    nonisolated(unsafe) let busPluginCounts: UnsafeMutablePointer<Int32>                    // kAuxBusCount
    nonisolated(unsafe) let busBufferLists:  [UnsafeMutableAudioBufferListPointer]          // one per bus

    // ── RT-safe slot publication ──
    // The plugin/bus slot tables are written from the main actor (plugin
    // loads) and read on the CoreAudio IO thread. Publication goes through
    // the `slotEpoch` seqlock (see `publishSlotUpdate`). Instrument slots
    // bypass the seqlock: they publish a whole (block, kind) snapshot
    // through one atomic word (see `publishInstrumentSlot`), so no epoch
    // validation is needed and no replaced block can be executed freed.
    let slotEpoch: Atomic<UInt> = .init(0)
    /// Every instrument-slot table generation ever published, main-actor-only
    /// and append-only (never drained — bounded by one entry per instrument
    /// publication this session, ~2 KB of slot tuples per entry). The IO
    /// thread can hold a stale word across a replacement, so each generation
    /// — and the render blocks it pins — stays alive for the wrapper's
    /// lifetime; the same grace idea as the render node's deferred snapshot
    /// deallocation queue.
    private var instrumentTables: [InstrumentSlotTable] = []
    /// The generation `instrumentTable`'s word points at (main-actor mirror,
    /// so publication can copy from it without decoding the word).
    private var currentInstrumentTable: InstrumentSlotTable? = nil
    /// 1 = an offline export owns the shared RenderResources; the live
    /// callback renders silence (see `AudioHost.suspendLiveRenderForExport`).
    let suspendGate: Atomic<UInt> = .init(0)

    // ── Hosted-instrument MIDI (D-35) ──
    // Staging ring between the CoreMIDI mirror port's delivery thread (the
    // single producer — CoreMIDI serialises delivery per client) and the
    // CoreAudio IO thread (the single consumer). The IO thread drains it once
    // per render block into the pre-allocated event pool below and passes the
    // linked list to every hosted instrument block as `renderEvents`; the
    // old path hardcoded nil there, so instruments never received MIDI.
    //
    // D-35 sequencer→hosted handoff — implemented end to end: the engine
    // (AudioRenderNode) carries a per-channel hosted-instrument mask,
    // published here through `publishInstrumentSlot` (a music-device slot
    // marks the channel hosted), and pushes HostedMIDIEvent(status:
    // 0x90|ch or 0x80|ch, d1: note, d2: velocity·127, sampleOffset: the
    // tick's offset within the current output block) through the sink this
    // setup binds to `hostedMidiRing.push` instead of triggering the
    // internal voice. Offsets are relative to the START of the current
    // output block and pushed in dispatch order; the drain below clamps
    // them into the block and sorts the chain by time, so hosted notes land
    // at the same intra-block sample the internal voices trigger at.
    let hostedMidiRing = AtomicRingBuffer<HostedMIDIEvent>(capacity: 1024)
    /// Fixed capacity of `midiEventPool` — events beyond this are dropped for
    /// the block (same overflow policy as the engine's eventBuffer).
    static let midiEventPoolCapacity = 256
    /// Pre-allocated AURenderEvent storage for one render block's linked
    /// list. Reused every block; the IO thread overwrites slots 0..<n and
    /// never reads past what it wrote this block. Allocated once at init
    /// (main thread), freed in deinit — no allocation on the render path.
    nonisolated(unsafe) let midiEventPool: UnsafeMutablePointer<AURenderEvent>

    // D-83/D-85 per-slot routing: the drain partitions the pool into one
    // time-ordered chain per tracker channel (keyed on
    // `HostedMIDIEvent.trackerChannel`) instead of one shared chain, so a
    // pattern note reaches only the music-device slot of its own channel.
    // All three arrays are allocated once at init (main thread) and then
    // touched only on the IO thread; element writes never reallocate.
    /// Head of channel `ch`'s event chain for this block (nil = nothing
    /// staged for that channel).
    nonisolated(unsafe) var hostedMidiHeads: [UnsafeMutablePointer<AURenderEvent>?] =
        .init(repeating: nil, count: kMaxChannels)
    /// Tracker-channel tag for pool slot i, moved in lockstep with
    /// `midiEventPool` by the drain's sort.
    nonisolated(unsafe) var hostedEventChannelTags: [Int32] =
        .init(repeating: 0, count: RenderBlockWrapper.midiEventPoolCapacity)
    /// Channels whose published slot kind is `.musicDevice` this block, and
    /// how many of them are valid — physical-MIDI events (trackerChannel -1)
    /// are staged once per device channel so every hosted instrument hears
    /// the keyboard, matching the pre-partition behaviour.
    nonisolated(unsafe) var hostedDeviceChannels: [Int32] =
        .init(repeating: 0, count: kMaxChannels)
    nonisolated(unsafe) var hostedDeviceChannelCount: Int = 0

    /// D-35: the engine's sequencer→hosted-instrument staging ring
    /// (`AudioRenderNode.hostedMIDI`), bound once at setup BEFORE the output
    /// unit starts, so the drain below can merge it with the mirror ring.
    nonisolated(unsafe) var engineHostedMIDI: AtomicRingBuffer<HostedMIDIEvent>?

    // Instrument render scratch: a stable stereo AudioBufferList over
    // pre-allocated buffers. AUv3 music devices render into it each block
    // (cleared first) and the result is summed into the master ioData.
    // Buffers never move — only mDataByteSize changes per render call.
    nonisolated(unsafe) let instrumentScratchL: UnsafeMutablePointer<Float>
    nonisolated(unsafe) let instrumentScratchR: UnsafeMutablePointer<Float>
    nonisolated(unsafe) let instrumentBufferList: UnsafeMutableAudioBufferListPointer

    /// Host-side master safety limiter gain (the post-EQ/widen/reverb stage
    /// in `coreAudioRenderCallback`). Touched only on the CoreAudio IO thread
    /// — safe by confinement, same pattern as RenderResources.limiterGain.
    /// Kept separate from the engine's in-block limiter gain so the two
    /// stages do not couple.
    nonisolated(unsafe) var hostLimiterGain: Float = 1.0

    // ── Bus-insert plugin delay compensation (D-82) ──
    // The engine's per-channel PDC rings (res.channelLatencies) align native
    // voices against per-channel insert latency, but the AUv3 latency that
    // is actually reachable from this wrapper sits on the AUX-BUS insert
    // chains (step 3 below): a bus insert with latency L returns its wet
    // signal L samples after the dry mix it must align with. Compensation is
    // therefore a wrapper-side mechanism:
    //
    //   masterPDCSamples — the MAXIMUM total bus-insert latency across all
    //                      buses. The dry mix (engine sum + hosted-instrument
    //                      sources) is delayed by this amount so every wet
    //                      return can catch up.
    //   busPDCSamples[b] — the per-bus RESIDUAL: masterPDC − bus b's own
    //                      latency. Applied to the processed bus buffer
    //                      before it is summed, so every wet path lands
    //                      exactly masterPDC samples late, aligned with the
    //                      delayed dry.
    //
    // Published from the main actor (plugin load / unload) as plain aligned
    // Int32 stores — the same benign-race class as the engine's
    // channelLatencies: a mid-block store at worst applies the new offset
    // from the next sample on and can never corrupt a ring. Values are
    // clamped to the ring capacity (see `pdcRingFrames`).
    static let pdcRingFrames = 16384
    nonisolated(unsafe) var masterPDCSamples: Int32 = 0
    nonisolated(unsafe) let busPDCSamples: UnsafeMutablePointer<Int32>          // kAuxBusCount
    /// Per-stage delay rings, pre-allocated at init and only touched on the
    /// IO thread (confinement). Stage 0 is the master; stages 1…kAuxBusCount
    /// are the buses. Two channels per stage; the write index per stage
    /// advances once per rendered frame, so the ring carries state across
    /// blocks exactly like the engine's own PDC rings.
    nonisolated(unsafe) let pdcRingsL: UnsafeMutablePointer<Float>              // (1 + kAuxBusCount) * pdcRingFrames
    nonisolated(unsafe) let pdcRingsR: UnsafeMutablePointer<Float>              // (1 + kAuxBusCount) * pdcRingFrames
    nonisolated(unsafe) let pdcRingIndices: UnsafeMutablePointer<Int32>         // (1 + kAuxBusCount)

    /// Main actor only (plugin load/unload). Publishes bus `bus`'s residual
    /// compensation and the (recomputed) master delay. See the block comment
    /// above for the race class.
    func publishBusPDC(bus: Int, compensationSamples: Int32, masterSamples: Int32) {
        precondition(bus >= 0 && bus < kAuxBusCount, "publishBusPDC: bus \(bus) out of range")
        let cap = Int32(Self.pdcRingFrames - 1)
        busPDCSamples[bus] = max(0, min(compensationSamples, cap))
        masterPDCSamples = max(0, min(masterSamples, cap))
    }

    init(engineBlock:    @escaping AUInternalRenderBlock,
         stereoWideBlock: AUInternalRenderBlock?,
         reverbBlock:    AUInternalRenderBlock?,
         masterEQBlock:   AUInternalRenderBlock?,
         statePtr:       UnsafeMutablePointer<EngineSharedState>,
         renderResources: RenderResources) {
        self.engineBlock     = engineBlock
        self.stereoWideBlock = stereoWideBlock
        self.reverbBlock     = reverbBlock
        self.masterEQBlock   = masterEQBlock
        self.statePtr        = statePtr
        self.renderResources = renderResources

        self.pluginBlocks = .allocate(capacity: kMaxChannels * 4)
        self.pluginBlocks.initialize(repeating: nil, count: kMaxChannels * 4)
        self.pluginCounts = .allocate(capacity: kMaxChannels)
        self.pluginCounts.initialize(repeating: 0, count: kMaxChannels)

        self.busInsertBlocks = .allocate(capacity: kAuxBusCount * 4)
        self.busInsertBlocks.initialize(repeating: nil, count: kAuxBusCount * 4)
        self.busPluginCounts = .allocate(capacity: kAuxBusCount)
        self.busPluginCounts.initialize(repeating: 0, count: kAuxBusCount)

        // D-82 bus-insert PDC: one master stage + one stage per aux bus.
        let pdcStages = 1 + kAuxBusCount
        self.busPDCSamples = .allocate(capacity: kAuxBusCount)
        self.busPDCSamples.initialize(repeating: 0, count: kAuxBusCount)
        self.pdcRingsL = .allocate(capacity: pdcStages * Self.pdcRingFrames)
        self.pdcRingsR = .allocate(capacity: pdcStages * Self.pdcRingFrames)
        self.pdcRingsL.initialize(repeating: 0, count: pdcStages * Self.pdcRingFrames)
        self.pdcRingsR.initialize(repeating: 0, count: pdcStages * Self.pdcRingFrames)
        self.pdcRingIndices = .allocate(capacity: pdcStages)
        self.pdcRingIndices.initialize(repeating: 0, count: pdcStages)

        self.midiEventPool = .allocate(capacity: Self.midiEventPoolCapacity)
        // Zero-init so the IO thread's field-wise pool writes (see
        // `drainHostedMIDIEvents`) operate on defined storage, never malloc'd
        // garbage, on the first block.
        self.midiEventPool.initialize(repeating: AURenderEvent(), count: Self.midiEventPoolCapacity)

        let instFrames = renderResources.maxFrames
        self.instrumentScratchL = .allocate(capacity: instFrames)
        self.instrumentScratchL.initialize(repeating: 0, count: instFrames)
        self.instrumentScratchR = .allocate(capacity: instFrames)
        self.instrumentScratchR.initialize(repeating: 0, count: instFrames)
        let instABL = AudioBufferList.allocate(maximumBuffers: 2)
        instABL[0] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize:   0,
            mData:           UnsafeMutableRawPointer(self.instrumentScratchL))
        instABL[1] = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize:   0,
            mData:           UnsafeMutableRawPointer(self.instrumentScratchR))
        self.instrumentBufferList = instABL

        // Pre-allocate one 2-buffer AudioBufferList per bus. The mData pointers are set
        // once at init (they never move — res.busL[b] is stable for the life of the
        // RenderResources). Only mDataByteSize needs to change per render call.
        var lists: [UnsafeMutableAudioBufferListPointer] = []
        for b in 0..<kAuxBusCount {
            let abl = AudioBufferList.allocate(maximumBuffers: 2)
            abl[0] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize:   0,
                mData:           UnsafeMutableRawPointer(renderResources.busL[b]))
            abl[1] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize:   0,
                mData:           UnsafeMutableRawPointer(renderResources.busR[b]))
            lists.append(abl)
        }
        self.busBufferLists = lists
    }

    deinit {
        pluginBlocks.deallocate()
        pluginCounts.deallocate()
        busInsertBlocks.deallocate()
        busPluginCounts.deallocate()
        busPDCSamples.deallocate()
        pdcRingsL.deallocate()
        pdcRingsR.deallocate()
        pdcRingIndices.deallocate()
        midiEventPool.deallocate()
        instrumentScratchL.deallocate()
        instrumentScratchR.deallocate()
        free(instrumentBufferList.unsafeMutablePointer)
        for abl in busBufferLists { free(abl.unsafeMutablePointer) }
    }

    // MARK: RT-safe slot publication (writers: main actor / reader: IO thread)

    /// Seqlock publication for the plugin/bus tables. Bump to odd (tables
    /// unstable), mutate, bump to the next even generation with release
    /// ordering. Readers validate the epoch around every table read (see
    /// `loadBusSlotCount`); mid-publication they simply skip AUv3 processing
    /// for that block — never spin, never block, never allocate.
    ///
    /// Instrument slots do NOT go through the seqlock: their (block, kind)
    /// pair is published inside one immutable generation table via
    /// `publishInstrumentSlot` (an epoch-validated read of two separate
    /// fields can legally validate against a STALE epoch — an acquire load
    /// is not required to observe the newest value, only a coherent one —
    /// which would pair an old block with a new routing kind; a single
    /// pointer word cannot tear). Plugin and bus slots are single-value reads
    /// of monotonic tables, where the bounded epoch check is sufficient.
    func publishSlotUpdate(_ mutate: () -> Void) {
        let e = slotEpoch.load(ordering: .relaxed)
        slotEpoch.store(e &+ 1, ordering: .relaxed)   // odd — tables unstable
        mutate()
        slotEpoch.store(e &+ 2, ordering: .releasing) // even — new generation
    }

    /// Publishes an instrument slot's (block, kind) pair by swapping in a
    /// NEW immutable `InstrumentSlotTable` through ONE atomic pointer word,
    /// so the IO thread can never observe a torn pair (old block + new kind
    /// would route a music device onto the master ioData and overwrite the
    /// whole mix).
    ///
    /// Memory ordering: the new table is fully written and pinned by
    /// `instrumentTables` BEFORE the release-store of the word, so any reader
    /// that acquire-loads the new word also sees the table's contents. The
    /// reader never re-reads or re-validates anything: the table is
    /// immutable after publication, so a load either yields the whole old
    /// table or the whole new one — never a mix, and even a STALE pointer
    /// read (legal for an acquire load) yields a complete, consistent older
    /// generation. The word holds an UNRETAINED pointer; liveness is
    /// guaranteed by the append-only `instrumentTables` list, which keeps
    /// every generation (and the render blocks it pins) alive for the
    /// wrapper's lifetime — a reader can hold a stale word across
    /// arbitrarily many replacements and still dereference valid memory.
    /// 0 = nothing published yet (every slot empty).
    ///
    /// Main actor only. The per-publication table copy + allocation happens
    /// HERE (plugin load), never on the IO thread; the reader is a single
    /// wait-free acquire load. Preconditions an in-range channel: an
    /// out-of-range publish would subscript past the slot array.
    func publishInstrumentSlot(_ ch: Int, block: AUInternalRenderBlock?, kind: InstrumentSlotKind) {
        var slots = currentInstrumentTable?.slots
            ?? Array(repeating: (block: nil as AUInternalRenderBlock?,
                                 kind: InstrumentSlotKind.empty),
                     count: kMaxChannels)
        precondition(ch >= 0 && ch < slots.count,
                     "publishInstrumentSlot: channel \(ch) out of range")
        slots[ch] = (block, kind)
        // D-35: the hosted-instrument mask follows the slot kind — a
        // music-device slot is a hosted instrument whose block receives
        // sequencer/UI notes via the staging ring (the engine skips its
        // internal voice for that channel); every other kind, and an emptied
        // slot, restores the internal voice. Main-thread-only writer.
        renderResources.hostedInstrumentChannels[ch] = kind == .musicDevice ? 1 : 0
        let newTable = InstrumentSlotTable(slots: slots)
        instrumentTables.append(newTable)   // pin BEFORE the word is visible
        currentInstrumentTable = newTable
        instrumentTable.store(
            UInt(bitPattern: Unmanaged.passUnretained(newTable).toOpaque()),
            ordering: .releasing)
    }
}

// MARK: - RT slot readers (CoreAudio IO thread only)

/// Reads instrument slot `ch` — one acquire load of the table word yields
/// the whole immutable (block, kind) table for that generation, so the pair
/// is consistent by construction and no epoch validation or retry is
/// needed. Returns `.empty` for an empty slot — the caller skips AUv3
/// processing for that block instead of spinning.
@inline(__always)
private func loadInstrumentSlot(
    _ wrapper: RenderBlockWrapper, _ ch: Int
) -> (block: AUInternalRenderBlock?, kind: InstrumentSlotKind) {
    let word = wrapper.instrumentTable.load(ordering: .acquiring)
    guard word != 0,
          let raw = UnsafeRawPointer(bitPattern: word) else { return (nil, .empty) }
    // Unmanaged + takeUnretainedValue: the table is pinned by
    // `instrumentTables`, so the reference is valid for the duration of
    // this call without touching the retain count on the IO thread.
    let table = Unmanaged<InstrumentSlotTable>
        .fromOpaque(raw).takeUnretainedValue()
    guard ch >= 0, ch < table.slots.count else { return (nil, .empty) }
    return table.slots[ch]
}

/// Reads `busPluginCounts[b]` under the publication seqlock; `nil` while the
/// tables are mid-publication or after the bounded retries are exhausted.
/// Slot blocks for a validated count are safe to read with plain loads:
/// publication writes slots BEFORE the count, and the release-store of the
/// epoch publishes those writes to any reader that validates the epoch with
/// acquire ordering. Bus slots are also monotonic (written at most once), so
/// a validated generation can never reference freed memory.
@inline(__always)
private func loadBusSlotCount(_ wrapper: RenderBlockWrapper, _ b: Int) -> Int32? {
    for _ in 0..<3 {
        let e0 = wrapper.slotEpoch.load(ordering: .acquiring)
        if e0 & 1 == 0 {
            let count = wrapper.busPluginCounts[b]
            if wrapper.slotEpoch.load(ordering: .acquiring) == e0 {
                return count
            }
        }
    }
    return nil
}

/// Drains the hosted-instrument MIDI staging rings once per render block into
/// the wrapper's pre-allocated `AURenderEvent` pool and links the events into
/// one time-ordered chain PER TRACKER CHANNEL in `wrapper.hostedMidiHeads`
/// (CoreAudio IO thread only — the rings' single consumer). A music-device
/// slot receives only its own channel's chain (D-83/D-85): with two or more
/// hosted instruments, a pattern note must fire its own channel's device
/// alone. Physical-MIDI events (trackerChannel -1) are staged once per
/// music-device channel so every hosted instrument hears the keyboard.
///
/// RT safety: pops are lock-free SPSC against the producers' pushes; the pool
/// was allocated at wrapper init and is only written here. Each event fires
/// at `baseSampleTime + sampleOffset`, clamped into this block — the live
/// mirror stages offset 0 (its delivery thread has no sub-block clock), while
/// the D-35 sequencer feed stages the sub-chunk offset the tick sequencer
/// dispatched the note at, so hosted instruments land pattern notes at the
/// same intra-block sample the internal voices trigger at. Events beyond
/// `midiEventPoolCapacity` are dropped for this block (same overflow policy
/// as the engine's eventBuffer); nothing staged leaves every head nil, so
/// the call site passes nil — identical to the old behaviour.
@inline(__always)
private func drainHostedMIDIEvents(
    _ wrapper: RenderBlockWrapper,
    baseSampleTime: Int64,
    blockFrames: Int
) {
    // D-83/D-85: rebuild the per-channel heads every block, even when nothing
    // is staged — a stale chain from the previous block would hand a device
    // events already consumed there.
    for ch in 0..<kMaxChannels { wrapper.hostedMidiHeads[ch] = nil }
    // Channels whose published slot is a music device: sequencer events go to
    // their own channel's chain only (a note addressed to channel A's device
    // must not fire channel B's device too); physical-MIDI events carry no
    // tracker channel and are staged once per device channel.
    var deviceCount = 0
    for ch in 0..<kMaxChannels where loadInstrumentSlot(wrapper, ch).kind == .musicDevice {
        wrapper.hostedDeviceChannels[deviceCount] = Int32(ch)
        deviceCount += 1
    }
    wrapper.hostedDeviceChannelCount = deviceCount
    var n = 0
    // Two SPSC staging rings, one consumer: the CoreMIDI mirror ring
    // (producer = the mirror's CoreMIDI client thread) and the engine's
    // sequencer/UI ring (producer = the render thread, D-35). Draining both
    // here keeps every producer single and the SPSC discipline intact.
    n = stageHostedMIDIRing(wrapper, wrapper.hostedMidiRing, n,
                            baseSampleTime: baseSampleTime, blockFrames: blockFrames)
    if let engineRing = wrapper.engineHostedMIDI {
        n = stageHostedMIDIRing(wrapper, engineRing, n,
                                baseSampleTime: baseSampleTime, blockFrames: blockFrames)
    }
    guard n > 0 else { return }
    // CoreAudio expects a render event chain in ascending time order; the
    // ring delivers in push order, which the sequencer feed cannot guarantee
    // across producers' staged offsets. Stable insertion sort on
    // eventSampleTime — ≤ midiEventPoolCapacity elements, no allocation.
    // Each tag moves in lockstep with its event.
    for i in 1..<n {
        let key = wrapper.midiEventPool[i]
        let keyTag = wrapper.hostedEventChannelTags[i]
        var j = i - 1
        while j >= 0 && wrapper.midiEventPool[j].MIDI.eventSampleTime > key.MIDI.eventSampleTime {
            wrapper.midiEventPool[j + 1] = wrapper.midiEventPool[j]
            wrapper.hostedEventChannelTags[j + 1] = wrapper.hostedEventChannelTags[j]
            j -= 1
        }
        wrapper.midiEventPool[j + 1] = key
        wrapper.hostedEventChannelTags[j + 1] = keyTag
    }
    // Link one chain per tracker channel. Walking the sorted pool backwards
    // and prepending yields ascending time order within each chain.
    for i in stride(from: n - 1, through: 0, by: -1) {
        let tag = Int(wrapper.hostedEventChannelTags[i])
        guard tag >= 0, tag < kMaxChannels else { continue }
        wrapper.midiEventPool[i].MIDI.next = wrapper.hostedMidiHeads[tag]
        wrapper.hostedMidiHeads[tag] = wrapper.midiEventPool + i
    }
}

/// Stages one ring's pending events into the shared pool starting at index
/// `n`; returns the new count. IO thread only — the single consumer of both
/// staging rings.
@inline(__always)
private func stageHostedMIDIRing(
    _ wrapper: RenderBlockWrapper,
    _ ring: AtomicRingBuffer<HostedMIDIEvent>,
    _ start: Int,
    baseSampleTime: Int64,
    blockFrames: Int
) -> Int {
    var n = start
    while n < RenderBlockWrapper.midiEventPoolCapacity,
          let ev = ring.pop() {
        if ev.trackerChannel >= 0, ev.trackerChannel < Int32(kMaxChannels) {
            n = stageHostedMIDIEvent(wrapper, n, ev, tag: ev.trackerChannel,
                                     baseSampleTime: baseSampleTime, blockFrames: blockFrames)
        } else if ev.trackerChannel < 0 {
            // Physical input: no tracker channel — one pool copy per
            // music-device channel, so every hosted instrument hears the
            // keyboard (the pre-partition behaviour). A pool overflow may
            // drop the copy for some devices only; same drop policy as the
            // single-chain path.
            var d = 0
            while d < wrapper.hostedDeviceChannelCount,
                  n < RenderBlockWrapper.midiEventPoolCapacity {
                n = stageHostedMIDIEvent(wrapper, n, ev,
                                         tag: wrapper.hostedDeviceChannels[d],
                                         baseSampleTime: baseSampleTime, blockFrames: blockFrames)
                d += 1
            }
        }
        // trackerChannel >= kMaxChannels cannot be routed — drop the event.
    }
    return n
}

/// Writes one staged copy of `ev` into pool slot `n`, tagged with `tag`.
/// Returns `n + 1`. IO thread only.
@inline(__always)
private func stageHostedMIDIEvent(
    _ wrapper: RenderBlockWrapper,
    _ n: Int,
    _ ev: HostedMIDIEvent,
    tag: Int32,
    baseSampleTime: Int64,
    blockFrames: Int
) -> Int {
    // In-place writes through the pointer: no whole-union copy per event.
    let slot = wrapper.midiEventPool + n
    slot.pointee.MIDI.next = nil
    let offset = max(0, min(Int(ev.sampleOffset), max(0, blockFrames - 1)))
    slot.pointee.MIDI.eventSampleTime = baseSampleTime + Int64(offset)
    slot.pointee.MIDI.eventType = .MIDI
    slot.pointee.MIDI.reserved = 0
    slot.pointee.MIDI.length = 3
    slot.pointee.MIDI.cable = 0
    slot.pointee.MIDI.data.0 = ev.status
    slot.pointee.MIDI.data.1 = ev.d1
    slot.pointee.MIDI.data.2 = ev.d2
    wrapper.hostedEventChannelTags[n] = tag
    return n + 1
}

/// Delays `frames` samples of one stereo stage through its PDC ring in place
/// (CoreAudio IO thread only): the ring's write index is stage-confined
/// state, so a plain buffer swap per sample carries the delay across blocks
/// exactly like the engine's per-channel PDC rings. `delay` of 0 (or a
/// non-finite guard) is a no-op.
@inline(__always)
private func applyPDCDelay(
    _ wrapper: RenderBlockWrapper,
    stage: Int,
    _ l: UnsafeMutablePointer<Float>,
    _ r: UnsafeMutablePointer<Float>,
    frames: Int,
    delay: Int32
) {
    guard delay > 0 else { return }
    let cap = RenderBlockWrapper.pdcRingFrames
    let baseL = wrapper.pdcRingsL + stage * cap
    let baseR = wrapper.pdcRingsR + stage * cap
    var idx = Int(wrapper.pdcRingIndices[stage])
    let d = Int(delay)
    for i in 0..<frames {
        let inL = l[i], inR = r[i]
        baseL[idx] = inL
        baseR[idx] = inR
        let rIdx = (idx - d + cap) % cap
        l[i] = baseL[rIdx]
        r[i] = baseR[rIdx]
        idx = (idx + 1) % cap
    }
    wrapper.pdcRingIndices[stage] = Int32(idx)
}

/// Master safety limiter — the same soft-knee gain algorithm the legacy
/// in-block path used (1 ms attack / 100 ms release approximation, gain
/// reduction only above full scale), applied AFTER the master chain
/// (EQ → widen → reverb) so the final output is what gets bounded.
/// Uses the wrapper's own `hostLimiterGain` state, separate from the
/// engine's `res.limiterGain`, so the pre-effect and post-effect stages do
/// not couple. RT-safe: no allocation, no locks.
@inline(__always)
private func applyMasterSafetyLimiter(
    _ l: UnsafeMutablePointer<Float>,
    _ r: UnsafeMutablePointer<Float>,
    frames: Int,
    _ wrapper: RenderBlockWrapper
) {
    let release: Float = 0.9999 // Slow release
    let attack:  Float = 0.1    // Fast attack
    var gain = wrapper.hostLimiterGain
    for i in 0..<frames {
        let peak = max(abs(l[i]), abs(r[i]))
        let targetGain: Float = peak > 1.0 ? 1.0 / peak : 1.0
        if targetGain < gain {
            gain += (targetGain - gain) * attack
        } else {
            gain += (targetGain - gain) * (1.0 - release)
        }
        l[i] *= gain
        r[i] *= gain
    }
    wrapper.hostLimiterGain = gain
}

private func coreAudioRenderCallback(
    inRefCon:       UnsafeMutableRawPointer,
    ioActionFlags:  UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp:    UnsafePointer<AudioTimeStamp>,
    inBusNumber:    UInt32,
    inNumberFrames: UInt32,
    ioData:         UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let wrapper = Unmanaged<RenderBlockWrapper>.fromOpaque(inRefCon).takeUnretainedValue()
    guard let ioData else { return noErr }

    // 0. Export-isolation gate. While an offline export owns the shared
    //    RenderResources (see AudioHost.suspendLiveRenderForExport), the live
    //    path renders silence instead of touching them.
    if wrapper.suspendGate.load(ordering: .acquiring) != 0 {
        let silenced = UnsafeMutableAudioBufferListPointer(ioData)
        for i in 0..<silenced.count {
            if let m = silenced[i].mData { memset(m, 0, Int(silenced[i].mDataByteSize)) }
        }
        return noErr
    }

    // 1. Tracker engine (now via AudioRenderNode — lock-free snapshot, Float-only pipeline)
    _ = wrapper.engineBlock(ioActionFlags, inTimeStamp, inNumberFrames, 0, ioData, nil, nil)

    let bufList = UnsafeMutableAudioBufferListPointer(ioData)
    guard bufList.count >= 2,
          let masterL = bufList[0].mData?.assumingMemoryBound(to: Float.self),
          let masterR = bufList[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }

    let res = wrapper.renderResources
    // maxFrames consumer-side clamp — last line of defense. The engine render
    // block sub-chunks (rtcore contract), but every buffer THIS wrapper
    // touches — instrument scratch, bus buffers, the AudioBufferLists handed
    // to plugins — is sized res.maxFrames, and the frameCount argument is
    // what a plugin trusts when writing its mData. Clamp once and use the
    // clamped count everywhere below, INCLUDING the frameCount passed to
    // render blocks, so nothing can index past a maxFrames-sized buffer even
    // if the IO proc ever asks for more. (ioData itself is sized by the
    // output unit for inNumberFrames, so touching only the first `frames`
    // frames of it is always in bounds.)
    let frames = min(Int(inNumberFrames), res.maxFrames)
    let byteSize = UInt32(frames * MemoryLayout<Float>.size)

    // 2. Hosted instrument slots.
    //    This wrapper runs POST-sum: the engine block has already mixed every
    //    channel into the master by the time it returns, so per-channel AUv3
    //    INSERT effects cannot be applied here (the old code cascaded every
    //    channel's chain over the full mix N times — that defect is removed;
    //    see the RenderBlockWrapper header for the AudioRenderNode pre-sum
    //    contract that will consume the installed chains). Instrument slots
    //    are routed per their published kind:
    //      • musicDevice      — a SOURCE: renders into its own stereo scratch,
    //        which is then summed into the master THROUGH the channel's
    //        fader/pan/send state (res.channelVolumes/channelPans/sendAmounts
    //        for the owning channel), so the instrument tracks its channel
    //        fader, mute and aux sends instead of bypassing them into the
    //        master. A music device WRITES its output buffer, so the old
    //        behaviour of handing it ioData would have overwritten the
    //        entire mix.
    //      • inPlaceProcessor — VST3/CLAP slots process in place; running
    //        them on the master is an honest master-insert placement.
    //    MIDI: the staging rings are drained ONCE per block into the event
    //    pool, partitioned into one chain per tracker channel, and each
    //    music-device slot receives its OWN channel's chain as `renderEvents`
    //    (nil when nothing was staged for it — the pre-D-35 behaviour), so a
    //    note never fires a second channel's device (D-83/D-85).
    drainHostedMIDIEvents(
        wrapper, baseSampleTime: Int64(inTimeStamp.pointee.mSampleTime.rounded()),
        blockFrames: frames)
    // D-36 master stage parity: masterBusGain is the exact factor the engine
    // applies to the channel sum (masterVolume × 0.5, AudioRenderNode render
    // block). The hosted-instrument dry sum and the bus returns below are
    // summed POST-master, so they apply the factor themselves instead of
    // bypassing masterVolume (see the bus-sum note in step 3).
    let masterBusGain = Float(wrapper.statePtr.pointee.masterVolume) * 0.5
    for ch in 0..<kMaxChannels {
        let slot = loadInstrumentSlot(wrapper, ch)
        guard let instBlock = slot.block else { continue }
        switch slot.kind {
        case .musicDevice:
            vDSP_vclr(wrapper.instrumentScratchL, 1, vDSP_Length(frames))
            vDSP_vclr(wrapper.instrumentScratchR, 1, vDSP_Length(frames))
            let abl = wrapper.instrumentBufferList
            abl[0].mDataByteSize = byteSize
            abl[1].mDataByteSize = byteSize
            _ = instBlock(ioActionFlags, inTimeStamp, UInt32(frames), 0,
                          abl.unsafeMutablePointer, wrapper.hostedMidiHeads[ch], nil)
            // Per-channel routing: the engine scales native voices by
            // channelVolumes (which Timeline folds mute into — muted channels
            // read 0) and voices pan linearly (gainL = vol·(1-pan),
            // gainR = vol·pan, SynthVoice convention). The hosted instrument
            // joins the same mix stage, plus the channel's aux sends so bus
            // effects hear it too. The aux sends stay unmastered here — the
            // bus-return sum in step 3 applies masterBusGain to them.
            var vol = res.channelVolumes[ch]
            // V27-0: engine-side mute/solo mask — the same gate the engine's
            // four mix paths apply AFTER the volume read (AudioRenderNode).
            // Timeline folds mute into the periodic channelVolumes zero-write,
            // but a ch.<N>.volume automation lane rewrites that volume at the
            // next row boundary, so the mask is what keeps a muted (or
            // soloed-out) hosted channel silent within the same row. Zeroing
            // vol here also silences the aux sends below (sendGain = vol·amt).
            if !wrapper.statePtr.pointee.isChannelAudible(ch) { vol = 0 }
            let pan = max(0, min(1, res.channelPans[ch]))
            // The dry sum lands POST-master, so it passes through the same
            // master stage the bus returns use below: scale by masterBusGain,
            // and when the in-block limiter is off tanh-clip the contribution
            // (volume BEFORE the nonlinearity, matching the offline clip
            // order) — otherwise the instrument bypasses masterVolume and is
            // completely unbounded with the limiter off (the wrapper's
            // post-effect limiter at step 5 only runs when the flag is set).
            if wrapper.statePtr.pointee.isMasterLimiterEnabled == 0 {
                // Same per-channel gain as the limiter-on branch below —
                // volume and pan must apply even when the master limiter is
                // off (a muted channel must stay muted), and the gain goes
                // BEFORE the tanh so the clip order matches the offline
                // path (volume into the nonlinearity, not out of it).
                var gainL = vol * (1.0 - pan) * masterBusGain
                var gainR = vol * pan * masterBusGain
                vDSP_vsmul(wrapper.instrumentScratchL, 1, &gainL, wrapper.instrumentScratchL, 1, vDSP_Length(frames))
                vDSP_vsmul(wrapper.instrumentScratchR, 1, &gainR, wrapper.instrumentScratchR, 1, vDSP_Length(frames))
                for i in 0..<frames {
                    wrapper.instrumentScratchL[i] = tanhf(wrapper.instrumentScratchL[i])
                    wrapper.instrumentScratchR[i] = tanhf(wrapper.instrumentScratchR[i])
                }
                var unity: Float = 1.0
                vDSP_vsma(wrapper.instrumentScratchL, 1, &unity, masterL, 1, masterL, 1, vDSP_Length(frames))
                vDSP_vsma(wrapper.instrumentScratchR, 1, &unity, masterR, 1, masterR, 1, vDSP_Length(frames))
            } else {
                var gainL = vol * (1.0 - pan) * masterBusGain
                var gainR = vol * pan * masterBusGain
                vDSP_vsma(wrapper.instrumentScratchL, 1, &gainL, masterL, 1, masterL, 1, vDSP_Length(frames))
                vDSP_vsma(wrapper.instrumentScratchR, 1, &gainR, masterR, 1, masterR, 1, vDSP_Length(frames))
            }
            for b in 0..<kAuxBusCount {
                let sendAmt = res.sendAmounts[ch * kAuxBusCount + b]
                if sendAmt > 0 {
                    var sendGain = vol * sendAmt
                    vDSP_vsma(wrapper.instrumentScratchL, 1, &sendGain, res.busL[b], 1, res.busL[b], 1, vDSP_Length(frames))
                    vDSP_vsma(wrapper.instrumentScratchR, 1, &sendGain, res.busR[b], 1, res.busR[b], 1, vDSP_Length(frames))
                }
            }
        case .inPlaceProcessor:
            _ = instBlock(ioActionFlags, inTimeStamp, UInt32(frames), 0, ioData, nil, nil)
        case .empty:
            break
        }
    }

    // 3. Per-bus AUv3 insert chains + sum buses into master.
    //
    // Engine block left res.busL/busR populated but did NOT sum them into sumL/sumR.
    // Here we (a) run each bus's insert chain in place on its bus buffer, then
    // (b) sum the processed bus buffer into the master ioData scaled by
    // busVolumes[b] × the engine's master-volume factor (see the D-36 note at
    // the sum below). Counts are read under the publication seqlock; on
    // contention the chain is skipped for this block — the unprocessed bus is
    // still summed.
    //
    // D-82 bus-insert PDC: a bus insert with latency L returns its wet signal
    // L samples after the dry mix. Before the buses are summed, the whole dry
    // mix (engine sum + hosted-instrument sources, both already in the master
    // ioData) is delayed by the maximum bus latency, and each bus's return is
    // delayed by the residual (max − its own latency), so every wet return
    // lands exactly in line with the dry mix it belongs to. Zero published
    // latency skips both stages — the rings only advance when compensation is
    // active, so the common no-plugin case pays nothing.
    let masterPDC = wrapper.masterPDCSamples
    if masterPDC > 0 {
        applyPDCDelay(wrapper, stage: 0, masterL, masterR, frames: frames, delay: masterPDC)
    }
    for b in 0..<kAuxBusCount {
        if let count = loadBusSlotCount(wrapper, b), count > 0 {
            let abl = wrapper.busBufferLists[b]
            abl[0].mDataByteSize = byteSize
            abl[1].mDataByteSize = byteSize
            for p in 0..<Int(count) {
                if let block = wrapper.busInsertBlocks[b * 4 + p] {
                    _ = block(ioActionFlags, inTimeStamp, UInt32(frames), 0,
                              abl.unsafeMutablePointer, nil, nil)
                }
            }
        }
        if masterPDC > 0 {
            // Residual delay for this bus's return (master max − its own
            // insert latency, published from the load path). Applied to the
            // (possibly-processed) bus buffer in place, before the sum below.
            applyPDCDelay(wrapper, stage: 1 + b, res.busL[b], res.busR[b],
                          frames: frames, delay: wrapper.busPDCSamples[b])
        }
        // Sum (possibly-processed) bus into master — through the SAME master
        // stage the offline paths use (D-36). Offline sums the bus returns
        // into the channel sum BEFORE the master volume scaling and the
        // limiter / tanh soft-clip stage; live used to add raw bus audio
        // after all of that, so bus returns ignored masterVolume entirely and
        // were unbounded when the limiter was off. `masterBusGain` is the
        // exact factor the engine applies to the channel sum (masterVolume ×
        // 0.5, AudioRenderNode render block), and when the in-block limiter
        // flag is 0 the offline path tanh-clips the COMBINED sum — live
        // applies that clip to the bus returns here because the engine has
        // already clipped the channel sum by the time the wrapper runs. The
        // residual difference (offline clips sum+buses jointly, live clips
        // each stage separately) is inherent to the wrapper running post-sum
        // and disappears when the engine-side pre-sum hook consumes the
        // buses (see the RenderBlockWrapper header). masterBusGain is
        // computed once above the instrument loop (step 2).
        var bvol = res.busVolumes[b] * masterBusGain
        if bvol > 0 {
            if wrapper.statePtr.pointee.isMasterLimiterEnabled == 0 {
                // Limiter off → soft-clip stage: scale the bus by its full
                // return gain, tanh it (matching the offline clip order —
                // volume BEFORE the nonlinearity), and sum at unity.
                vDSP_vsmul(res.busL[b], 1, &bvol, res.busL[b], 1, vDSP_Length(frames))
                vDSP_vsmul(res.busR[b], 1, &bvol, res.busR[b], 1, vDSP_Length(frames))
                for i in 0..<frames {
                    res.busL[b][i] = tanhf(res.busL[b][i])
                    res.busR[b][i] = tanhf(res.busR[b][i])
                }
                var unity: Float = 1.0
                vDSP_vsma(res.busL[b], 1, &unity, masterL, 1, masterL, 1, vDSP_Length(frames))
                vDSP_vsma(res.busR[b], 1, &unity, masterR, 1, masterR, 1, vDSP_Length(frames))
            } else {
                vDSP_vsma(res.busL[b], 1, &bvol, masterL, 1, masterL, 1, vDSP_Length(frames))
                vDSP_vsma(res.busR[b], 1, &bvol, masterR, 1, masterR, 1, vDSP_Length(frames))
            }
        }
    }

    // 4. Master chain — documented order: EQ → widen → reverb → limiter.
    //    EQ first (clean tonal shaping before any spatial / reverb
    //    processing), then stereo widening, then reverb tail.
    if wrapper.statePtr.pointee.isMasterEQEnabled != 0, let eq = wrapper.masterEQBlock {
        _ = eq(ioActionFlags, inTimeStamp, UInt32(frames), 0, ioData, nil, nil)
    }
    if wrapper.statePtr.pointee.isStereoWideEnabled != 0, let sw = wrapper.stereoWideBlock {
        _ = sw(ioActionFlags, inTimeStamp, UInt32(frames), 0, ioData, nil, nil)
    }
    if wrapper.statePtr.pointee.isReverbEnabled != 0, let rv = wrapper.reverbBlock {
        _ = rv(ioActionFlags, inTimeStamp, UInt32(frames), 0, ioData, nil, nil)
    }

    // 5. Master safety limiter — moved AFTER the internal-DSP effects.
    //    Ordering rationale: AudioRenderNode.renderBlock still applies its
    //    in-block safety limiter (or, when the user disables it, the tanh
    //    soft-clip fallback) BEFORE this wrapper runs. That stage cannot be
    //    removed from the host side (EngineSharedState has no "defer to
    //    host" mode — flagged to rtcore as future work), so it stays as a
    //    pre-effect safety stage. What this stage fixes is the order defect:
    //    the pre-effect limiter used to be the ONLY limiter, so reverb /
    //    widen / EQ output was never bounded afterwards and reverb tails got
    //    clipped or left over full scale. Re-applying the identical soft-knee
    //    gain algorithm after the effects makes the documented order
    //    (EQ → widen → reverb → limiter) what the listener actually hears.
    //    A TruePeakLimiter AUv3 is deliberately NOT stacked here: that would
    //    chain two limiters (plus the engine's tanh soft-clip when the
    //    limiter is toggled off) over the same signal.
    if wrapper.statePtr.pointee.isMasterLimiterEnabled != 0 {
        applyMasterSafetyLimiter(masterL, masterR, frames: frames, wrapper)
    }
    return noErr
}

// MARK: - AudioHost

/// Thrown when a second export pass is started while one is already driving
/// the shared RenderResources (see `AudioHost.exportInProgress`).
enum AudioHostExportError: Error, LocalizedError {
    case alreadyInProgress
    var errorDescription: String? {
        "Another export is already in progress — wait for it to finish before starting a new one."
    }
}

/// Plugin-load failures (distinct from export reentrancy). Scripting feeds
/// unclamped channel and bus numbers into the load paths — `loadPlugin` /
/// `loadBusPlugin` throw instead of touching out-of-bounds slot tables.
enum AudioHostPluginError: Error, LocalizedError {
    case channelOutOfRange(Int)
    case busOutOfRange(Int)
    var errorDescription: String? {
        switch self {
        case .channelOutOfRange(let ch): "Plugin channel \(ch) is out of range (0–\(kMaxChannels - 1))."
        case .busOutOfRange(let bus): "Aux bus \(bus) is out of range (0–\(kAuxBusCount - 1))."
        }
    }
}

@MainActor
public final class AudioHost {
    public var trackerAU: AudioEngine?
    public var renderNode: AudioRenderNode?           // owns the render block & snapshot
    public var spatialManager: SpatialManager         // initialized at setup() with project SR

    private var avEngine: AVAudioEngine?             // used only for input tap (recording)
    private var renderBlockWrapper: RenderBlockWrapper?
    nonisolated(unsafe) private var outputUnit: AudioUnit?
    private var midiManager: MIDI2Manager?
    // Hosted-instrument MIDI mirror (D-35): a second CoreMIDI client + input
    // port tapping the same hardware sources MIDI2Manager listens to, feeding
    // the render wrapper's staging ring so hosted AUv3 instruments receive
    // live MIDI. A mirror is required because the engine's eventBuffer is a
    // single-consumer ring whose ONLY legal consumer is the render thread —
    // the wrapper cannot tap it without stealing events from the engine's
    // own voices.
    private var hostedMidiClient: MIDIClientRef = 0
    private var hostedMidiInPort: MIDIPortRef = 0
    // Keep plugin AU instances alive for the lifetime of AudioHost.
    // Their internalRenderBlocks are stored in RenderBlockWrapper; releasing the AU while
    // the block is registered with CoreAudio causes a null-function-pointer crash on the
    // audio IO thread (AUInternalRenderBlock retains the block object but the underlying
    // AudioUnit C struct is freed when the AUAudioUnit Swift wrapper deallocates).
    private var stereoWideAU: AUAudioUnit?
    private var reverbAU: AUAudioUnit?
    private var masterEQAU: LinearPhaseEQ?
    // Keep AUv3 insert plugins alive. Key is "channelIndex_pluginIndex" or similar.
    private var insertPlugins: [String: AUAudioUnit] = [:]
    /// Read-only snapshot of currently-loaded plugin slots, keyed by the same
    /// `<channel>_<slot>` / `<channel>_inst` / `bus<n>_<slot>` IDs that
    /// `loadPlugin` / `loadBusPlugin` write. Used by the SwiftUI rack to
    /// surface a "Show UI" button per loaded plugin.
    public var loadedPluginsSnapshot: [(id: String, au: AUAudioUnit)] {
        insertPlugins.map { ($0.key, $0.value) }
    }
    /// Whether the render path actually consumes each loaded plugin, recorded
    /// at load time and keyed by the same ids as `insertPlugins`. Surfaced by
    /// PluginRackView so a loaded-but-bypassed plugin shows a clear inactive
    /// badge in the UI instead of only an os_log line.
    private var pluginActivationStates: [String: (active: Bool, reason: String)] = [:]
    /// Activation snapshot parallel to `loadedPluginsSnapshot`: for each
    /// loaded plugin id, whether the render path actually processes it and,
    /// when it does not, the user-facing reason why.
    public var loadedPluginsActivationSnapshot: [(id: String, active: Bool, reason: String)] {
        insertPlugins.map { entry in
            let state = pluginActivationStates[entry.key]
            return (entry.key, state?.active ?? false,
                    state?.reason ?? "not wired into the render path")
        }
    }
    /// Whether per-channel AUv3 insert chains are actually consumed by the
    /// render path. Today the CoreAudio wrapper runs POST-sum and
    /// deliberately bypasses channel insert chains (see the RenderBlockWrapper
    /// header), so an installed-but-unconsumed insert processes nothing.
    /// Flips to `true` when the AudioRenderNode pre-sum insert hook lands
    /// (ToooT_Core contract: `ChannelInsertSnapshot` + `swapChannelInserts`).
    private var channelInsertChainsAreConsumed: Bool { false }
    // Keep VST3 plugins alive. Key is "channelIndex_vst3".
    private var vst3Plugins: [String: VST3Host] = [:]
    // Keep CLAP plugins alive. Key is "channelIndex_clap".
    private var clapPlugins: [String: CLAPPluginInstance] = [:]
    // Replaced VST3/CLAP instances. Loading onto a channel that already has
    // one overwrites the dict entry (and the RT instrument slot); the old
    // instance is parked here so the IO thread can never execute a block
    // whose backing processor was deallocated. Main-actor-only, never
    // drained — bounded by one entry per replacement this session.
    private var retiredVST3Hosts: [VST3Host] = []
    private var retiredCLAPInstances: [CLAPPluginInstance] = []
    /// Replaced AUv3 instances, parked for the same reason as the VST3/CLAP
    /// retire lists above. Loading onto an occupied slot key (`"<ch>_inst"`)
    /// overwrites the `insertPlugins` entry — which releases the old
    /// AUAudioUnit BEFORE `publishInstrumentSlot` publishes the replacement
    /// render block, and a parked `AUInternalRenderBlock` closure alone does
    /// NOT keep the AU's C internals alive (it retains the Obj-C block
    /// object, but the underlying AudioUnit C struct is freed when the
    /// AUAudioUnit Swift wrapper deallocates). Parking the AU itself before
    /// the dict overwrite keeps
    /// the C internals alive while the IO thread may still be executing the
    /// old block. Main-actor-only, never drained — bounded by one entry per
    /// replacement this session, mirroring retiredVST3Hosts/retiredCLAPInstances.
    private var retiredAUv3Hosts: [AUAudioUnit] = []
    public let clapHost = CLAPHostManager()

    /// Per-plugin latency contributions per channel, in samples at the
    /// project sample rate: channel → plugin slot id → that plugin's reported
    /// latency. The published channel latency is RECOMPUTED as the sum of the
    /// current contributions on every load (see `publishChannelLatency`) —
    /// `setChannelLatency` REPLACES the channel's value, so the old
    /// `+=`-and-republish scheme double-counted every time the same channel
    /// got a plugin reloaded onto it (which document restore now does on
    /// every open). Runtime-only (not persisted).
    private var channelLatencyContributions: [Int: [String: Int]] = [:]

    /// D-82: the same contribution scheme for the AUX-BUS insert chains —
    /// bus → plugin slot id → that plugin's reported latency. Recomputed into
    /// the wrapper's per-bus residual + master-max PDC on every load/unload
    /// (see `publishBusLatency`). Runtime-only (not persisted).
    private var busLatencyContributions: [Int: [String: Int]] = [:]

    /// D-85 bookkeeping: slot id → position inside its insert chain, recorded
    /// at load time. The load-time slot ids ("3_5", "bus0_7") are derived
    /// from a session-wide counter, NOT the chain position, so an unload
    /// needs this map to find which chain entry to compact out. Runtime-only.
    private var slotChainIndices: [String: Int] = [:]

    /// Monotonic counter for count-style plugin slot ids. The ids used to be
    /// derived from `insertPlugins.count`, which made an id REUSABLE after an
    /// unload shrank the dict — loading onto an occupied key then silently
    /// replaced a still-wired plugin (D-85). Never decremented.
    private var nextPluginSlotNumber = 0

    /// Per-host identity for the D-90 notification-routing convention: every
    /// open document window owns its own AudioHost, and posters that target
    /// ONE window's host include this token in the notification payload
    /// (observers ignore payloads whose token belongs to another host;
    /// legacy untokenized payloads are treated as broadcasts). Runtime-only.
    public let instanceID = UUID()

    /// Recomputes a channel's total insert latency from the current
    /// contributions and publishes it to the render node's PDC ring.
    private func publishChannelLatency(channel: Int) {
        let total = channelLatencyContributions[channel]?.values.reduce(0, +) ?? 0
        renderNode?.setChannelLatency(channel: channel, samples: Int32(clamping: total))
    }

    /// D-82: recomputes the bus-side PDC from the current per-bus latency
    /// contributions and publishes it into the render wrapper. The wet path
    /// of bus b is delayed by its own insert total L_b; to align every wet
    /// return against the dry mix, the wrapper delays the dry by the MAX
    /// total (master) and each bus return by the residual (max − L_b).
    /// Totals are collected first so each bus's residual and the master max
    /// publish together — the IO thread never sees a residual without its
    /// matching master delay.
    private func publishBusLatency() {
        guard let wrapper = renderBlockWrapper else { return }
        var totals: [Int] = []
        var maxTotal = 0
        for b in 0..<kAuxBusCount {
            let total = busLatencyContributions[b]?.values.reduce(0, +) ?? 0
            totals.append(total)
            maxTotal = max(maxTotal, total)
        }
        for b in 0..<kAuxBusCount {
            wrapper.publishBusPDC(bus: b,
                                  compensationSamples: Int32(maxTotal - totals[b]),
                                  masterSamples: Int32(clamping: maxTotal))
        }
    }

    /// Whether the CoreAudio output unit is currently running (tracked by
    /// start()/stop()). Export isolation restarts only what was running.
    private var outputIsRunning = false

    /// Reentrancy guard for the export passes (`exportAudio` / `exportStems`).
    /// Both drive the SHARED RenderResources through the offline render paths
    /// while the live render is gated off; two overlapping async exports would
    /// interleave at `drainLiveRender` and corrupt each other's output. Policy:
    /// FAIL FAST — the second export throws immediately rather than queueing
    /// (a silently queued export would bounce audio minutes later, long after
    /// the user stopped caring). MainActor-isolated, so the flag is checked
    /// and set synchronously before the first suspension point in each pass.
    private var exportInProgress = false

    /// MainActor-visible read of `exportInProgress` for Timeline.syncEngineToUI:
    /// while an offline pass owns the render-side channel volume/pan/MIDI slabs
    /// (stem soloing writes `engine.channelVolumesPtr` from the detached render
    /// task), the 30 Hz UI sync must not write the same memory under it.
    public var isExportInProgress: Bool { exportInProgress }

    /// Highest pattern index opened in the editor this session. Raised by
    /// Timeline.syncEngineToUI with the pattern currently on screen — the edit
    /// target of every editing surface (grid, DSP dialogs, JIT console) — and
    /// read by `autosave(state:)` to size its events copy: a pattern holding
    /// user edits but referenced by no dispatch path (order list / arrangement
    /// clip / session cell) must still land in the autosave file. Monotonic
    /// for the lifetime of the host; a stale watermark after a document load
    /// only widens the autosave copy, never narrows it.
    public private(set) var autosavePatternWatermark = 0

    /// Raises `autosavePatternWatermark` to `pattern` when it is higher.
    /// Called from Timeline.syncEngineToUI at UI tick rate.
    public func notePatternVisited(_ pattern: Int) {
        if pattern > autosavePatternWatermark { autosavePatternWatermark = pattern }
    }

    /// Project sample rate — pinned at setup time. Driven through to AudioEngine,
    /// SpatialManager, CoreAudio output unit, offline renders, and CLAP instances.
    /// Change before `setup()`; after that it's immutable for the life of this host.
    public var requestedSampleRate: Double = 44100

    public init(sampleRate: Double = 44100) {
        self.requestedSampleRate = sampleRate
        self.spatialManager = SpatialManager(sampleRate: sampleRate)
        // D-83/D-90: load notifications are routed PER WINDOW. Every open
        // document window owns its own AudioHost, and with `object: nil`
        // observers every host answered every post — two windows loaded each
        // other's plugins. The routing convention: a poster that targets one
        // window's host appends that host's `instanceID` to the payload
        // tuple; observers drop payloads carrying a foreign token. Legacy
        // 2-tuple payloads (tests, scripts, pre-convention posters) are
        // treated as broadcasts and handled by every host, as before.
        // Errors are logged, not swallowed: the user-visible outcome is the
        // PluginLoadResult announcement inside the load functions.
        NotificationCenter.default.addObserver(forName: NSNotification.Name("LoadExternalPlugin"), object: nil, queue: .main) { [weak self] note in
            guard let self = self else { return }
            let routed = note.object as? (AudioComponentDescription, Int, UUID)
            let legacy = note.object as? (AudioComponentDescription, Int)
            guard (routed.map { $0.2 == self.instanceID } ?? false)
                  || (routed == nil && legacy != nil) else { return }
            guard let component = routed?.0 ?? legacy?.0,
                  let channel = routed?.1 ?? legacy?.1 else { return }
            Task { @MainActor in
                do {
                    _ = try await self.loadPlugin(component: component, for: channel)
                } catch {
                    hostLog.error("LoadExternalPlugin: \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        NotificationCenter.default.addObserver(forName: NSNotification.Name("LoadVST3Plugin"), object: nil, queue: .main) { [weak self] note in
            guard let self = self else { return }
            let routed = note.object as? (String, Int, UUID)
            let legacy = note.object as? (String, Int)
            guard (routed.map { $0.2 == self.instanceID } ?? false)
                  || (routed == nil && legacy != nil) else { return }
            guard let path = routed?.0 ?? legacy?.0,
                  let channel = routed?.1 ?? legacy?.1 else { return }
            Task { @MainActor in
                self.loadVST3Plugin(path: path, for: channel)
            }
        }

        NotificationCenter.default.addObserver(forName: NSNotification.Name("LoadCLAPPlugin"), object: nil, queue: .main) { [weak self] note in
            guard let self = self else { return }
            let routed = note.object as? (CLAPPluginInfo, Int, UUID)
            let legacy = note.object as? (CLAPPluginInfo, Int)
            guard (routed.map { $0.2 == self.instanceID } ?? false)
                  || (routed == nil && legacy != nil) else { return }
            guard let info = routed?.0 ?? legacy?.0,
                  let channel = routed?.1 ?? legacy?.1 else { return }
            Task { @MainActor in
                self.loadCLAPPlugin(info: info, for: channel)
            }
        }
    }

    // MARK: Setup

    /// Cold-launch instrumentation. Wrap expensive setup phases in os_signpost
    /// intervals so Instruments.app shows where launch time goes. Target: <3 s
    /// cold start. The signpost log category is "ColdLaunch" under subsystem
    /// com.apple.ProjectToooT — filter Instruments by that.
    private static let launchLog = OSLog(
        subsystem: "com.apple.ProjectToooT", category: "ColdLaunch")

    /// Wall-clock breakdown of `AudioHost.setup()` phases. Populated on every
    /// successful setup; exposed via `lastSetupTimings`. Used by the
    /// LaunchProfile CLI to track regressions in cold-launch time.
    public struct SetupTimings: Sendable {
        public var engineBoot:     TimeInterval
        public var internalDSPBoot: TimeInterval
        public var outputUnitBoot:  TimeInterval
        public var total:           TimeInterval
        public init(engineBoot: TimeInterval = 0, internalDSPBoot: TimeInterval = 0,
                    outputUnitBoot: TimeInterval = 0, total: TimeInterval = 0) {
            self.engineBoot = engineBoot
            self.internalDSPBoot = internalDSPBoot
            self.outputUnitBoot = outputUnitBoot
            self.total = total
        }
    }
    public private(set) var lastSetupTimings: SetupTimings = SetupTimings()

    public func setup() async throws {
        let setupSignpostID = OSSignpostID(log: Self.launchLog)
        os_signpost(.begin, log: Self.launchLog, name: "AudioHost.setup", signpostID: setupSignpostID)
        defer { os_signpost(.end, log: Self.launchLog, name: "AudioHost.setup", signpostID: setupSignpostID) }
        let totalStart = CFAbsoluteTimeGetCurrent()

        // Phase 1: AUv3 subclass registration + engine instantiation.
        let auBootID = OSSignpostID(log: Self.launchLog)
        os_signpost(.begin, log: Self.launchLog, name: "EngineBoot", signpostID: auBootID)
        let engineBootStart = CFAbsoluteTimeGetCurrent()
        let cd = AudioComponentDescription(
            componentType: kAudioUnitType_Generator,
            componentSubType: 0x5054524B,
            componentManufacturer: 0x4D414444,
            componentFlags: 0, componentFlagsMask: 0)
        AUAudioUnit.registerSubclass(AudioEngine.self, as: cd, name: "PROJECT ToooT", version: 1)
        let au = try AudioEngine(componentDescription: cd, options: [], sampleRate: requestedSampleRate)
        self.trackerAU = au
        try au.allocateRenderResources()
        os_signpost(.end, log: Self.launchLog, name: "EngineBoot", signpostID: auBootID)
        lastSetupTimings.engineBoot = CFAbsoluteTimeGetCurrent() - engineBootStart

        // Phase 2: Internal DSP effects (stereo wide + reverb). Stored in
        // stereoWideAU/reverbAU so they remain alive for the full lifetime of
        // AudioHost — their internalRenderBlocks are held by RenderBlockWrapper
        // and called on the CoreAudio IO thread. Releasing the AU while the
        // block is registered causes a null-function-pointer crash (the block
        // retains the Obj-C block object, but the AudioUnit C internals are
        // freed when the AUAudioUnit Swift wrapper is released).
        let dspID = OSSignpostID(log: Self.launchLog)
        os_signpost(.begin, log: Self.launchLog, name: "InternalDSPBoot", signpostID: dspID)
        let dspBootStart = CFAbsoluteTimeGetCurrent()
        // D-78: an allocation failure must leave the slot EMPTY, not host a
        // non-rendering unit whose internalRenderBlock was captured anyway.
        // Each unit is retained only when its render resources allocated; the
        // block handed to the wrapper is captured from the same success
        // check, so a failed stage renders nothing instead of hosting an AU
        // that can never process.
        var stereoWideBlock: AUInternalRenderBlock?
        let sw = try? StereoWidePlugin(componentDescription: cd, options: [])
        if let sw {
            do {
                try sw.allocateRenderResources()
                stereoWideBlock = sw.internalRenderBlock
                self.stereoWideAU = sw
            } catch {
                hostLog.error("StereoWidePlugin allocation failed — master widen stage disabled: \(error.localizedDescription)")
            }
        }
        var reverbBlock: AUInternalRenderBlock?
        let rv = try? ReverbPlugin(componentDescription: cd, options: [])
        if let rv {
            do {
                // Host contract (ReverbPlugin header): the delay tunings scale with
                // the engine rate; without this the rate-dependent rebuild never fires.
                rv.renderSampleRate = au.sampleRate
                try rv.allocateRenderResources()
                reverbBlock = rv.internalRenderBlock
                self.reverbAU = rv
            } catch {
                hostLog.error("ReverbPlugin allocation failed — master reverb stage disabled: \(error.localizedDescription)")
            }
        }
        var masterEQBlock: AUInternalRenderBlock?
        let eq = try? LinearPhaseEQ(componentDescription: cd, options: [])
        if let eq {
            do {
                // Host contract (LinearPhaseEQ header): the kernel is designed at the
                // engine rate. MultibandCompressor / TruePeakLimiter also carry
                // `renderSampleRate`, but the host installs neither today — the only
                // instantiations live in the UAT runner, which pins 44.1 kHz itself.
                eq.renderSampleRate = au.sampleRate
                try eq.allocateRenderResources()
                masterEQBlock = eq.internalRenderBlock
                self.masterEQAU = eq
            } catch {
                hostLog.error("LinearPhaseEQ allocation failed — master EQ stage disabled: \(error.localizedDescription)")
            }
        }
        os_signpost(.end, log: Self.launchLog, name: "InternalDSPBoot", signpostID: dspID)
        lastSetupTimings.internalDSPBoot = CFAbsoluteTimeGetCurrent() - dspBootStart

        // AudioRenderNode — the Swift 6 mixing core. We use the instance
        // already created by AudioEngine to ensure Timeline sync and the audio
        // thread use the same memory slabs.
        let node = au.renderNode
        self.renderNode = node

        node.midiOut = { [weak au] note, vel, ch in
            au?.midiManager?(note, vel, ch)
        }
        node.spatialPush = { [weak spatialManager] ch, buf, frames in
            spatialManager?.pushAudio(channel: ch, buffer: buf, frames: frames)
        }

        // Phase 3: CoreAudio output unit.
        let outID = OSSignpostID(log: Self.launchLog)
        os_signpost(.begin, log: Self.launchLog, name: "OutputUnitBoot", signpostID: outID)
        let outputBootStart = CFAbsoluteTimeGetCurrent()
        var outDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_DefaultOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let outComp = AudioComponentFindNext(nil, &outDesc) else {
            hostLog.error("AudioHost.setup: no default output AudioComponent found — audio will be silent")
            os_signpost(.end, log: Self.launchLog, name: "OutputUnitBoot", signpostID: outID)
            return
        }
        var outU: AudioUnit?
        let newErr = AudioComponentInstanceNew(outComp, &outU)
        guard let outputUnit = outU, newErr == noErr else {
            hostLog.error("AudioHost.setup: AudioComponentInstanceNew failed (status \(newErr)) — audio will be silent")
            os_signpost(.end, log: Self.launchLog, name: "OutputUnitBoot", signpostID: outID)
            return
        }
        self.outputUnit = outputUnit

        let wrapper = RenderBlockWrapper(
            engineBlock:     node.renderBlock,
            stereoWideBlock: stereoWideBlock,
            reverbBlock:     reverbBlock,
            masterEQBlock:   masterEQBlock,
            statePtr:        au.sharedStatePtr,
            renderResources: node.resources)
        self.renderBlockWrapper = wrapper

        // D-35: hand the wrapper the engine's hosted-note ring. The engine
        // block (coreAudioRenderCallback step 1) stages sequencer/UI notes for
        // hosted-instrument channels during its own render, and step 2 drains
        // this ring TOGETHER WITH the CoreMIDI mirror's ring later in the SAME
        // callback cycle — so a hosted note is staged and consumed in one
        // block, with the engine-computed intra-block offset preserved. (Two
        // rings because the staging buffers are SPSC: the mirror's producer is
        // its CoreMIDI client thread, the engine ring's producer is the render
        // thread; the IO thread is the single consumer of both.)
        wrapper.engineHostedMIDI = node.hostedMIDI

        var cb = AURenderCallbackStruct(
            inputProc: coreAudioRenderCallback,
            inputProcRefCon: Unmanaged.passUnretained(wrapper).toOpaque())
        AudioUnitSetProperty(outputUnit, kAudioUnitProperty_SetRenderCallback,
                             kAudioUnitScope_Input, 0,
                             &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))

        var format = AudioStreamBasicDescription(
            mSampleRate: au.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        AudioUnitSetProperty(outputUnit, kAudioUnitProperty_StreamFormat,
                             kAudioUnitScope_Input, 0,
                             &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        AudioUnitInitialize(outputUnit)
        os_signpost(.end, log: Self.launchLog, name: "OutputUnitBoot", signpostID: outID)
        lastSetupTimings.outputUnitBoot = CFAbsoluteTimeGetCurrent() - outputBootStart
        lastSetupTimings.total = CFAbsoluteTimeGetCurrent() - totalStart
    }

    deinit {
        // D-59: the recording path had no teardown — deinit stopped the
        // output unit and MIDI ports but left the AVAudioEngine running with
        // its input tap installed, whose block dereferences raw Unmanaged
        // record-buffer pointers. Latch the tap's liveness flag FIRST so a
        // block that has not yet entered returns immediately, then remove the
        // tap and stop the engine; an invocation that entered before the
        // latch is bounded by the engine stop (AVAudioEngine synchronizes
        // tap removal on the render thread).
        recorderLive.flag.store(false, ordering: .releasing)
        if let avEngine = avEngine {
            avEngine.inputNode.removeTap(onBus: 0)
            avEngine.stop()
        }
        recorderDrainTask?.cancel()
        if let outputUnit = outputUnit {
            AudioOutputUnitStop(outputUnit)
            // Remove callback to prevent IO thread from accessing deallocated wrapper
            var cb = AURenderCallbackStruct(inputProc: nil, inputProcRefCon: nil)
            AudioUnitSetProperty(outputUnit, kAudioUnitProperty_SetRenderCallback,
                                 kAudioUnitScope_Input, 0,
                                 &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
            AudioUnitUninitialize(outputUnit)
            AudioComponentInstanceDispose(outputUnit)
        }
        // Tear down the hosted-instrument MIDI mirror with the host.
        if hostedMidiInPort != 0 { MIDIPortDispose(hostedMidiInPort) }
        if hostedMidiClient != 0 { MIDIClientDispose(hostedMidiClient) }
    }

    // MARK: Transport

    public func start(bpm: Int = 125) throws {
        // V11-3: an offline export owns the shared RenderResources right now
        // (see `suspendLiveRenderForExport`) and stopped the output unit for
        // its duration. Starting the unit here would restart it mid-export —
        // and the export's restore closure would leave it running after the
        // export ends. Transport start paths call through here; refuse until
        // the export's live-render restore lowers the gate.
        guard !exportInProgress else {
            hostLog.info("AudioHost.start: refused — an offline export is in progress")
            return
        }
        guard let outputUnit else { return }
        let status = AudioOutputUnitStart(outputUnit)
        if status != noErr {
            hostLog.error("AudioHost.start: AudioOutputUnitStart failed (status \(status))")
        }
        outputIsRunning = (status == noErr)
        ensureMIDIManager()
        installHostedInstrumentMIDIMirror()
        midiManager?.startClock(bpm: bpm)
    }

    /// Creates the engine's MIDI 2.0 manager and wires its pump to the
    /// engine's event ring. Idempotent; split out of `start()` so the
    /// per-instance UI-MIDI route below works before the first play().
    /// Only instantiates once the engine ring exists — a manager created
    /// without its pump target would latch `hasEverWired` while dropping
    /// every event, permanently disabling the UI direct-push fallback
    /// (the D-60 defect this route exists to avoid).
    private func ensureMIDIManager() {
        if midiManager == nil, let rb = trackerAU?.eventBuffer {
            let m = MIDI2Manager()
            self.midiManager = m
            m.setup(ringBuffer: rb)
            trackerAU?.midiManager = { [weak m] n, v, c in m?.sendNoteOn(note: n, velocity: v, channel: c) }
        }
    }

    /// D-60 (host half): per-INSTANCE route for UI-originated realtime notes.
    /// `MIDI2Manager.active` is a process-global set by whichever window
    /// wired last, and `hasEverWired` latches forever — after any host's
    /// manager deinits, the global route goes dead and every window's UI
    /// preview notes drop on the floor. UI surfaces that hold a host handle
    /// (Timeline.audioHost) route through THIS instead, so the events feed
    /// the pump bound to this window's own engine. The static route remains
    /// the fallback for surfaces without a host handle (contract documented
    /// in MIDI2Manager).
    @discardableResult
    public func pushUIMIDIEvent(_ event: TrackerEvent) -> Bool {
        ensureMIDIManager()
        return midiManager?.pushUIEvent(event) ?? false
    }

    public func stop() {
        midiManager?.stopClock()
        if let o = outputUnit { AudioOutputUnitStop(o) }
        outputIsRunning = false
    }

    // MARK: Export isolation

    /// Takes ownership of the shared RenderResources for an offline export
    /// pass. `exportAudio` / `exportStems` drive `renderOffline(Concurrent)`
    /// against the SAME slabs the live CoreAudio callback uses (voices,
    /// scratch, sum, buses, limiter state) — running both at once corrupts
    /// both the live mix and the export. This raises the wrapper's render
    /// gate (the live callback then renders silence) and stops the output
    /// unit; the caller drains (see `drainLiveRender`) before the offline
    /// pass starts so an in-flight IO-proc invocation can finish.
    /// Returns a closure that lowers the gate and restarts the output unit
    /// only if it was running — install it with `defer` so every path,
    /// including throws, is covered.
    private func suspendLiveRenderForExport() -> () -> Void {
        let wasRunning = outputIsRunning
        renderBlockWrapper?.suspendGate.store(1, ordering: .releasing)
        if let o = outputUnit { AudioOutputUnitStop(o) }
        return { [weak self] in
            guard let self else { return }
            self.renderBlockWrapper?.suspendGate.store(0, ordering: .releasing)
            if wasRunning, let o = self.outputUnit { AudioOutputUnitStart(o) }
        }
    }

    /// Drain window after `suspendLiveRenderForExport()`: long enough for any
    /// in-flight IO-proc invocation to have returned, so the offline render
    /// takes over an idle RenderResources.
    ///
    /// A callback that entered the IO proc before the gate went up can still
    /// be running: worst case it lasts frames/sampleRate, where `frames` is
    /// the largest buffer the output unit will request per slice. The old
    /// fixed 50 ms window assumed a 10 ms (~441-frame) callback; a 4096-frame
    /// device buffer at 44.1 kHz is ≈93 ms — long enough to overlap the start
    /// of the offline pass. So the wait is derived from the output unit's
    /// actual `MaximumFramesPerSlice` (conservative 4096 if the query fails or
    /// reports 0), doubled, plus 20 ms of scheduler slack for a callback that
    /// is only just beginning when the stop lands.
    ///
    /// Shared by `drainLiveRender` (async callers await it) and
    /// `freezeChannel` (synchronous call sites — CommandPalette /
    /// JITConsole — plain Thread.sleep over the same interval).
    private var liveRenderDrainInterval: TimeInterval {
        var frames: UInt32 = 4096
        if let o = outputUnit {
            var size = UInt32(MemoryLayout<UInt32>.size)
            var queried: UInt32 = 0
            if AudioUnitGetProperty(o, kAudioUnitProperty_MaximumFramesPerSlice,
                                    kAudioUnitScope_Global, 0, &queried, &size) == noErr,
               queried > 0 {
                frames = queried
            }
        }
        let worstCaseSeconds = Double(frames) / (trackerAU?.sampleRate ?? requestedSampleRate)
        return (worstCaseSeconds * 2.0) + 0.02
    }

    /// Async drain — awaits the derived interval (see `liveRenderDrainInterval`).
    private func drainLiveRender() async {
        let seconds = liveRenderDrainInterval
        do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch {}
    }

    /// Updates the MIDI clock rate without stopping/restarting the audio engine.
    /// Call this when BPM changes mid-playback.
    public func updateClockBPM(_ bpm: Int) {
        midiManager?.startClock(bpm: bpm)
    }

    // MARK: Hosted-instrument MIDI mirror

    /// Creates the CoreMIDI input port that feeds the wrapper's hosted-instrument
    /// MIDI staging ring (see `RenderBlockWrapper.hostedMidiRing`). Uses the
    /// MIDI 1.0 protocol so delivery arrives as legacy-message UMPs (type-2
    /// words) that decode without the MIDI 2.0 per-note machinery; a note-on
    /// with velocity 0 is normalised to note-off. Every discovered source is
    /// connected — MIDI2Manager connects only source 0, and the hosted-instrument
    /// surface does not inherit that limitation. Idempotent: once the client
    /// exists, later `start()` calls are no-ops.
    private func installHostedInstrumentMIDIMirror() {
        guard hostedMidiClient == 0, let wrapper = renderBlockWrapper else { return }
        let ring = wrapper.hostedMidiRing
        var status = MIDIClientCreate("PROJECT ToooT Hosted-Instrument MIDI" as CFString, nil, nil, &hostedMidiClient)
        guard status == noErr else {
            hostLog.error("hosted-instrument MIDI: MIDIClientCreate failed (status \(status))")
            return
        }
        status = MIDIInputPortCreateWithProtocol(
            hostedMidiClient, "ToooT Hosted-Instrument In" as CFString, ._1_0, &hostedMidiInPort,
            Self.hostedMIDIReceiveBlock(ring: ring))
        guard status == noErr else {
            hostLog.error("hosted-instrument MIDI: MIDIInputPortCreateWithProtocol failed (status \(status))")
            return
        }
        for i in 0..<MIDIGetNumberOfSources() {
            MIDIPortConnectSource(hostedMidiInPort, MIDIGetSource(i), nil)
        }
    }

    /// CoreMIDI calls this block on its own thread. It has to be built in a
    /// nonisolated context: a closure written inside a method of this
    /// @MainActor class inherits main-actor isolation, and the runtime traps
    /// when CoreMIDI calls it off the main thread.
    nonisolated static func hostedMIDIReceiveBlock(
        ring: AtomicRingBuffer<HostedMIDIEvent>
    ) -> MIDIReceiveBlock {
        return { eventList, _ in
            // Decode UMP MIDI 1.0 words into raw MIDI bytes and stage them for
            // the render thread. Allocation-free: HostedMIDIEvent is a plain
            // struct and the ring push is lock-free; a full ring drops the
            // event. Packets are variable-length structs, so the walk is by
            // pointer arithmetic (MIDIEventList layout, pack(4): protocol
            // UInt32 + numPackets UInt32 + packet[]; MIDIEventPacket: UInt64
            // timeStamp + UInt32 wordCount + words[]).
            let numPackets = Int(eventList.pointee.numPackets)
            var pkt = UnsafeRawPointer(eventList).advanced(by: 8)
                .assumingMemoryBound(to: MIDIEventPacket.self)
            for _ in 0..<numPackets {
                let wordCount = Int(pkt.pointee.wordCount)
                let words = UnsafeRawPointer(pkt).advanced(by: 12)
                    .assumingMemoryBound(to: UInt32.self)
                var w = 0
                while w < wordCount {
                    let ump = words[w]
                    switch (ump >> 28) & 0xF {
                    case 0x2:   // MIDI 1.0 message: [type:4][group:4][status:4][channel:4][d1:8][d2:8]
                        let statusNibble = UInt8((ump >> 20) & 0xF)
                        let channel = UInt8((ump >> 16) & 0xF)
                        let d1 = UInt8((ump >> 8) & 0x7F)
                        let d2 = UInt8(ump & 0x7F)
                        switch statusNibble {
                        case 0x9 where d2 > 0:      // note on
                            // trackerChannel -1 = physical input: the drain
                            // stages it into every music-device slot's chain.
                            _ = ring.push(HostedMIDIEvent(status: 0x90 | channel, d1: d1, d2: d2, trackerChannel: -1, sampleOffset: 0))
                        case 0x9, 0x8:              // note off (note-on with velocity 0 included)
                            _ = ring.push(HostedMIDIEvent(status: 0x80 | channel, d1: d1, d2: d2, trackerChannel: -1, sampleOffset: 0))
                        case 0xB:                   // control change
                            _ = ring.push(HostedMIDIEvent(status: 0xB0 | channel, d1: d1, d2: d2, trackerChannel: -1, sampleOffset: 0))
                        default: break              // other statuses: plugin-side future work
                        }
                        w += 1
                    case 0x4: w += 2               // MIDI 2.0 voice message (64-bit) — skipped
                    case 0x3: w = wordCount        // system exclusive — skip the whole packet
                    default: w += 1                // data word / unknown type — skip one word
                    }
                }
                pkt = UnsafeRawPointer(pkt).advanced(by: 12 + 4 * wordCount)
                    .assumingMemoryBound(to: MIDIEventPacket.self)
            }
        }
    }

    // MARK: Offline Rendering (WAV Export)

    /// Builds and swaps the full render snapshot — the same field set
    /// Timeline.publishSnapshot publishes (events-span copy, instruments,
    /// order list, arrangement, session-live cells, take lanes; the builder
    /// also syncs the UI instrument dict into the RT bank). Every
    /// off-Timeline republish MUST go through this: a snapshot missing one
    /// of the optional fields silently drops that content from live
    /// playback (arrangement clips, session cells, comp takes) until the
    /// next Timeline publish restores it.
    /// Builds and swaps the full render snapshot — the same field set
    /// Timeline.publishSnapshot publishes (events-span copy, instruments,
    /// order list, arrangement, session-live cells, take lanes; the builder
    /// also syncs the UI instrument dict into the RT bank). Every
    /// off-Timeline republish MUST go through this: a snapshot missing one
    /// of the optional fields silently drops that content from live
    /// playback (arrangement clips, session cells, comp takes) until the
    /// next Timeline publish restores it.
    ///
    /// Public as of D-91: take-editing surfaces that mutate lanes without a
    /// Timeline handle (CompingView's paint path) call this after mutating,
    /// the same publication the rest of the take-editing path uses.
    ///
    /// V9-1: the pending-republish flag is cleared HERE — after the swap —
    /// not inside the snapshot builder. `Timeline.buildSongSnapshot` used to
    /// clear `state.eventsRepublishPending` as a side effect, which meant
    /// every OFFLINE snapshot build (exportAudio / exportStems / freezeChannel)
    /// consumed a pending edit's flag without ever publishing that edit to
    /// the live engine, leaving it stale until an unrelated edit. When the
    /// builder's own clear is removed (Timeline-owned half of V9-1), this
    /// clear is what keeps the flag honest for every caller that actually
    /// publishes.
    public func republishRenderSnapshot(_ state: PlaybackState) {
        renderNode?.swapSnapshot(Timeline.buildSongSnapshot(from: state))
        state.eventsRepublishPending = false
    }

    /// Mastering options for an export pass. Pass `.none` / nil to skip each step.
    public struct ExportOptions: Sendable {
        public var loudnessTarget: MasteringExport.LoudnessTarget?
        public var ditherMode:     MasteringExport.DitherMode
        public var ditherBits:     Int   // 16 or 24; ignored for .none
        public init(loudnessTarget: MasteringExport.LoudnessTarget? = nil,
                    ditherMode:     MasteringExport.DitherMode = .none,
                    ditherBits:     Int = 24) {
            self.loudnessTarget = loudnessTarget
            self.ditherMode     = ditherMode
            self.ditherBits     = ditherBits
        }
        public static let raw = ExportOptions()   // no normalization, no dither
    }

    @discardableResult
    public func exportAudio(to url: URL, state: PlaybackState,
                            options: ExportOptions = .raw) async throws -> MasteringExport.LoudnessReport? {
        guard let node = renderNode, let engine = trackerAU else { return nil }

        // ── Export reentrancy guard ── fail fast (see `exportInProgress`).
        guard !exportInProgress else { throw AudioHostExportError.alreadyInProgress }
        exportInProgress = true
        defer { exportInProgress = false }

        // ── Export isolation ── the offline render below drives the shared
        // RenderResources; suspend the live path for its duration and restore
        // playback afterwards, including on error paths (defer).
        let restoreLiveRender = suspendLiveRenderForExport()
        defer { restoreLiveRender() }
        await drainLiveRender()

        let sr = engine.sampleRate

        // Calculate total samples to render at the project's sample rate —
        // through offlineBounceFrames (V8-3) so the length saturates and
        // clamps to kMaxOfflineRenderFrames instead of wrapping the UInt32
        // frame count on pathological projects; a truncated bounce is
        // surfaced in the status rather than written out silently short.
        let bounce = AudioRenderNode.offlineBounceFrames(songLength: state.songLength,
                                                         ticksPerRow: state.ticksPerRow,
                                                         bpm: state.bpm,
                                                         sampleRate: sr)
        if bounce.truncated {
            state.showStatus("Export truncated at \(bounce.frames) frames — project exceeds the offline-bounce cap")
        }
        let totalFrames    = UInt32(bounce.frames)

        // Export snapshot — built through the same path the realtime UI tick
        // publishes, so the offline render sees the arrangement clips,
        // session-live cells, comp takes and instrument state the live
        // engine plays instead of the bare order list.
        let snap = Timeline.buildSongSnapshot(from: state)

        // Owned by this call and only touched by the detached render while it is awaited.

        nonisolated(unsafe) let offlineState: UnsafeMutablePointer<EngineSharedState> = .allocate(capacity: 1)
        offlineState.initialize(to: EngineSharedState())
        offlineState.pointee.bpm          = Int32(state.bpm)
        offlineState.pointee.ticksPerRow  = Int32(state.ticksPerRow)
        offlineState.pointee.masterVolume = Float(state.masterVolume)
        offlineState.pointee.isPlaying    = 1
        // Master-chain parity with the realtime path: the offline render's
        // limiter branch and the tick sequencer's metronome trigger both read
        // THESE flags (the render block reads them from the engine's own
        // shared state), and the EngineSharedState defaults would leave every
        // export on the tanh soft-clip and click-less regardless of the UI
        // toggles.
        offlineState.pointee.isMetronomeEnabled     = state.isMetronomeEnabled ? 1 : 0
        offlineState.pointee.isMasterLimiterEnabled = state.isMasterLimiterEnabled ? 1 : 0
        defer { offlineState.deallocate() }
        // Fresh session → tick 0 fires at sample 0 even if a previous export
        // was cut short; within this session the phase persists per buffer.
        node.resetOfflineTickPhase()

        // The whole offline bounce runs on a detached task and the MainActor
        // awaits its value: the render loops below run for the length of the
        // song (minutes on long projects) and used to execute synchronously on
        // the main actor, freezing the UI — and with it the 60 s autosave tick
        // and the render block's slab-grace drain — for the entire bounce.
        // Everything the loops touch that is not Sendable (the AVAudioFormat,
        // the PCM buffers, the AVAudioFile) is created inside the task; every
        // captured value is Sendable, and the awaited value is what
        // exportAudio returns, so the defers above still run only after the
        // render has finished.
        let report: MasteringExport.LoudnessReport? = try await Task.detached(
            priority: .userInitiated) { () -> MasteringExport.LoudnessReport? in
            let outputFormat = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!

            // Mastering options OFF → original stream-write path (zero-memory).
            // Uses the multi-core offline render — `renderOfflineConcurrent` parallelizes
            // voice processing across cores via DispatchQueue.concurrentPerform with a
            // pre-allocated per-thread scratch pool on RenderResources. Drop-in API-compatible
            // with renderOffline; same fp output, ~3-5× faster bounce on M-series.
            if options.loudnessTarget == nil && options.ditherMode == .none {
                let framesPerBuffer = 4096
                let bL: UnsafeMutablePointer<Float> = .allocate(capacity: framesPerBuffer)
                let bR: UnsafeMutablePointer<Float> = .allocate(capacity: framesPerBuffer)
                defer { bL.deallocate(); bR.deallocate() }
                let pcm = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(framesPerBuffer))!
                let file = try AVAudioFile(forWriting: url, settings: outputFormat.settings)
                var rendered: UInt32 = 0
                while rendered < totalFrames {
                    let toRender = min(framesPerBuffer, Int(totalFrames - rendered))
                    let actual = node.renderOfflineConcurrent(
                        frames: toRender, snap: snap, state: offlineState,
                        bufferL: bL, bufferR: bR)
                    if actual == 0 { break }
                    if let l = pcm.floatChannelData?[0], let r = pcm.floatChannelData?[1] {
                        memcpy(l, bL, actual * 4); memcpy(r, bR, actual * 4)
                    }
                    pcm.frameLength = AVAudioFrameCount(actual)
                    try file.write(from: pcm)
                    rendered += UInt32(actual)
                    if offlineState.pointee.isPlaying == 0 { break }
                }
                return nil
            }

            // Mastering options ON → render to one big buffer, master, write.
            let N = Int(totalFrames)
            let fullL: UnsafeMutablePointer<Float> = .allocate(capacity: N)
            let fullR: UnsafeMutablePointer<Float> = .allocate(capacity: N)
            fullL.initialize(repeating: 0, count: N)
            fullR.initialize(repeating: 0, count: N)
            defer { fullL.deallocate(); fullR.deallocate() }

            var cursor = 0
            let chunk = 4096
            while cursor < N {
                let toRender = min(chunk, N - cursor)
                let actual = node.renderOfflineConcurrent(
                    frames: toRender, snap: snap, state: offlineState,
                    bufferL: fullL.advanced(by: cursor),
                    bufferR: fullR.advanced(by: cursor))
                if actual == 0 { break }
                cursor += actual
                if offlineState.pointee.isPlaying == 0 { break }
            }
            let renderedFrames = cursor

            // Master: loudness normalize → dither → write.
            var report: MasteringExport.LoudnessReport?
            if let target = options.loudnessTarget, renderedFrames > 0 {
                report = MasteringExport.normalizeLoudness(
                    bufferL: fullL, bufferR: fullR, frames: renderedFrames,
                    sampleRate: sr, target: target)
            }
            if options.ditherMode != .none && renderedFrames > 0 {
                MasteringExport.applyDither(bufferL: fullL, bufferR: fullR,
                                            frames: renderedFrames,
                                            bits: options.ditherBits,
                                            mode: options.ditherMode)
            }

            // ── Integer-PCM write (16/24-bit) ── dither THEN quantize (the order
            // is the point: dither decorrelates the error the quantizer is about
            // to introduce — see MasteringExport.quantize). The old path always
            // wrote 32-bit float regardless of `ditherBits`, which made the dither
            // a no-op: the noise was preserved bit-exact in the file instead of
            // being rounded away with the target word length. Anything that is
            // not 16/24 (including 32) keeps the float writer below, where
            // applyDither is intentionally inert (its guard rejects bits ≥ 32).
            if renderedFrames > 0,
               options.ditherBits == 16 || options.ditherBits == 24 {
                let bits = options.ditherBits
                let (pcm, bytesPerFrame) = MasteringExport.quantize(
                    bufferL: fullL, bufferR: fullR, frames: renderedFrames, bits: bits)

                // Canonical 44-byte WAVE header + the interleaved little-endian
                // PCM bytes from quantize (L, R, L, R, …).
                let dataLen = pcm.count
                var wav = [UInt8]()
                wav.reserveCapacity(44 + dataLen)
                func le32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
                func le16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
                func tag(_ s: String)  { wav.append(contentsOf: Array(s.utf8)) }
                tag("RIFF"); le32(UInt32(36 + dataLen)); tag("WAVE")
                tag("fmt "); le32(16)                              // fmt chunk size
                le16(1)                                            // WAVE_FORMAT_PCM
                le16(2)                                            // stereo
                le32(UInt32(sr.rounded()))                         // sample rate
                le32(UInt32((sr * Double(bytesPerFrame)).rounded())) // byte rate
                le16(UInt16(bytesPerFrame))                        // block align
                le16(UInt16(bits))                                 // bits per sample
                tag("data"); le32(UInt32(dataLen))
                wav.append(contentsOf: pcm)
                try Data(wav).write(to: url)
                return report
            }

            // Write the mastered buffer in chunks.
            let file = try AVAudioFile(forWriting: url, settings: outputFormat.settings)
            let pcm  = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(chunk))!
            var w = 0
            while w < renderedFrames {
                let n = min(chunk, renderedFrames - w)
                if let l = pcm.floatChannelData?[0], let r = pcm.floatChannelData?[1] {
                    memcpy(l, fullL.advanced(by: w), n * 4)
                    memcpy(r, fullR.advanced(by: w), n * 4)
                }
                pcm.frameLength = AVAudioFrameCount(n)
                try file.write(from: pcm)
                w += n
            }
            return report
        }.value
        return report
    }

    /// The distinct event-slab patterns the transport can actually reach: the
    /// order list's span (values clamped to the 100-pattern slab), arrangement
    /// pattern-clip sources, session pattern-cell sources, and pattern 0 when
    /// songLength runs past the order list's end (the engine plays its
    /// fallback pattern 0 there). The transport walks ORDER positions while
    /// events live at PATTERN indices, so a contiguous `songLength*64`-row
    /// span matches what plays only when the order list is the identity —
    /// every slab scan over playable content must iterate this set instead.
    private func reachablePatternIndices(_ state: PlaybackState) -> Set<Int> {
        var reachable = Set<Int>()
        for i in 0..<min(state.songLength, state.orderList.count) {
            let p = state.orderList[i]
            if p >= 0 && p < 100 { reachable.insert(p) }
        }
        if let arrangement = state.arrangement {
            for track in arrangement.tracks {
                for clip in track.clips where clip.kind == .pattern {
                    if clip.sourceIndex >= 0 && clip.sourceIndex < 100 {
                        reachable.insert(clip.sourceIndex)
                    }
                }
            }
        }
        if let live = Timeline.buildSessionLive(from: state.sessionGrid) {
            for cell in live.cells where cell.kind == .pattern {
                if cell.sourceIndex >= 0 && cell.sourceIndex < 100 {
                    reachable.insert(cell.sourceIndex)
                }
            }
        }
        if state.songLength > state.orderList.count {
            reachable.insert(0)
        }
        return reachable
    }

    /// Renders one WAV per non-silent channel to `folder`. Each stem is the dry per-channel
    /// output scaled by its channelVolume — no master bus plugins, no limiter, so stems can be
    /// remixed externally. File naming: `stem_ch{NN}.wav`.
    ///
    /// Implementation: temporarily solos one channel at a time by zeroing out every other
    /// channel's volume around a full offline render, then restores the volumes. No engine
    /// surgery required; matches the existing renderOffline contract.
    public func exportStems(to folder: URL, state: PlaybackState) async throws {
        guard let node = renderNode, let engine = trackerAU else { return }

        // ── Export reentrancy guard ── same contract as exportAudio.
        guard !exportInProgress else { throw AudioHostExportError.alreadyInProgress }
        exportInProgress = true
        defer { exportInProgress = false }

        // ── Export isolation ── same contract as exportAudio: the offline
        // stem passes drive the shared RenderResources; suspend the live path
        // for their duration and restore playback afterwards, including on
        // error paths (defer).
        let restoreLiveRender = suspendLiveRenderForExport()
        defer { restoreLiveRender() }
        await drainLiveRender()

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let sr = engine.sampleRate
        // V8-3: same saturating length helper as exportAudio — the raw
        // `songLength * 64 * samplesPerRow` product can wrap the UInt32 frame
        // count and multi-gigabyte the stem loop on pathological projects.
        let bounce = AudioRenderNode.offlineBounceFrames(songLength: state.songLength,
                                                         ticksPerRow: state.ticksPerRow,
                                                         bpm: state.bpm,
                                                         sampleRate: sr)
        if bounce.truncated {
            state.showStatus("Stem export truncated at \(bounce.frames) frames — project exceeds the offline-bounce cap")
        }
        let totalFrames    = UInt32(bounce.frames)
        // Transport/master values the per-stem offline states are built from —
        // read once here on the MainActor so the detached render loop below
        // never touches PlaybackState off the main actor, and so every stem of
        // one export is rendered from the same values even if the UI changes
        // them mid-export.
        let bpmI     = Int32(state.bpm)
        let tprI     = Int32(state.ticksPerRow)
        let masterV  = Float(state.masterVolume)

        // Export snapshot — same path as the realtime UI tick (see exportAudio).
        let snap = Timeline.buildSongSnapshot(from: state)

        // Identify active channels — what the export can actually sound, so
        // every sounding channel gets a stem. The transport walks ORDER
        // positions while events live at PATTERN indices: the old scan read
        // slab rows 0..<songLength*64, which matches the order list only
        // when it is the identity ([0, 1, 2, …]); a sparse list ([1, 3, 1])
        // scanned patterns that never play and missed ones that do. Scan the
        // union of patterns the published snapshot can reach (order span,
        // arrangement pattern clips, session pattern cells), and mark a
        // channel active too when an arrangement track or take lane drives
        // it — the same sources buildSongSnapshot publishes.
        let volsPtr = engine.channelVolumesPtr
        // Original volumes are read here on the MainActor; the solo writes and
        // the restore run inside the detached render task below (the pointer
        // is untouched until the task starts, so an error before that point
        // cannot leave a soloed volume behind).
        let originalVols = (0..<kMaxChannels).map { volsPtr[$0] }

        let reachablePatterns = reachablePatternIndices(state)

        var activeChannels: [Int] = []
        let events = state.sequencerData.events
        // The event slab holds 100 patterns — pin every pattern index to the
        // slab before indexing (reachablePatterns is already clamped).
        for ch in 0..<kMaxChannels {
            var active = false
            for pattern in reachablePatterns.sorted() {
                let rowBase = pattern * 64 * kMaxChannels
                for row in 0..<64 {
                    let ev = events[rowBase + row * kMaxChannels + ch]
                    if ev.type != .empty || ev.effectCommand > 0 {
                        active = true; break
                    }
                }
                if active { break }
            }
            if !active {
                if let arrangement = state.arrangement {
                    let anySolo = arrangement.tracks.contains { $0.soloed }
                    for track in arrangement.tracks where track.channelIndex == ch {
                        if !track.muted && (!anySolo || track.soloed),
                           track.clips.contains(where: { !$0.muted }) {
                            active = true; break
                        }
                    }
                }
                if !active, let lane = state.takeLanes[ch],
                   !lane.regions.isEmpty || (lane.activeTake?.bankLength ?? 0) > 0 {
                    active = true
                }
            }
            if active { activeChannels.append(ch) }
        }

        // The whole per-stem bounce runs on a detached task and the MainActor
        // awaits it: the loop below renders every active channel for the whole
        // song (minutes on long projects) and used to execute synchronously on
        // the main actor, freezing the UI — and with it the 60 s autosave tick
        // and the render block's slab-grace drain — for the entire pass. The
        // non-Sendable AVFoundation objects (format, PCM buffer, files) are
        // created inside the task; every captured value is Sendable. The
        // MainActor-side exportInProgress / live-render defers release only
        // after the awaited task value returns.
        try await Task.detached(priority: .userInitiated) {
            let outputFormat = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
            let framesPerBuffer = 4096
            let bufferL: UnsafeMutablePointer<Float> = .allocate(capacity: framesPerBuffer)
            let bufferR: UnsafeMutablePointer<Float> = .allocate(capacity: framesPerBuffer)
            defer { bufferL.deallocate(); bufferR.deallocate() }
            // Restore every channel's original volume on every path out of
            // this task, including throws from the file writers.
            defer { for (i, v) in originalVols.enumerated() { volsPtr[i] = v } }

            for ch in activeChannels {
                // Solo: zero every channel except `ch`, using its original volume.
                for i in 0..<kMaxChannels { volsPtr[i] = (i == ch) ? originalVols[i] : 0.0 }

                let url = folder.appendingPathComponent(String(format: "stem_ch%02d.wav", ch))
                let audioFile = try AVAudioFile(forWriting: url, settings: outputFormat.settings)
                let pcm = AVAudioPCMBuffer(pcmFormat: outputFormat,
                                           frameCapacity: AVAudioFrameCount(framesPerBuffer))!

                let offlineState: UnsafeMutablePointer<EngineSharedState> = .allocate(capacity: 1)
                offlineState.initialize(to: EngineSharedState())
                offlineState.pointee.bpm          = bpmI
                offlineState.pointee.ticksPerRow  = tprI
                offlineState.pointee.masterVolume = masterV
                offlineState.pointee.isPlaying    = 1
                // V27-1: solo `ch` through the engine-side mask, not the
                // volume zeroing alone — the offline render evaluates the
                // live automation snapshot every row, so any channel with a
                // ch.<N>.volume lane gets its volume rewritten and bleeds
                // into this stem. isChannelAudible is read at the mix stage
                // AFTER every volume write, so the mask wins over both the
                // lane write and modulation.
                offlineState.pointee.channelSoloMask.set(ch)
                offlineState.pointee.anyChannelSolo = 1
                // The metronome/limiter flags stay at their 0 defaults on purpose:
                // a stem is the dry per-channel output (see the contract comment
                // above), so no click and no limiter stage — the render's master
                // stage falls through to its tanh soft-clip on the zero flag.
                defer { offlineState.deallocate() }
                // Each stem is its own render session — start it at tick 0.
                node.resetOfflineTickPhase()

                var framesRendered: UInt32 = 0
                while framesRendered < totalFrames {
                    let toRender = min(framesPerBuffer, Int(totalFrames - framesRendered))
                    let actual = node.renderOffline(frames: toRender, snap: snap, state: offlineState,
                                                    bufferL: bufferL, bufferR: bufferR)
                    if actual == 0 { break }

                    if let l = pcm.floatChannelData?[0], let r = pcm.floatChannelData?[1] {
                        memcpy(l, bufferL, actual * MemoryLayout<Float>.size)
                        memcpy(r, bufferR, actual * MemoryLayout<Float>.size)
                    }
                    pcm.frameLength = AVAudioFrameCount(actual)
                    try audioFile.write(from: pcm)
                    framesRendered += UInt32(actual)
                    if offlineState.pointee.isPlaying == 0 { break }
                }
            }
        }.value
    }

    /// Renders a single channel offline (with its current plugin chain effectively bypassed at
    /// the render-block level — AUv3 inserts run in the live chain, not the offline path), then
    /// replaces the channel's events with a single note-on triggering a newly created instrument
    /// that plays the rendered audio back verbatim. Turns a plugin-heavy channel into a cheap
    /// single-voice playback during live sessions.
    ///
    /// Returns the newly created instrument ID, or `nil` on failure. Reversible via the standard
    /// undo stack (snapshotForUndo is called before the event slab is mutated).
    @discardableResult
    public func freezeChannel(_ ch: Int, state: PlaybackState) -> Int? {
        guard let node = renderNode, let engine = trackerAU,
              ch >= 0, ch < kMaxChannels else { return nil }

        // ── Export reentrancy ── a freeze is an offline pass over the SHARED
        // RenderResources, exactly like exportAudio/exportStems; running it
        // while an async export is in flight would interleave the two passes
        // at the shared slabs and corrupt both outputs. Fail fast with a clear
        // status (same policy as AudioHostExportError.alreadyInProgress); the
        // defer restores the flag on every path, including early returns.
        guard !exportInProgress else {
            state.showStatus("Channel freeze blocked — an export is in progress")
            return nil
        }
        exportInProgress = true
        defer { exportInProgress = false }

        // ── Export isolation ── the offline render below drives the SAME
        // RenderResources the live IO-proc reads; run it under the same
        // suspendLiveRenderForExport gate exportAudio/exportStems use, and
        // restore playback on every path (defer). freezeChannel is
        // synchronous (CommandPalette / JITConsole call sites), so the drain
        // is a plain sleep instead of the async `drainLiveRender` — but over
        // the SAME derived interval (see `liveRenderDrainInterval`): a
        // >=4096-frame device slice can keep an in-flight IO proc running
        // ~93 ms at 44.1 kHz, well past the fixed 50 ms window this used to
        // wait, long enough to overlap the start of the offline pass.
        let restoreLiveRender = suspendLiveRenderForExport()
        defer { restoreLiveRender() }
        Thread.sleep(forTimeInterval: liveRenderDrainInterval)

        let sr = engine.sampleRate
        // V8-3: the old `max(Int(sr/43), Int(songLength*64*samplesPerRow))`
        // sized two full-length Float buffers from an unclamped product that
        // reaches multiple gigabytes on pathological projects. The saturating
        // helper bounds the allocation at kMaxOfflineRenderFrames; the sr/43
        // floor keeps an empty project rendering at least one buffer. A
        // truncated freeze bakes a truncated sample — said so in the status.
        let bounce = AudioRenderNode.offlineBounceFrames(songLength: state.songLength,
                                                         ticksPerRow: state.ticksPerRow,
                                                         bpm: state.bpm,
                                                         sampleRate: sr)
        if bounce.truncated {
            state.showStatus("Freeze truncated at \(bounce.frames) frames — project exceeds the offline-bounce cap")
        }
        let totalFrames    = max(Int(sr / 43), bounce.frames)

        // Solo the target channel in the offline render by zeroing the others.
        let volsPtr = engine.channelVolumesPtr
        let originalVols = (0..<kMaxChannels).map { volsPtr[$0] }
        defer { for (i, v) in originalVols.enumerated() { volsPtr[i] = v } }
        for i in 0..<kMaxChannels { volsPtr[i] = (i == ch) ? originalVols[i] : 0 }

        // Offline snapshot — same path as the realtime UI tick (see
        // exportAudio), so the frozen bounce matches what the live engine
        // plays.
        let snap = Timeline.buildSongSnapshot(from: state)

        let offlineState: UnsafeMutablePointer<EngineSharedState> = .allocate(capacity: 1)
        offlineState.initialize(to: EngineSharedState())
        offlineState.pointee.bpm          = Int32(state.bpm)
        offlineState.pointee.ticksPerRow  = Int32(state.ticksPerRow)
        offlineState.pointee.masterVolume = Float(state.masterVolume)
        offlineState.pointee.isPlaying    = 1
        // V27-1: same solo-mask gate as exportStems — the offline render
        // evaluates the live automation snapshot every row, so a channel
        // with a ch.<N>.volume lane rewrites its zeroed volume and bleeds
        // into the frozen sample. isChannelAudible is read at the mix stage
        // AFTER every volume write, so the mask wins over the lane write.
        offlineState.pointee.channelSoloMask.set(ch)
        offlineState.pointee.anyChannelSolo = 1
        // The limiter flag follows the UI so the frozen PCM passes through the
        // same master stage (limiter vs tanh soft-clip) as live playback; the
        // metronome flag deliberately stays 0 — the click is a monitor aid,
        // not part of the instrument, and must not be baked into the sample.
        offlineState.pointee.isMasterLimiterEnabled = state.isMasterLimiterEnabled ? 1 : 0
        defer { offlineState.deallocate() }
        // Fresh session → tick 0 fires at sample 0 even if a previous export
        // was cut short; without this the frozen bounce inherits whatever
        // sub-tick phase that export left in the offline accumulator.
        node.resetOfflineTickPhase()

        let bufferL: UnsafeMutablePointer<Float> = .allocate(capacity: totalFrames)
        let bufferR: UnsafeMutablePointer<Float> = .allocate(capacity: totalFrames)
        defer { bufferL.deallocate(); bufferR.deallocate() }

        let renderedFrames = node.renderOffline(frames: totalFrames, snap: snap, state: offlineState,
                                                bufferL: bufferL, bufferR: bufferR)
        guard renderedFrames > 0 else { return nil }

        // Reserve space in the dynamic half of the bank and write interleaved stereo.
        let interleavedCount = renderedFrames * 2
        guard let bankOffset = engine.sampleBank.reserve(count: interleavedCount) else {
            hostLog.error("freezeChannel(\(ch)): sample bank exhausted")
            return nil
        }
        let dst = engine.sampleBank.samplePointer.advanced(by: bankOffset)
        for i in 0..<renderedFrames {
            dst[i * 2]     = bufferL[i]
            dst[i * 2 + 1] = bufferR[i]
        }

        // Allocate a fresh instrument ID (first unused slot in 1..255).
        var newInstID = -1
        for id in 1..<256 where state.instruments[id] == nil { newInstID = id; break }
        guard newInstID > 0 else { return nil }

        var frozen = Instrument()
        frozen.setName("Frozen ch\(ch + 1)")
        frozen.setSingleRegion(SampleRegion(offset: bankOffset,
                                            length: renderedFrames,
                                            isStereo: true,
                                            // V4-4: the offline bounce ran at
                                            // the engine's rate, so that is the
                                            // content rate of the frozen PCM —
                                            // dispatch triggers through it and
                                            // `SynthVoice.process` resamples to
                                            // the live session rate.
                                            naturalRateHz: Float(sr)))
        state.instruments[newInstID] = frozen
        state.instrumentBank[newInstID] = frozen

        // Rewrite the channel's events: a single note-on at row 0 of the first
        // played pattern, triggering the frozen sample. The clear walks the
        // reachable patterns — the order list is not the identity, so the old
        // contiguous songLength*64-row wipe cleared patterns that never play
        // while leaving played ones full of ghost notes on this channel.
        state.snapshotForUndo()
        let reachablePatterns = reachablePatternIndices(state)
        for pattern in reachablePatterns {
            let rowBase = pattern * 64 * kMaxChannels
            for row in 0..<64 {
                state.sequencerData.events[rowBase + row * kMaxChannels + ch] = .empty
            }
        }
        // The note-on anchors at the first order position's pattern so the
        // frozen sample sounds at the song start — pattern 0 only hosts it when
        // the order list starts there (or songLength runs past the list and
        // the engine falls back to 0).
        let anchorPattern = state.songLength > 0 && !state.orderList.isEmpty
            ? min(max(0, state.orderList[0]), 99)
            : 0
        state.sequencerData.events[anchorPattern * 64 * kMaxChannels + ch] = TrackerEvent(
            type: .noteOn,
            channel: UInt8(ch),
            instrument: UInt8(newInstID),
            // The frozen PCM is engine-rate, so the 1× trigger value is the
            // engine sample rate — 440 here played the frozen render ~100×
            // slow. V4-4: the region now also carries that rate as its
            // content rate (`naturalRateHz`), which dispatch prefers as the
            // rate basis; value1 stays as the legacy fallback for snapshots
            // whose region lost the field (e.g. a MAD round-trip). Dispatch
            // applies no root-note transpose to this anchor and the render
            // plays 1×: above ~12.5 kHz the value1-derived note lands outside
            // 0...127, and below that the rate-based anchor gate
            // (`SongSnapshot.matchesContentRate` — value1 equal to the
            // region's content rate IS the 1× condition) forces note/rootNote
            // to 60/60 regardless of the derived note.
            value1: Float(engine.sampleRate),
            value2: 1.0
        )

        // Publish the new snapshot so playback picks up the frozen sample
        // immediately — through the full-field republish helper: a bare
        // SongSnapshot here would drop arrangement/session/take content
        // until the next Timeline publish.
        republishRenderSnapshot(state)

        state.textureInvalidationTrigger += 1
        state.showStatus("Froze channel \(ch + 1) → inst \(newInstID) (\(renderedFrames) frames)")
        return newInstID
    }

    // MARK: Master EQ (D-77)

    /// D-77: enables/disables the master linear-phase EQ stage. The wrapper's
    /// master chain (EQ → widen → reverb → limiter) reads
    /// `isMasterEQEnabled` from the engine's shared state every block; before
    /// this writer existed the flag was dead code and the EQ insert never
    /// engaged. Called from the UI toggle and from Timeline.syncEngineToUI's
    /// mirror of `state.isMasterEQEnabled`.
    public func setMasterEQEnabled(_ enabled: Bool) {
        trackerAU?.sharedStatePtr.pointee.isMasterEQEnabled = enabled ? 1 : 0
    }

    /// Loads one band of the master linear-phase EQ. `band` is 0-9 (31 Hz to
    /// 16 kHz, log-spaced); `dB` is the gain in decibels (0 = flat).
    /// The kernel is rebuilt lazily on the next render block.
    public func setMasterEQBand(_ band: Int, dB: Float) {
        masterEQAU?.setBandGain(dB, band: band)
    }

    // MARK: Plugin-load status (D-83)

    /// Payload of `AudioHost.pluginLoadResultNotification` (D-83). Posted on
    /// the main thread after every hosted-plugin load attempt — AUv3, VST3
    /// and CLAP alike — with the REAL outcome, so dialog/UI surfaces can end
    /// their spinner and set status from the result instead of assuming
    /// success after a fixed sleep.
    public struct PluginLoadResult: Sendable {
        public let slotID: String
        public let channel: Int
        public let success: Bool
        public let message: String
        public init(slotID: String, channel: Int, success: Bool, message: String) {
            self.slotID = slotID; self.channel = channel
            self.success = success; self.message = message
        }
    }

    /// D-83 contract: raised on the main thread after every plugin load
    /// attempt. The `object` is an `AudioHost.PluginLoadResult`. Consumers
    /// (plugin browser dialogs, the rack) drive their loading/loaded state
    /// from this instead of a timer.
    public static let pluginLoadResultNotification =
        NSNotification.Name("PluginLoadResult")

    /// Posts one load result (main actor only — every caller is).
    private func announceLoadResult(slotID: String, channel: Int, success: Bool, message: String) {
        hostLog.info("plugin load \(success ? "ok" : "FAILED", privacy: .public) \(slotID, privacy: .public): \(message, privacy: .public)")
        NotificationCenter.default.post(
            name: Self.pluginLoadResultNotification,
            object: PluginLoadResult(slotID: slotID, channel: channel,
                                     success: success, message: message))
    }

    // MARK: Take commit

    /// Finalises the in-progress recording buffer into a `RecordingTake` on
    /// the configured channel's take lane, honoring `state.recordingMode`.
    /// Replace clears the lane; overdub / loop append.
    ///
    /// Assumes the audio capture (recordedSamplesL/R) has been populated
    /// by the existing startRecording / stopRecording flow.
    public func commitTakeFromRecording(state: PlaybackState, name: String? = nil) {
        let ch = state.recordingChannel
        guard ch >= 0, ch < kMaxChannels,
              let engine = trackerAU,
              !state.recordedSamplesL.isEmpty else { return }
        let n = min(state.recordedSamplesL.count, state.recordedSamplesR.count)
        let lane = state.takeLanes[ch] ?? TakeLane(channelIndex: ch)
        var take = RecordingTake(
            name: name ?? "Take \(lane.takes.count + 1)",
            channelIndex: ch,
            sampleRate: engine.sampleRate)
        take.samplesL = Array(state.recordedSamplesL.prefix(n))
        take.samplesR = Array(state.recordedSamplesR.prefix(n))

        switch state.recordingMode {
        case .replace:
            lane.replaceWith(take)
        case .overdub, .loop:
            lane.addTake(take)
        }

        // Cache the take's PCM into the unified sample bank NOW — without
        // this the take keeps bankOffset == nil / bankLength == 0 and
        // Timeline.buildTakeLanes emits zero-length regions the engine
        // ignores (the UAT runner was the only cacheInBank caller). Idempotent:
        // takes that already hold a bank offset are skipped, so overdub/loop
        // passes only pay for the new take. bankOffset/bankLength are
        // runtime-only (RecordingTake's decoder resets them, nothing
        // persists a stale offset) — re-caching on project load keeps that
        // contract intact.
        lane.cacheInBank(engine.sampleBank)
        // TakeLane.cacheInBank explicitly skips zero-length takes (`guard
        // len > 0`) — e.g. a mono capture where samplesR stayed empty makes
        // durationSamples == min(samplesL, samplesR) == 0. Such a take must
        // not surface as a bank exhaustion: only a take that actually holds
        // PCM but still carries no bank offset means the bank's reserve
        // genuinely failed.
        if let take = lane.takes.last, take.durationSamples > 0, take.bankOffset == nil {
            hostLog.error("commitTakeFromRecording: sample bank exhausted — take on channel \(ch) will be silent in comp playback")
        }

        state.takeLanes[ch] = lane

        // Publish a fresh render snapshot NOW so the take is playable without
        // waiting for the next Timeline UI tick to publish one: without this,
        // the lane existed in state.takeLanes but snap.takeLanes (the only
        // thing processTickSequencer reads) stayed nil until Timeline
        // .syncEngineToUI happened to run. Goes through the full-field
        // republish helper so it carries the same field set Timeline's
        // publish does.
        republishRenderSnapshot(state)

        // Clear the working buffers — next recording starts fresh.
        state.recordedSamplesL.removeAll()
        state.recordedSamplesR.removeAll()
    }

    // MARK: MIDI panic

    /// Hard-stops transport, kills every active voice, and sends CC 123 (All Notes Off) +
    /// CC 120 (All Sound Off) on every MIDI channel. Standard "panic button" behaviour —
    /// use when a stuck note won't release or an external synth is screaming.
    public func midiPanic(state: PlaybackState) {
        state.isPlaying = false
        trackerAU?.sharedStatePtr.pointee.isPlaying = 0

        // Kill every voice in the render resources. `active = false` on each.
        if let node = renderNode {
            for ch in 0..<kMaxChannels {
                node.resources.voices.advanced(by: ch).pointee.active = false
            }
            node.resources.activeChannelCount = 0
        }

        // Blast All Notes Off + All Sound Off on every channel.
        // CC 120 (0x78) = All Sound Off (immediate silence — ignores release envelopes).
        // CC 123 (0x7B) = All Notes Off (triggers note-offs + lets releases play).
        if let mm = midiManager {
            for ch: UInt8 in 0..<16 {
                mm.sendControlChange(cc: 120, value: 0, channel: ch)
                mm.sendControlChange(cc: 123, value: 0, channel: ch)
            }
        }

        state.showStatus("MIDI Panic — all notes off")
    }

    // MARK: Spatial publish (D-92 — host half)

    /// Publishes per-channel spatial positions into the PHASE scene: each
    /// entry moves that channel's PHASE source (creating it if the channel
    /// was not pre-warmed), so the 3D mixer's distance/attenuation model
    /// actually hears the drag instead of a frozen default placement.
    ///
    /// D-92 split of labour: THIS is the host-side publish — the spatial
    /// drag writes `state.channelPositions` and then calls this (the drag
    /// view's half of the contract); the RENDER-path consumer (per-channel
    /// panning/attenuation read by the render thread from a published
    /// spatial state) belongs to the arrangement/render package and rides
    /// the `ChannelInsertSnapshot`-family contract documented in
    /// RenderBlockWrapper. Until that consumer lands, positions remain
    /// audible through PHASE only.
    public func publishSpatialPositions(_ positions: [Int: SIMD3<Float>]) {
        for (ch, p) in positions {
            spatialManager.updateVoicePosition(channel: ch, x: p.x, y: p.y, z: p.z)
        }
    }

    // MARK: Auto-save

    /// Location: `~/Library/Application Support/ToooT/autosave/`.
    /// Rolling history of 10 files per project title PER WINDOW (each host's
    /// autosave carries an instance tag — see `autosave(state:)`, D-58).
    /// Crash recovery scans this directory on launch and offers the most
    /// recent file older than the last successful manual save.
    public static func autosaveDirectory() -> URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                     in: .userDomainMask).first else { return nil }
        let dir = support.appendingPathComponent("ToooT/autosave", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Per-host autosave identity (D-58): disambiguates same-titled windows
    /// in the autosave directory and scopes the prune to each window's own
    /// history. Runtime-only.
    private let autosaveID = UUID()

    /// Writes a timestamped autosave and prunes older files beyond the last 10.
    /// Non-blocking: schedules the write on a background Task. Safe to call from
    /// a Timer on the main actor.
    public func autosave(state: PlaybackState) {
        guard let dir = Self.autosaveDirectory() else { return }
        let safeTitle = state.songTitle.replacingOccurrences(of: "/", with: "_")
                                       .replacingOccurrences(of: ":", with: "_")
        let stamp     = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        // D-58: same-titled windows used to collide — the filename was
        // title+stamp with no per-window disambiguation (two same-titled
        // windows autosaving within the same second overwrote each other's
        // file) and the prune filtered by title prefix alone (each window
        // pruned the other's history). Every autosave now carries this
        // host's 8-hex instance tag between the title and the stamp, and the
        // prune keeps only files under THIS host's full prefix — plus the
        // legacy pre-convention files (no tag segment), which no running
        // window owns anymore, bounded by the same 10-file rule so the
        // directory stays bounded across the upgrade.
        let instanceTag = String(autosaveID.uuidString.prefix(8))
        let fileStem = "\(safeTitle)_\(instanceTag)_\(stamp)"
        let url = dir.appendingPathComponent("\(fileStem).mad")
        // D-58 (atomic write): the writer produces a temp file that is
        // renamed into place after it completes, so a reader (the crash
        // recovery scan) never observes a half-written autosave.
        let tmpURL = dir.appendingPathComponent("\(fileStem).\(UUID().uuidString.prefix(6)).tmp")
        // Prefix the prune filters on: title + this host's tag.
        let fileStemPrefix = "\(safeTitle)_\(instanceTag)_"

        // Snapshot the events slab into private memory BEFORE detaching the
        // writer task (same treatment Timeline.saveDocument just got):
        // `state.sequencerData.events` is the LIVE slab — grid edits mutate it
        // on the main actor while the write runs, and a loadSong/newDocument
        // during the write hands it to
        // AudioRenderNode.queueRawDeallocationGraced, whose epoch grace only
        // covers a single render block — a slow disk write would read freed
        // memory.
        //
        // Unlike a user-initiated ⌘S this fires on a timer, so the copy is
        // sized to what MADWriter actually reads instead of the full slab:
        // the writer derives totalRows = eventCount / kMaxChannels and
        // numPat = ceil(totalRows / 64), clamped to the 100 stored patterns
        // (MADParser.kMaxStoredPatterns — internal to ToooT_IO, mirrored here
        // by convention exactly like the ToooT_Core row-map capacity), then
        // reads exactly the first numPat * 64 rows. The base span is the
        // union SongSnapshot.reachableEventCount computes for the render
        // snapshot's own private copy: order-list entries ∪ arrangement
        // .pattern-clip sourceIndexes ∪ live session .pattern-cell
        // sourceIndexes, clamped to the 100-pattern slab. Sizing by
        // max(songLength, max(orderList)+1) instead silently emptied a
        // pattern dispatched by an arrangement clip or a launched session
        // cell while sitting outside the order list and songLength. On top
        // of that span sits the edited-pattern watermark: a pattern the user
        // has opened this session may hold edits no dispatch path references,
        // and the reachable span alone would autosave it as empty — the same
        // silent loss the reachable-span sizing put into ⌘S. The watermark
        // covers every visited pattern without paying the full 100-pattern
        // slab on every tick.
        //
        // Arithmetic: the reachable span and the watermark both stay within
        // the 100-pattern slab, so the copy is at most 100 * 64 * 256 =
        // 1,638,400 events at a 24-byte stride ≈ 39 MB, and the common case is
        // far smaller (a 16-pattern song copies 262,144 events ≈ 6.3 MB) —
        // a bounded memcpy on the tick that fires instead of the full slab
        // ⌘S pays. The detached task deallocates the buffer.
        let reachable = SongSnapshot.reachableEventCount(
            orderList:   state.orderList,
            arrangement: state.arrangement,
            sessionLive: Timeline.buildSessionLive(from: state.sessionGrid))
        // Watermark span: patterns 0…autosavePatternWatermark, pinned to the
        // 100-pattern slab before scaling to events.
        let editedCount = (min(max(autosavePatternWatermark, 0), 99) + 1) * 64 * kMaxChannels
        let count = max(reachable, editedCount)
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
        // Same state bag the ⌘S path saves (Timeline.buildStateBag): without
        // the merge an autosave strips the arrangement / session / scene /
        // automation / CC-lane payloads out of the file lineage.
        let states = Timeline.buildStateBag(from: state, hostStates: self.getPluginStates())
        // Sample bank — treated the way the export / ⌘S path treats it: the
        // UnifiedSampleBank object is retained by the task so the slab stays
        // alive for the write even if loadSong tears the engine down first,
        // and MADWriter's region reads are accepted to race with live
        // reserve()/edit traffic (a torn sample in an autosave file, never
        // memory unsafety — the slab itself is never reallocated).
        let bank   = self.trackerAU?.sampleBank

        Task.detached(priority: .utility) {
            defer { eventsCopy.deallocate() }
            // MADWriter is constructed HERE, inside the task: it is a plain
            // struct with no Sendable conformance, so capturing an instance
            // from the MainActor scope into a detached closure would be a
            // Swift 6 strict-concurrency error (and it carries no state worth
            // sharing — the value-type fields it needs arrive as arguments).
            let wrote = (try? MADWriter().write(events: eventsCopy, eventCount: count,
                              instruments: insts, orderList: order,
                              songLength: len, sampleBank: bank,
                              songTitle: title, pluginStates: states,
                              bpm: bpm, ticksPerRow: ticks, to: tmpURL)) != nil
            if wrote {
                // Atomic promotion: rename the fully-written temp file over
                // the final name. A crash before the rename leaves the
                // previous autosave intact — never a partial file.
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.moveItem(at: tmpURL, to: url)
            } else {
                try? FileManager.default.removeItem(at: tmpURL)
            }

            // Prune: keep only the 10 newest autosaves under THIS host's
            // tag (D-58 — same-titled windows prune their own history, not
            // each other's), plus the 10 newest legacy untagged files, which
            // no running window owns anymore (their writers predate the
            // per-window tag) — bounded by the same rule so the directory
            // stays bounded across the upgrade.
            func prune(_ urls: [URL]) {
                for old in urls.dropFirst(10) {
                    try? FileManager.default.removeItem(at: old)
                }
            }
            if let all = try? FileManager.default.contentsOfDirectory(at: dir,
                                  includingPropertiesForKeys: [.contentModificationDateKey]) {
                let byNewest = all.sorted { (a, b) in
                    let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey])
                                     .contentModificationDate) ?? .distantPast
                    let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey])
                                     .contentModificationDate) ?? .distantPast
                    return da > db
                }
                let titlePrefix = safeTitle + "_"
                let mine = byNewest.filter { $0.lastPathComponent.hasPrefix(fileStemPrefix) }
                prune(mine)
                let legacy = byNewest.filter { item in
                    let name = item.lastPathComponent
                    guard name.hasPrefix(titlePrefix), name.hasSuffix(".mad") else { return false }
                    // Untagged = nothing between the title and the stamp (the
                    // stamp itself contains no underscores).
                    let stem = name.dropFirst(titlePrefix.count).dropLast(4)
                    return !stem.contains("_")
                }
                prune(legacy)
            }
        }
    }

    /// Returns any autosave files newer than `maxAgeSeconds` (default 24 h). Used at
    /// app launch to detect "maybe we crashed recently" and offer recovery. Returns an
    /// empty array if the autosave dir is missing or has no recent files.
    ///
    /// The UI should walk this list and show a sheet like "X unsaved project recoveries
    /// available. [Open Latest] [Show All] [Dismiss]".
    public static func recentAutosaves(maxAgeSeconds: TimeInterval = 86_400) -> [URL] {
        guard let dir = autosaveDirectory(),
              let all = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return [] }
        let cutoff = Date().addingTimeInterval(-maxAgeSeconds)
        return all.filter { url in
            (try? url.resourceValues(forKeys: [.contentModificationDateKey])
                     .contentModificationDate).map { $0 > cutoff } ?? false
        }.sorted { (a, b) in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey])
                             .contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey])
                             .contentModificationDate) ?? .distantPast
            return da > db
        }
    }

    /// Returns the most recent autosave file for `songTitle`, if any. Caller can
    /// offer the user a "Restore unsaved changes" prompt on launch.
    public static func latestAutosave(for songTitle: String) -> URL? {
        guard let dir = autosaveDirectory(),
              let all = try? FileManager.default.contentsOfDirectory(at: dir,
                                   includingPropertiesForKeys: [.contentModificationDateKey])
        else { return nil }
        let safeTitle = songTitle.replacingOccurrences(of: "/", with: "_")
                                 .replacingOccurrences(of: ":", with: "_")
        return all
            .filter { $0.lastPathComponent.hasPrefix(safeTitle + "_") }
            .max { (a, b) in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey])
                                 .contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey])
                                 .contentModificationDate) ?? .distantPast
                return da < db
            }
    }

    // MARK: AUv3 plugin hosting

    /// Registry of every AUv3 parameter exposed by hosted plugins, keyed by
    /// the automation target ID:
    ///   plugin.<channel>.<slot>.<paramAddress>     — channel inserts
    ///   plugin.<channel>.inst.<paramAddress>       — channel instrument
    ///   plugin.bus.<bus>.<slot>.<paramAddress>     — bus inserts
    ///   plugin.master.eq.<paramAddress>            — master EQ (when wired)
    ///
    /// Read by `applyPluginAutomation` from the main actor at UI tick rate
    /// (~30 Hz). Plugin parameter writes via `AUParameter.setValue` are
    /// thread-safe and don't need to live on the audio thread.
    public private(set) var pluginParamRegistry: [String: AUParameter] = [:]

    private func registerPluginParams(prefix: String, au: AUAudioUnit) {
        guard let tree = au.parameterTree else { return }
        for p in tree.allParameters {
            pluginParamRegistry["\(prefix).\(p.address)"] = p
        }
    }

    /// Direct registry write — used by tests that synthesize an AUParameter
    /// without instantiating a full plugin. Production code should prefer
    /// `loadPlugin` / `loadBusPlugin`, which auto-register via parameterTree.
    public func registerParameter(_ param: AUParameter, forTargetID id: String) {
        pluginParamRegistry[id] = param
    }

    /// Walks `lanes`, picks out every lane whose `parameter` starts with
    /// "plugin." and matches a registered AUParameter, and writes the
    /// evaluated value to that parameter. `beatNormalized` is the project
    /// playhead in [0, 1] (lane.evaluate clamps outside that range).
    /// Lane values [0, 1] are mapped onto each parameter's [min, max].
    /// Called from Timeline.syncEngineToUI at ~30 Hz.
    public func applyPluginAutomation(lanes: [Int: [BezierAutomationLane]],
                                       beatNormalized: Double) {
        guard !pluginParamRegistry.isEmpty else { return }
        for (_, lanesForCh) in lanes {
            for lane in lanesForCh where lane.parameter.hasPrefix("plugin.") {
                guard let param = pluginParamRegistry[lane.parameter] else { continue }
                let v = lane.evaluate(at: beatNormalized)
                let range = param.maxValue - param.minValue
                let target = param.minValue + Float(v) * range
                param.setValue(target, originator: nil)
            }
        }
    }

    /// Loads an AUv3 plugin onto a channel (instrument or effect slot) and
    /// returns the instantiated unit so callers that need the specific AU —
    /// document restore applying saved state (see `setPluginStates`) — can
    /// reach it without guessing the count-derived `insertPlugins` key.
    @discardableResult
    public func loadPlugin(component: AudioComponentDescription, for channel: Int) async throws -> AUAudioUnit {
        // Guard BEFORE any slot-table access: `pluginCounts[channel]` below is
        // a raw pointer read, and Scripting hands this path unclamped channel
        // numbers (selectedChannel is user-editable there).
        guard channel >= 0, channel < kMaxChannels else {
            hostLog.error("loadPlugin: channel \(channel) out of range — refusing")
            throw AudioHostPluginError.channelOutOfRange(channel)
        }
        let isInstrument = component.componentType == kAudioUnitType_MusicDevice
        let au: AUAudioUnit
        do {
            au = try await AUAudioUnit.instantiate(with: component, options: [])

            // D-79: negotiate bus stream formats BEFORE allocation. The unit used
            // to be allocated with whatever default formats its busses carried,
            // so a mismatch with the engine's render formats surfaced as failed
            // or silently wrong renders. Every bus is pinned to the engine's
            // stereo non-interleaved float format at the engine sample rate; a
            // unit that refuses the format throws here (surfaced as a load
            // failure, D-83) rather than hosting a wrong-format unit. A unit may
            // still override the format inside its own allocation — that is its
            // prerogative — but the host now asks explicitly first.
            let sr = trackerAU?.sampleRate ?? requestedSampleRate
            if let hostFormat = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2) {
                for i in 0..<au.inputBusses.count  { try au.inputBusses[i].setFormat(hostFormat) }
                for i in 0..<au.outputBusses.count { try au.outputBusses[i].setFormat(hostFormat) }
            }
            try au.allocateRenderResources()
        } catch {
            // D-83: surface the failure instead of letting it vanish into a
            // caller's `try?` — the PluginLoadResult announcement drives
            // dialog/UI state and the status line.
            announceLoadResult(slotID: isInstrument ? "\(channel)_inst" : "channel \(channel)",
                               channel: channel, success: false,
                               message: error.localizedDescription)
            throw error
        }

        // D-84: an AUv3 instrument takes over the channel's instrument slot,
        // displacing whatever kind hosted it before (VST3/CLAP publish into
        // the same instrument slot — see `displaceInstrumentSlotOwner`).
        if isInstrument { displaceInstrumentSlotOwner(channel: channel) }
        let slot: String
        let pluginID: String
        if isInstrument {
            slot = "inst"
            pluginID = "\(channel)_inst"
        } else {
            let currentCount = Int(renderBlockWrapper?.pluginCounts[channel] ?? 0)
            slot = "\(currentCount)"
            // Slot ids come from a session-wide counter (D-85): deriving them
            // from `insertPlugins.count` made an id REUSABLE once an unload
            // shrank the dict, and reusing an id replaced a still-wired
            // plugin's dict entry under it.
            pluginID = "\(channel)_\(nextPluginSlotNumber)"
            nextPluginSlotNumber += 1
        }
        // Park any replaced AU BEFORE the dict overwrite releases it: the IO
        // thread may still be executing the old slot's block, and releasing
        // the AUAudioUnit frees the AudioUnit C internals that block reaches
        // into. The pin inside publishSlotUpdate below only parks the block
        // closure (via the immutable slot snapshot) — necessary, but not
        // sufficient on its own (see `retiredAUv3Hosts`).
        if let old = insertPlugins[pluginID] {
            retiredAUv3Hosts.append(old)
            AUv3ViewCache.shared.evict(old)
        }
        insertPlugins[pluginID] = au
        registerPluginParams(prefix: "plugin.\(channel).\(slot)", au: au)

        // Was the plugin actually wired into a slot the render path consumes?
        // Recorded for PluginRackView so a loaded-but-bypassed plugin is
        // surfaced in the UI, and used to gate PDC publication below.
        var installedForRender = false
        var inactiveReason = ""

        if let wrapper = renderBlockWrapper, channel >= 0, channel < kMaxChannels {
            if isInstrument {
                // Music devices are sources — routed in the wrapper (see
                // coreAudioRenderCallback step 2). publishInstrumentSlot pins
                // the replaced snapshot (and its block) in the append-only
                // publication list, so the IO thread can never execute a
                // freed block nor pair an old block with the new routing kind.
                wrapper.publishSlotUpdate {
                    wrapper.publishInstrumentSlot(channel,
                        block: au.internalRenderBlock, kind: .musicDevice)
                }
                installedForRender = true
            } else {
                let currentCount = Int(wrapper.pluginCounts[channel])
                if currentCount < 4 {
                    // D-85: record the chain position for unload bookkeeping
                    // — ONLY when the slot actually enters the chain. A slot
                    // rejected as chain-full never sat at this position, and a
                    // recorded position for it would be rekeyed down by later
                    // compactions onto a re-loaded plugin's slot, so unloading
                    // it then strips THAT plugin's block and params.
                    slotChainIndices[pluginID] = currentCount
                    wrapper.publishSlotUpdate {
                        wrapper.pluginBlocks[channel * 4 + currentCount] = au.internalRenderBlock
                        wrapper.pluginCounts[channel] = Int32(currentCount + 1)
                    }
                    // Honest bypass: the CoreAudio wrapper runs POST-sum, so
                    // running this chain there would cascade it over the whole
                    // mix. It is installed into the slot table and consumed by
                    // the AudioRenderNode pre-sum insert hook once it lands
                    // (ToooT_Core contract — see RenderBlockWrapper header).
                    hostLog.warning("AUv3 insert \(pluginID, privacy: .public) installed on channel \(channel) but BYPASSED until the AudioRenderNode per-channel insert hook lands")
                    if channelInsertChainsAreConsumed {
                        installedForRender = true
                    } else {
                        inactiveReason = "bypassed — per-channel inserts wait on the AudioRenderNode pre-sum hook"
                    }
                } else {
                    inactiveReason = "channel \(channel) insert chain full (4 slots) — not installed"
                    hostLog.error("Channel \(channel) insert chain full (4 slots) — \(pluginID, privacy: .public) not installed")
                }
            }
        } else {
            inactiveReason = "no render wrapper — plugin not wired into the render path"
        }
        pluginActivationStates[pluginID] = (installedForRender, inactiveReason)

        // Plugin delay compensation: query the AU's reported latency at load
        // time and publish it to the render node's per-channel PDC.
        // AUAudioUnit exposes a single `latency` property (bridged from
        // kAudioUnitProperty_Latency); there is no separate public
        // render-block-latency accessor, so this is the authoritative value.
        // Instrument slots are sources, not inserts — their latency does not
        // delay the channel's fader output and is not compensated.
        //
        // PDC honesty: publish ONLY when the insert actually processes audio
        // (`installedForRender`). A bypassed insert contributes no delay to
        // the channel's signal path, so compensating it would delay the
        // channel with nothing to align it against — a hard misalignment
        // against the rest of the mix.
        //
        // KNOWN LIMITATION: `setChannelLatency` feeds res.channelLatencies,
        // which the realtime AudioRenderNode.renderBlock consumes in its PDC
        // delay ring ONLY — renderOffline / renderOfflineConcurrent never
        // read it. Exports are therefore NOT latency-compensated, so live
        // playback and bounced audio diverge for latency-reporting inserts
        // until the rtcore pre-sum hook lands and carries PDC into the
        // offline path as well.
        if installedForRender, !isInstrument, channel >= 0, channel < kMaxChannels {
            let sr = trackerAU?.sampleRate ?? requestedSampleRate
            let latencySamples = max(0, Int((au.latency * sr).rounded()))
            channelLatencyContributions[channel, default: [:]][pluginID] = latencySamples
            publishChannelLatency(channel: channel)
        }
        // D-83: announce the real load outcome (name when the unit exposes
        // one) so the plugin browser and the rack stop assuming success.
        announceLoadResult(slotID: pluginID, channel: channel,
                           success: installedForRender || isInstrument,
                           message: installedForRender || isInstrument
                               ? (au.audioUnitName ?? "loaded")
                               : inactiveReason)
        return au
    }

    public func loadVST3Plugin(path: String, for channel: Int) {
        // Guard BEFORE any dict or slot-table access, mirroring loadCLAPPlugin:
        // the "<ch>_vst3" key this path stores would otherwise be unloadable
        // only through publishInstrumentSlot's bounds precondition.
        guard channel >= 0, channel < kMaxChannels else {
            hostLog.error("loadVST3Plugin: channel \(channel) out of range — refusing")
            return
        }
        // Refuse to wire the render block until the JUCE/Steinberg SDK is vendored.
        // The stub path must not replace an already-installed AUv3 instrument slot
        // with an inert passthrough.
        guard VST3Host.sdkAvailable else {
            hostLog.error("VST3 SDK not vendored — cannot load \(path). Use AUv3 plugins instead.")
            announceLoadResult(slotID: "\(channel)_vst3", channel: channel,
                               success: false, message: "VST3 SDK not vendored")
            return
        }

        let vst3 = VST3Host()
        do {
            try vst3.loadPlugin(atPath: path)
        } catch {
            hostLog.error("Failed to load VST3 plugin at path \(path): \(error.localizedDescription)")
            announceLoadResult(slotID: "\(channel)_vst3", channel: channel,
                               success: false, message: error.localizedDescription)
            return
        }

        guard vst3.isLoaded else {
            hostLog.error("VST3 plugin at \(path) reported !isLoaded — skipping render-block wiring")
            announceLoadResult(slotID: "\(channel)_vst3", channel: channel,
                               success: false, message: "plugin reported !isLoaded")
            return
        }

        let pluginID = "\(channel)_vst3"
        // D-84: a VST3 load publishes into the channel's INSTRUMENT slot, so
        // it displaces the previous owner of that slot (AUv3 instrument or a
        // prior VST3/CLAP) — parked, de-registered and de-activated before
        // the new block is published, so a displaced AUv3's rack entry no
        // longer claims to be live.
        displaceInstrumentSlotOwner(channel: channel)
        vst3Plugins[pluginID] = vst3

        if let wrapper = renderBlockWrapper, channel >= 0, channel < kMaxChannels {
            let block: AUInternalRenderBlock = { actionFlags, timestamp, frameCount, outputBusNumber, outputData, renderEvent, pullInputBlock in
                let bufList = UnsafeMutableAudioBufferListPointer(outputData)
                if bufList.count >= 2,
                   let dstL = bufList[0].mData?.assumingMemoryBound(to: Float.self),
                   let dstR = bufList[1].mData?.assumingMemoryBound(to: Float.self) {
                    vst3.processAudioBufferL(dstL, bufferR: dstR, frames: Int32(frameCount))
                }
                return noErr
            }
            // VST3 hosts process in place — an honest master-insert placement
            // (see InstrumentSlotKind.inPlaceProcessor). No latency API is
            // exposed by VST3Host yet; PDC for VST3 is future work.
            wrapper.publishSlotUpdate {
                wrapper.publishInstrumentSlot(channel,
                    block: block, kind: .inPlaceProcessor)
            }
            // D-84: the same activation bookkeeping the AUv3 paths keep.
            pluginActivationStates[pluginID] = (true, "")
            announceLoadResult(slotID: pluginID, channel: channel,
                               success: true,
                               message: (path as NSString).lastPathComponent)
        } else {
            pluginActivationStates[pluginID] =
                (false, "no render wrapper — plugin not wired into the render path")
            announceLoadResult(slotID: pluginID, channel: channel,
                               success: false,
                               message: "no render wrapper — plugin not wired into the render path")
        }
    }

    /// Loads a CLAP plugin onto a channel's instrument slot. Unlike VST3, CLAP is
    /// always available (BSD-licensed, no SDK gate) — if `CLAPPluginInstance` fails
    /// to instantiate we simply report and return.
    /// Loads an AUv3 effect onto an aux bus's insert chain. Up to 4 slots per bus.
    /// Bus inserts run between per-channel mixing (in AudioRenderNode) and the master
    /// sum (in RenderBlockWrapper), so they operate on the bus's unmastered audio.
    /// Returns the instantiated unit for document restore (see `setPluginStates`).
    @discardableResult
    public func loadBusPlugin(component: AudioComponentDescription, busIndex: Int) async throws -> AUAudioUnit {
        // Guard BEFORE any slot-table access, mirroring loadPlugin: Scripting
        // hands this path unclamped bus numbers.
        guard busIndex >= 0, busIndex < kAuxBusCount else {
            hostLog.error("loadBusPlugin: bus \(busIndex) out of range — refusing")
            throw AudioHostPluginError.busOutOfRange(busIndex)
        }
        let au: AUAudioUnit
        do {
            au = try await AUAudioUnit.instantiate(with: component, options: [])
            // D-79: same pre-allocation format negotiation as loadPlugin —
            // the engine's stereo float format at the engine sample rate.
            let sr = trackerAU?.sampleRate ?? requestedSampleRate
            if let hostFormat = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2) {
                for i in 0..<au.inputBusses.count  { try au.inputBusses[i].setFormat(hostFormat) }
                for i in 0..<au.outputBusses.count { try au.outputBusses[i].setFormat(hostFormat) }
            }
            try au.allocateRenderResources()
        } catch {
            // D-83: surface the failure (see loadPlugin's note).
            announceLoadResult(slotID: "bus\(busIndex)", channel: busIndex,
                               success: false, message: error.localizedDescription)
            throw error
        }

        // Slot id from the session-wide counter (D-85 — see loadPlugin's note
        // on why `insertPlugins.count` stopped being the id source).
        let pluginID = "bus\(busIndex)_\(nextPluginSlotNumber)"
        nextPluginSlotNumber += 1
        // Count-derived id — never collides with an existing entry, so no
        // replaced AU to park (see the loadPlugin note on key collisions).
        insertPlugins[pluginID] = au

        if let wrapper = renderBlockWrapper {
            let currentCount = Int(wrapper.busPluginCounts[busIndex])
            if currentCount < 4 {
                registerPluginParams(prefix: "plugin.bus.\(busIndex).\(currentCount)", au: au)
                // D-85: record the chain position for unload bookkeeping.
                slotChainIndices[pluginID] = currentCount
                wrapper.publishSlotUpdate {
                    wrapper.busInsertBlocks[busIndex * 4 + currentCount] = au.internalRenderBlock
                    wrapper.busPluginCounts[busIndex] = Int32(currentCount + 1)
                }
                // Bus inserts ARE consumed by the CoreAudio wrapper (step 3 of
                // coreAudioRenderCallback), so they are genuinely active.
                pluginActivationStates[pluginID] = (true, "")
                // D-82: bus inserts are latency-compensated by the wrapper's
                // per-bus PDC (see `publishBusLatency` and the RenderBlockWrapper
                // PDC block) — query the AU's reported latency and record this
                // slot's contribution. The residual-vs-master split is
                // recomputed on every load/unload.
                let sr = trackerAU?.sampleRate ?? requestedSampleRate
                let latencySamples = max(0, Int((au.latency * sr).rounded()))
                busLatencyContributions[busIndex, default: [:]][pluginID] = latencySamples
                publishBusLatency()
            } else {
                pluginActivationStates[pluginID] =
                    (false, "bus \(busIndex) insert chain full (4 slots) — not installed")
            }
        } else {
            pluginActivationStates[pluginID] =
                (false, "no render wrapper — plugin not wired into the render path")
        }
        let busActive = pluginActivationStates[pluginID]?.active ?? false
        announceLoadResult(slotID: pluginID, channel: busIndex, success: busActive,
                           message: busActive
                               ? (au.audioUnitName ?? "loaded")
                               : (pluginActivationStates[pluginID]?.reason ?? "not wired"))
        return au
    }

    public func loadCLAPPlugin(info: CLAPPluginInfo, for channel: Int) {
        guard channel >= 0, channel < kMaxChannels else {
            hostLog.error("loadCLAPPlugin: channel \(channel) out of range — refusing")
            return
        }
        let sr = trackerAU?.sampleRate ?? 44100
        guard let instance = CLAPPluginInstance(info: info, sampleRate: sr, maxFrames: 4096) else {
            hostLog.error("Failed to instantiate CLAP plugin \(info.pluginID) at \(info.bundlePath)")
            announceLoadResult(slotID: "\(channel)_clap", channel: channel,
                               success: false,
                               message: "failed to instantiate \(info.name)")
            return
        }

        let pluginID = "\(channel)_clap"
        // D-84: a CLAP load publishes into the channel's INSTRUMENT slot, so
        // it displaces the previous owner (AUv3 instrument / prior VST3 or
        // CLAP) with the same bookkeeping the VST3 path applies.
        displaceInstrumentSlotOwner(channel: channel)
        clapPlugins[pluginID] = instance

        if let wrapper = renderBlockWrapper, channel >= 0, channel < kMaxChannels {
            let block: AUInternalRenderBlock = { _, _, frameCount, _, outputData, _, _ in
                let bufList = UnsafeMutableAudioBufferListPointer(outputData)
                if bufList.count >= 2,
                   let dstL = bufList[0].mData?.assumingMemoryBound(to: Float.self),
                   let dstR = bufList[1].mData?.assumingMemoryBound(to: Float.self) {
                    instance.process(bufferL: dstL, bufferR: dstR, frames: frameCount)
                }
                return noErr
            }
            // CLAP instances process in place — an honest master-insert
            // placement (see InstrumentSlotKind.inPlaceProcessor). The CLAP
            // latency port is not read by CLAPHost yet; PDC for CLAP is
            // future work.
            wrapper.publishSlotUpdate {
                wrapper.publishInstrumentSlot(channel,
                    block: block, kind: .inPlaceProcessor)
            }
            // D-84: the same activation bookkeeping the AUv3/VST3 paths keep.
            pluginActivationStates[pluginID] = (true, "")
            announceLoadResult(slotID: pluginID, channel: channel,
                               success: true, message: info.name)
        } else {
            pluginActivationStates[pluginID] =
                (false, "no render wrapper — plugin not wired into the render path")
            announceLoadResult(slotID: pluginID, channel: channel,
                               success: false,
                               message: "no render wrapper — plugin not wired into the render path")
        }
    }

    // MARK: Plugin unload / evict (D-85)

    /// Removes any previous owner of channel `channel`'s INSTRUMENT slot —
    /// the one RT slot every instrument kind publishes into — parking the
    /// replaced host so the IO thread can never execute a freed block, and
    /// clearing its rack/activation/parameter bookkeeping. Called at the top
    /// of every instrument-slot load (AUv3, VST3, CLAP), BEFORE the new
    /// block is published.
    private func displaceInstrumentSlotOwner(channel: Int) {
        let instKey = "\(channel)_inst"
        if let old = insertPlugins[instKey] {
            retiredAUv3Hosts.append(old)
            AUv3ViewCache.shared.evict(old)
            insertPlugins.removeValue(forKey: instKey)
            pluginActivationStates.removeValue(forKey: instKey)
            unregisterPluginParams(prefix: "plugin.\(channel).inst.")
        }
        let vst3Key = "\(channel)_vst3"
        if let old = vst3Plugins[vst3Key] {
            retiredVST3Hosts.append(old)
            vst3Plugins.removeValue(forKey: vst3Key)
            pluginActivationStates.removeValue(forKey: vst3Key)
        }
        let clapKey = "\(channel)_clap"
        if let old = clapPlugins[clapKey] {
            retiredCLAPInstances.append(old)
            clapPlugins.removeValue(forKey: clapKey)
            pluginActivationStates.removeValue(forKey: clapKey)
        }
    }

    /// Drops every registered automation parameter under `prefix`
    /// ("plugin.<ch>.<slot>." / "plugin.<ch>.inst." / "plugin.bus.<b>.<n>.") —
    /// the registry must not keep writing into a parameter tree whose owner
    /// the render path no longer holds.
    private func unregisterPluginParams(prefix: String) {
        pluginParamRegistry = pluginParamRegistry.filter { !$0.key.hasPrefix(prefix) }
    }

    /// Rewrites the automation registry keys of one insert chain after an
    /// unload compacts it: slot k's parameters were registered under
    /// `prefixBase.<k>.` and now live at `prefixBase.<newK>.` — without the
    /// re-key, automation lanes written against the moved slots would target
    /// stale (never-again-hit) registry keys.
    private func rekeyPluginParams(prefixBase: String, from oldSlot: Int, to newSlot: Int) {
        let oldPrefix = "\(prefixBase).\(oldSlot)."
        let newPrefix = "\(prefixBase).\(newSlot)."
        var updated: [String: AUParameter] = [:]
        for (key, param) in pluginParamRegistry {
            if key.hasPrefix(oldPrefix) {
                updated[newPrefix + key.dropFirst(oldPrefix.count)] = param
            } else {
                updated[key] = param
            }
        }
        pluginParamRegistry = updated
    }

    /// Unloads the plugin slot `id` (the same keys the load paths and the
    /// rack use: "<ch>_<n>", "<ch>_inst", "bus<b>_<n>", "<ch>_vst3",
    /// "<ch>_clap"). Disposes the host — parked, never freed under a running
    /// IO thread — removes its rack entry (the rack snapshots these dicts),
    /// republishes the RT slot tables so the render path stops executing it,
    /// drops its parameter registry entries and its PDC contribution, and
    /// evicts its cached native UI view. Returns false when no such slot is
    /// loaded.
    ///
    /// Chain compaction: the AUv3 effect/bus slot tables are read under the
    /// publication seqlock, so a removal rewrites the chain's remaining
    /// blocks and the count inside ONE `publishSlotUpdate` — a reader that
    /// validates the epoch sees a coherent generation. A reader that read
    /// the count just before compaction can still execute the shifted chain
    /// for one block (a parked AU's block, never freed memory): a one-block
    /// transient, the same grace class the retire lists exist for.
    @discardableResult
    public func unloadPlugin(id: String) -> Bool {
        guard let parsed = Self.parsePluginKey(id) else {
            hostLog.error("unloadPlugin: unknown slot id \(id, privacy: .public)")
            return false
        }
        let index = parsed.index
        switch parsed.kind {
        case .auv3Instrument:
            let key = "\(index)_inst"
            guard let au = insertPlugins[key] else { return false }
            retiredAUv3Hosts.append(au)
            AUv3ViewCache.shared.evict(au)
            insertPlugins.removeValue(forKey: key)
            pluginActivationStates.removeValue(forKey: key)
            unregisterPluginParams(prefix: "plugin.\(index).inst.")
            // Publish an empty slot ONLY when no VST3/CLAP displaced this
            // instrument and now owns the RT slot — clearing the slot then
            // would silently unload the displacing plugin too.
            if vst3Plugins["\(index)_vst3"] == nil && clapPlugins["\(index)_clap"] == nil,
               let wrapper = renderBlockWrapper {
                wrapper.publishSlotUpdate {
                    wrapper.publishInstrumentSlot(index, block: nil, kind: .empty)
                }
            }
            announceLoadResult(slotID: key, channel: index,
                               success: true, message: "unloaded")

        case .vst3:
            let key = "\(index)_vst3"
            guard let host = vst3Plugins[key] else { return false }
            retiredVST3Hosts.append(host)
            vst3Plugins.removeValue(forKey: key)
            pluginActivationStates.removeValue(forKey: key)
            if let wrapper = renderBlockWrapper {
                wrapper.publishSlotUpdate {
                    wrapper.publishInstrumentSlot(index, block: nil, kind: .empty)
                }
            }
            announceLoadResult(slotID: key, channel: index,
                               success: true, message: "unloaded")

        case .clap:
            let key = "\(index)_clap"
            guard let instance = clapPlugins[key] else { return false }
            retiredCLAPInstances.append(instance)
            clapPlugins.removeValue(forKey: key)
            pluginActivationStates.removeValue(forKey: key)
            if let wrapper = renderBlockWrapper {
                wrapper.publishSlotUpdate {
                    wrapper.publishInstrumentSlot(index, block: nil, kind: .empty)
                }
            }
            announceLoadResult(slotID: key, channel: index,
                               success: true, message: "unloaded")

        case .auv3Effect:
            guard let au = insertPlugins[id], index >= 0, index < kMaxChannels else { return false }
            retiredAUv3Hosts.append(au)
            AUv3ViewCache.shared.evict(au)
            insertPlugins.removeValue(forKey: id)
            pluginActivationStates.removeValue(forKey: id)
            let pos = slotChainIndices[id]
            if let pos {
                unregisterPluginParams(prefix: "plugin.\(index).\(pos).")
                channelLatencyContributions[index]?[id] = nil
                publishChannelLatency(channel: index)
            }
            slotChainIndices.removeValue(forKey: id)
            // Compact the channel's insert chain: shift every block after the
            // removed position down one, publish under the seqlock. A slot
            // without a recorded chain position (loaded while the chain was
            // full, or no wrapper at load time) never sat in the chain, so
            // the dict cleanup above is the whole unload.
            if let pos, let wrapper = renderBlockWrapper {
                let count = Int(wrapper.pluginCounts[index])
                if pos < count {
                    wrapper.publishSlotUpdate {
                        for p in pos..<(count - 1) {
                            wrapper.pluginBlocks[index * 4 + p] = wrapper.pluginBlocks[index * 4 + p + 1]
                        }
                        wrapper.pluginBlocks[index * 4 + count - 1] = nil
                        wrapper.pluginCounts[index] = Int32(count - 1)
                    }
                    // Re-key the moved slots' registry entries + chain
                    // positions (collect first — the map is mutated below).
                    let moved = slotChainIndices
                        .filter { $0.key.hasPrefix("\(index)_") && $0.value > pos }
                    for (otherID, otherPos) in moved {
                        rekeyPluginParams(prefixBase: "plugin.\(index)",
                                          from: otherPos, to: otherPos - 1)
                        slotChainIndices[otherID] = otherPos - 1
                    }
                }
            }
            announceLoadResult(slotID: id, channel: index,
                               success: true, message: "unloaded")

        case .auv3Bus:
            guard let au = insertPlugins[id], index >= 0, index < kAuxBusCount else { return false }
            retiredAUv3Hosts.append(au)
            AUv3ViewCache.shared.evict(au)
            insertPlugins.removeValue(forKey: id)
            pluginActivationStates.removeValue(forKey: id)
            let pos = slotChainIndices[id]
            if let pos {
                unregisterPluginParams(prefix: "plugin.bus.\(index).\(pos).")
                busLatencyContributions[index]?[id] = nil
                publishBusLatency()
            }
            slotChainIndices.removeValue(forKey: id)
            if let pos, let wrapper = renderBlockWrapper {
                let count = Int(wrapper.busPluginCounts[index])
                if pos < count {
                    wrapper.publishSlotUpdate {
                        for p in pos..<(count - 1) {
                            wrapper.busInsertBlocks[index * 4 + p] = wrapper.busInsertBlocks[index * 4 + p + 1]
                        }
                        wrapper.busInsertBlocks[index * 4 + count - 1] = nil
                        wrapper.busPluginCounts[index] = Int32(count - 1)
                    }
                    let moved = slotChainIndices
                        .filter { $0.key.hasPrefix("bus\(index)_") && $0.value > pos }
                    for (otherID, otherPos) in moved {
                        rekeyPluginParams(prefixBase: "plugin.bus.\(index)",
                                          from: otherPos, to: otherPos - 1)
                        slotChainIndices[otherID] = otherPos - 1
                    }
                }
            }
            announceLoadResult(slotID: id, channel: index,
                               success: true, message: "unloaded")
        }
        return true
    }

    /// Decodes a slot key into its channel (or bus index) and hosting kind.
    /// The key grammar is owned by the load paths: "<ch>_<n>" (AUv3 effect),
    /// "<ch>_inst" (AUv3 instrument), "bus<b>_<n>" (bus insert), "<ch>_vst3",
    /// "<ch>_clap", plus the fixed master keys "StereoWide" / "ProReverb"
    /// (those never enter the manifest — they are recreated by `setup()`).
    private static func parsePluginKey(_ key: String) -> (index: Int, kind: HostedPluginKind)? {
        if key.hasPrefix("bus") {
            guard let us = key.firstIndex(of: "_"),
                  let b = Int(key[key.index(key.startIndex, offsetBy: 3)..<us]) else { return nil }
            return (b, .auv3Bus)
        }
        guard let us = key.firstIndex(of: "_"),
              let ch = Int(key[key.startIndex..<us]) else { return nil }
        let slot = String(key[key.index(after: us)...])
        if slot == "inst" { return (ch, .auv3Instrument) }
        if slot == "vst3" { return (ch, .vst3) }
        if slot == "clap" { return (ch, .clap) }
        return (ch, .auv3Effect)
    }

    public func getPluginStates() -> [String: Data] {
        var states: [String: Data] = [:]
        var manifest: [HostedPluginDescriptor] = []
        for (id, au) in insertPlugins {
            if let state = au.fullStateForDocument,
               let data = try? PropertyListSerialization.data(fromPropertyList: state, format: .xml, options: 0) {
                states[id] = data
            }
            // D-34: persist everything needed to re-create the slot, not
            // just its parameter state — state alone is dead data because
            // nothing re-instantiates the AU before setPluginStates runs.
            if let parsed = Self.parsePluginKey(id) {
                let cd = au.componentDescription
                manifest.append(HostedPluginDescriptor(
                    id: id, channel: parsed.index, kind: parsed.kind,
                    componentType: cd.componentType,
                    componentSubType: cd.componentSubType,
                    componentManufacturer: cd.componentManufacturer,
                    vst3Path: nil, clapBundlePath: nil, clapPluginID: nil))
            }
        }
        // VST3 slots are not manifested: VST3Host exposes no loaded-path
        // accessor yet and the SDK gate makes every load fail anyway (see
        // docs/PLUGINS.md). Re-add here when VST3Host records its path.
        for (id, instance) in clapPlugins {
            if let parsed = Self.parsePluginKey(id) {
                manifest.append(HostedPluginDescriptor(
                    id: id, channel: parsed.index, kind: .clap,
                    componentType: nil, componentSubType: nil, componentManufacturer: nil,
                    vst3Path: nil,
                    clapBundlePath: instance.info.bundlePath,
                    clapPluginID: instance.info.pluginID))
            }
        }
        // Reserved manifest key rides the same [String: Data] bag as plugin
        // state: MADWriter base64-encodes every TOOO value and MADParser
        // hands every non-"transport" key back as opaque Data, so no format
        // change is needed. See docs/PLUGINS.md for the key grammar.
        if !manifest.isEmpty, let data = try? JSONEncoder().encode(manifest) {
            states["pluginManifest"] = data
        }
        if let sw = stereoWideAU, let state = sw.fullStateForDocument, let data = try? PropertyListSerialization.data(fromPropertyList: state, format: .xml, options: 0) {
            states["StereoWide"] = data
        }
        if let rv = reverbAU, let state = rv.fullStateForDocument, let data = try? PropertyListSerialization.data(fromPropertyList: state, format: .xml, options: 0) {
            states["ProReverb"] = data
        }
        return states
    }

    /// Restores saved plugin state. Slots already loaded in this session get
    /// their state applied by id (fast path); slots the document names that
    /// this session has NOT loaded are re-instantiated from the
    /// "pluginManifest" descriptor FIRST and their state is applied to the
    /// freshly created unit — that re-instantiation is what makes saved
    /// plugin state survive a process restart instead of being dead data.
    /// Re-instantiation is asynchronous (AUv3 `instantiate` is), so restored
    /// slots come up moments after the document itself does.
    public func setPluginStates(_ states: [String: Data]) {
        var states = states
        let manifestData = states.removeValue(forKey: "pluginManifest")
        for (id, au) in insertPlugins {
            if let data = states[id],
               let state = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
                au.fullStateForDocument = state
            }
        }
        if let sw = stereoWideAU, let data = states["StereoWide"], let state = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            sw.fullStateForDocument = state
        }
        if let rv = reverbAU, let data = states["ProReverb"], let state = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            rv.fullStateForDocument = state
        }

        guard let manifestData,
              let manifest = try? JSONDecoder().decode([HostedPluginDescriptor].self, from: manifestData)
        else { return }
        // Only re-create slots this session does not already hold: a
        // same-session reload hits the by-id fast path above with the live
        // unit, and re-instantiating a loaded slot would park the working AU
        // and publish a duplicate over it.
        let pending = manifest.filter { desc in
            switch desc.kind {
            case .auv3Instrument:
                return insertPlugins["\(desc.channel)_inst"] == nil
            case .auv3Effect:
                return !insertPlugins.keys.contains {
                    $0.hasPrefix("\(desc.channel)_") && $0 != "\(desc.channel)_inst"
                }
            case .auv3Bus:
                return !insertPlugins.keys.contains { $0.hasPrefix("bus\(desc.channel)_") }
            case .vst3:
                return vst3Plugins["\(desc.channel)_vst3"] == nil
            case .clap:
                return clapPlugins["\(desc.channel)_clap"] == nil
            }
        }
        guard !pending.isEmpty else { return }
        Task { @MainActor in
            for desc in pending {
                func applyState(to au: AUAudioUnit) {
                    guard let data = states[desc.id],
                          let state = try? PropertyListSerialization.propertyList(
                            from: data, options: [], format: nil) as? [String: Any] else { return }
                    au.fullStateForDocument = state
                }
                switch desc.kind {
                case .auv3Instrument, .auv3Effect:
                    let cd = AudioComponentDescription(
                        componentType: desc.componentType ?? 0,
                        componentSubType: desc.componentSubType ?? 0,
                        componentManufacturer: desc.componentManufacturer ?? 0,
                        componentFlags: 0, componentFlagsMask: 0)
                    do {
                        let au = try await self.loadPlugin(component: cd, for: desc.channel)
                        applyState(to: au)
                    } catch {
                        hostLog.error("plugin restore: failed to re-instantiate \(desc.id, privacy: .public) — \(error.localizedDescription)")
                    }
                case .auv3Bus:
                    let cd = AudioComponentDescription(
                        componentType: desc.componentType ?? 0,
                        componentSubType: desc.componentSubType ?? 0,
                        componentManufacturer: desc.componentManufacturer ?? 0,
                        componentFlags: 0, componentFlagsMask: 0)
                    do {
                        let au = try await self.loadBusPlugin(component: cd, busIndex: desc.channel)
                        applyState(to: au)
                    } catch {
                        hostLog.error("plugin restore: failed to re-instantiate bus slot \(desc.id, privacy: .public) — \(error.localizedDescription)")
                    }
                case .vst3:
                    // VST3Host carries no state API yet — restore reinstates
                    // the plugin; its parameters come back at defaults.
                    if let path = desc.vst3Path {
                        self.loadVST3Plugin(path: path, for: desc.channel)
                    }
                case .clap:
                    // CLAPPluginInfo exposes no public memberwise initializer,
                    // so restore matches the saved (bundle, plugin id) against
                    // the freshly discovered plugin list and loads with the
                    // discovered descriptor. CLAP state save/load waits on the
                    // host's state extension (docs/PLUGINS.md) — the plugin is
                    // reinstated with default parameters.
                    if let bundle = desc.clapBundlePath, let pluginID = desc.clapPluginID,
                       let info = clapHost.availablePlugins.first(where: {
                           $0.bundlePath == bundle && $0.pluginID == pluginID }) {
                        self.loadCLAPPlugin(info: info, for: desc.channel)
                    } else {
                        hostLog.warning("plugin restore: CLAP plugin \(desc.id, privacy: .public) not found in the discovered plugin list — skipped")
                    }
                }
            }
        }
    }

    // MARK: Live recording (uses AVAudioEngine input tap — separate from tracker engine)

    private let recordBufferL = AtomicRingBuffer<Float>(capacity: 262144)
    private let recordBufferR = AtomicRingBuffer<Float>(capacity: 262144)
    /// D-59 liveness latch for the input tap: the tap's closure dereferences
    /// raw Unmanaged pointers to the record rings, so it must refuse to run
    /// once the host (or the recording session) is gone. Raised in
    /// `beginRecording` before the tap is installed, dropped in
    /// `stopRecording` and in deinit BEFORE the tap is removed.
    private let recorderLive = LivenessLatch()

    /// Reference box for the D-59 latch. The tap reads the flag through
    /// `Unmanaged`, which only accepts class instances — the stdlib
    /// `Atomic<Bool>` is a value type — so the atomic lives inside a final
    /// class whose address is stable for the host's lifetime.
    private final class LivenessLatch: Sendable {
        let flag = Atomic<Bool>(false)
    }
    /// Drain task for the current recording. Owns the ring→PlaybackState pump,
    /// the hardware-rate→project-rate conversion, and the final commit
    /// (`finalizeRecording`). `startRecording` awaits its predecessor's
    /// completion before clearing state, so exactly one drain task touches the
    /// capture buffers at a time.
    private var recorderDrainTask: Task<Void, Never>? = nil
    /// Synchronous start-in-flight latch, MainActor-only. `state.isRecording`
    /// is only set inside `beginRecording`, after the permission prompt and
    /// the predecessor-drain awaits — two rapid `startRecording` calls would
    /// BOTH pass the `!state.isRecording` guard and both reach
    /// `beginRecording`, double-installing the input tap and putting two
    /// producers on the SPSC capture rings. The latch is set synchronously in
    /// `startRecording` and handed off to `isRecording` (or cleared on
    /// failure) in the same MainActor job that runs `beginRecording`, so
    /// there is never an unsynchronized window.
    private var recordingStartInFlight = false

    /// "Equation-Grade" Firewall. Zero ARC, zero objects, strictly raw pointers.
    /// This struct is passed by value into the tap closure to stop the System Trap.
    public struct AudioTapFirewall: @unchecked Sendable {
        let rbL: UnsafeMutableRawPointer
        let rbR: UnsafeMutableRawPointer
        /// Unmanaged pointer to the recorder's `LivenessLatch` box (D-59):
        /// the tap checks its flag BEFORE dereferencing the ring pointers,
        /// so a tap that outlives its recording session (or the host itself)
        /// returns instead of touching freed storage.
        let live: UnsafeMutableRawPointer
    }

    public func startRecording(state: PlaybackState) {
        // Re-entrant start while a recording is live would await the still-
        // running drain task below (which loops on isRecording) forever.
        guard !state.isRecording else { return }
        // Latch synchronously BEFORE any await: the isRecording flag is only
        // raised inside beginRecording, so without this a second rapid start
        // would pass the guard above and race this one into beginRecording.
        guard !recordingStartInFlight else { return }
        recordingStartInFlight = true
        Task { [weak self] in
            // Mic permission is requested on the record flow, not buried in
            // setup — a denial must surface here, not as silent capture of
            // 0.0 samples.
            guard await AVAudioApplication.requestRecordPermission() else {
                self?.recordingStartInFlight = false
                state.showStatus("Microphone access denied — enable it in System Settings → Privacy & Security → Microphone")
                return
            }
            guard let self else { return }
            // The previous recording's drain task may still be running its
            // final flush + take commit. Await it BEFORE clearing the working
            // buffers so a quick stop→start can't cross-contaminate sessions.
            await self.recorderDrainTask?.value
            // Same MainActor job as beginRecording, no suspension in between:
            // releasing the latch and raising state.isRecording is atomic
            // with respect to other MainActor code.
            self.recordingStartInFlight = false
            self.beginRecording(state: state)
        }
    }

    /// Rate-conversion state for the capture drain task. Not thread-safe by
    /// itself — confined to the single drain task, so `@unchecked Sendable`
    /// is honest (mirrors `AudioTapFirewall`).
    private struct RecordingRateConverter: @unchecked Sendable {
        let converter: AVAudioConverter
        let inFormat:   AVAudioFormat
        let outFormat:  AVAudioFormat
        let tapChannels: Int
        let tapRate:     Double
        let projectRate: Double
    }

    private func beginRecording(state: PlaybackState) {
        if avEngine == nil { avEngine = AVAudioEngine() }
        guard let avEngine = avEngine else { return }

        let inputNode = avEngine.inputNode
        let format    = inputNode.outputFormat(forBus: 0)   // hardware rate (typically 48 kHz)
        state.recordedSamplesL.removeAll()
        state.recordedSamplesR.removeAll()
        state.isRecording = true

        while recordBufferL.pop() != nil {}
        while recordBufferR.pop() != nil {}

        // D-59: raise the tap's liveness latch BEFORE the tap is installed,
        // so a tap block never observes it false while the session is live.
        recorderLive.flag.store(true, ordering: .releasing)
        let firewall = AudioTapFirewall(
            rbL: Unmanaged.passUnretained(recordBufferL).toOpaque(),
            rbR: Unmanaged.passUnretained(recordBufferR).toOpaque(),
            live: Unmanaged.passUnretained(recorderLive).toOpaque()
        )

        let tapBlock: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void = { [firewall] buffer, _ in
            let f = Int(buffer.frameLength)
            guard f > 0, let channelData = buffer.floatChannelData else { return }
            // D-59: refuse once the recording session or the host is gone —
            // the ring pointers behind the firewall are unretained.
            guard Unmanaged<LivenessLatch>.fromOpaque(firewall.live)
                .takeUnretainedValue().flag.load(ordering: .acquiring) else { return }
            let rbL = Unmanaged<AtomicRingBuffer<Float>>.fromOpaque(firewall.rbL).takeUnretainedValue()
            let rbR = Unmanaged<AtomicRingBuffer<Float>>.fromOpaque(firewall.rbR).takeUnretainedValue()
            let lSrc = channelData[0]
            let rSrc = buffer.format.channelCount > 1 ? channelData[1] : lSrc
            for i in 0..<f {
                _ = rbL.push(lSrc[i])
                _ = rbR.push(rSrc[i])
            }
        }
        // Frame count for the tap callback, NOT kMaxChannels (256 — a CHANNEL
        // constant was being used as a buffer size, yielding ~5 ms callbacks).
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: format, block: tapBlock)

        do { try avEngine.start() }
        catch {
            inputNode.removeTap(onBus: 0)
            state.isRecording = false
            hostLog.error("Recording: AVAudioEngine.start failed — \(error.localizedDescription)")
            state.showStatus("Recording failed: \(error.localizedDescription)")
            return
        }

        // The tap runs at the hardware rate; takes are stored/played at the
        // project rate. Convert in the drain task (background, allocation is
        // fine there — the audio-thread tap itself stays allocation-free and
        // only pushes into the lock-free ring buffers).
        let projectRate = trackerAU?.sampleRate ?? requestedSampleRate
        var rateConverter: RecordingRateConverter? = nil
        if format.sampleRate != projectRate {
            guard let outFormat = AVAudioFormat(standardFormatWithSampleRate: projectRate,
                                                channels: format.channelCount),
                  let conv = try? AVAudioConverter(from: format, to: outFormat) else {
                inputNode.removeTap(onBus: 0)
                avEngine.stop()
                recorderLive.flag.store(false, ordering: .releasing)
                state.isRecording = false
                hostLog.error("Recording: no converter \(format.sampleRate) Hz → \(projectRate) Hz")
                state.showStatus("Recording failed: cannot convert input \(Int(format.sampleRate)) Hz → \(Int(projectRate)) Hz")
                return
            }
            rateConverter = RecordingRateConverter(
                converter: conv, inFormat: format, outFormat: outFormat,
                tapChannels: Int(format.channelCount),
                tapRate: format.sampleRate, projectRate: projectRate)
        }

        recorderDrainTask = Task.detached(priority: .userInitiated) { [weak self, firewall, rateConverter, weak state] in
            let rbL = Unmanaged<AtomicRingBuffer<Float>>.fromOpaque(firewall.rbL).takeUnretainedValue()
            let rbR = Unmanaged<AtomicRingBuffer<Float>>.fromOpaque(firewall.rbR).takeUnretainedValue()

            // Pop one chunk of hardware-rate samples out of the ring buffers,
            // convert it to the project rate, and append. The rate converter
            // carries stream state between chunks, so chunks must flow through
            // it in order — which this single task guarantees.
            func drainAndAppend(to state: PlaybackState) async {
                var newL = [Float]()
                var newR = [Float]()
                while let l = rbL.pop() { newL.append(l) }
                while let r = rbR.pop() { newR.append(r) }
                guard !newL.isEmpty else { return }

                guard let rc = rateConverter else {
                    // Already at project rate — append as-is.
                    await MainActor.run {
                        state.recordedSamplesL.append(contentsOf: newL)
                        state.recordedSamplesR.append(contentsOf: newR)
                    }
                    return
                }
                let n = newL.count
                guard let inBuf = AVAudioPCMBuffer(pcmFormat: rc.inFormat, frameCapacity: AVAudioFrameCount(n)) else { return }
                inBuf.frameLength = AVAudioFrameCount(n)
                if let ch = inBuf.floatChannelData {
                    newL.withUnsafeBufferPointer { lp in
                        if let base = lp.baseAddress { memcpy(ch[0], base, n * MemoryLayout<Float>.size) }
                    }
                    if rc.tapChannels > 1 {
                        newR.withUnsafeBufferPointer { rp in
                            if let base = rp.baseAddress { memcpy(ch[1], base, min(n, newR.count) * MemoryLayout<Float>.size) }
                        }
                    }
                }
                let outCap = AVAudioFrameCount((Double(n) * rc.projectRate / rc.tapRate).rounded(.up)) + 1024
                guard let outBuf = AVAudioPCMBuffer(pcmFormat: rc.outFormat, frameCapacity: outCap) else { return }
                var delivered = false
                let status = rc.converter.convert(to: outBuf, error: nil) { _, outStatus in
                    if delivered { outStatus.pointee = .noDataNow; return nil }  // keep the stream open across chunks
                    delivered = true
                    outStatus.pointee = .haveData
                    return inBuf
                }
                let outFrames = Int(outBuf.frameLength)
                guard status != .error, outFrames > 0, let och = outBuf.floatChannelData else { return }
                let lOut = Array(UnsafeBufferPointer(start: och[0], count: outFrames))
                // Mono input was duplicated into both rings; keep R == L after conversion.
                let rOut = rc.tapChannels > 1
                    ? Array(UnsafeBufferPointer(start: och[1], count: outFrames))
                    : lOut
                await MainActor.run {
                    state.recordedSamplesL.append(contentsOf: lOut)
                    state.recordedSamplesR.append(contentsOf: rOut)
                }
            }

            while let s = state, await s.isRecording {
                await drainAndAppend(to: s)
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            // Final flush: the tap may have pushed a last chunk between the
            // loop's last poll and the engine stop. Then hand off to the
            // take/instrument commit with the FULL capture in place.
            if let s = state {
                await drainAndAppend(to: s)
                await MainActor.run { [weak self] in
                    self?.finalizeRecording(state: s)
                }
            }
        }
    }

    public func stopRecording(state: PlaybackState) {
        guard let avEngine = avEngine else { return }
        // D-59: drop the tap's liveness latch first — a tap block that has
        // not yet entered returns instead of pushing into the rings behind
        // an engine that is about to stop.
        recorderLive.flag.store(false, ordering: .releasing)
        avEngine.inputNode.removeTap(onBus: 0)
        avEngine.stop()
        // The drain task owns the tail of the flow: it flushes the ring
        // buffers, converts the capture to the project rate, and then commits
        // via `finalizeRecording`. Setting the flag here makes it exit its
        // polling loop and run that final pass — stopRecording must NOT drain
        // the rings or commit itself, or it would race the in-flight chunk.
        state.isRecording = false
    }

    /// Runs on the MainActor after the drain task has flushed the last chunk,
    /// so `recordedSamplesL/R` holds the COMPLETE capture at the project rate.
    ///
    /// Two clean flows:
    ///   • `recordingChannel` valid → take-lane flow: the capture lands as a
    ///     `RecordingTake` on that channel's lane (and is cached into the
    ///     sample bank by `commitTakeFromRecording`).
    ///   • `recordingChannel == -1` → legacy record-to-instrument flow: a NEW
    ///     bank region is reserved for the full capture (never overwriting the
    ///     instrument's previous PCM, never truncated) and the selected
    ///     instrument is repointed at it.
    private func finalizeRecording(state: PlaybackState) {
        guard let engine = trackerAU, !state.recordedSamplesL.isEmpty else {
            state.showStatus("Recording empty — nothing captured")
            return
        }

        if state.recordingChannel >= 0, state.recordingChannel < kMaxChannels {
            commitTakeFromRecording(state: state)
            state.showStatus("Recorded take on channel \(state.recordingChannel + 1)")
            return
        }

        // Legacy record-to-instrument flow. The old code overwrote the
        // instrument's existing region via overwriteRegion and truncated the
        // capture to 131072 samples with a region length of the INTERLEAVED
        // count (2× the frame count → half-speed playback). Reserve fresh
        // bank space for the full capture instead; region length = frames.
        let n = min(state.recordedSamplesL.count, state.recordedSamplesR.count)
        guard n > 0 else { return }
        guard let off = engine.sampleBank.reserve(count: n * 2) else {
            hostLog.error("finalizeRecording: sample bank exhausted — recording discarded")
            state.showStatus("Record failed: sample bank exhausted")
            return
        }
        let dst = engine.sampleBank.samplePointer.advanced(by: off)
        for i in 0..<n {
            dst[i * 2]     = state.recordedSamplesL[i]
            dst[i * 2 + 1] = state.recordedSamplesR[i]
        }

        let id = state.selectedInstrument
        var inst = state.instruments[id] ?? Instrument()
        // V4-4: the capture ran at the engine's rate, so that is the content
        // rate the region carries — dispatch triggers through it (1× at
        // note 60, note-transposed above it) instead of the legacy raw-step
        // fallback.
        inst.setSingleRegion(SampleRegion(offset: off, length: n, isStereo: true,
                                          naturalRateHz: Float(engine.sampleRate)))
        state.instruments[id] = inst

        // Full-field republish (the helper syncs the instrument bank too, so
        // the just-repointed instrument is in the swapped snapshot): a bare
        // SongSnapshot here would drop arrangement/session/take content from
        // live playback until the next Timeline publish.
        republishRenderSnapshot(state)

        state.textureInvalidationTrigger += 1
        state.showStatus("Recorded \(n) frames @ \(Int(engine.sampleRate)) Hz → inst \(id)")
    }
}
