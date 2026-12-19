/*
 *  PROJECT ToooT (ToooT_IO)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *  MIDI 2.0 Property Exchange and Universal MIDI Packet (UMP) Manager.
 */

import Foundation
import CoreMIDI
import Synchronization
import ToooT_Core

/// Advanced MIDI 2.0 Manager for the 2026 Studio.
public final class MIDI2Manager: @unchecked Sendable {

    private var midiClient: MIDIClientRef = 0
    private var midiInPort: MIDIPortRef = 0
    private var midiOutPort: MIDIPortRef = 0

    // MARK: - Event rings (SPSC discipline)

    // The engine's `eventBuffer` is a single-producer / single-consumer ring
    // (consumer: audio render thread). Two producer classes used to push into
    // it directly — MIDI2Manager from the CoreMIDI delivery thread and
    // PianoRollView from MainActor — which breaks SPSC. Each producer class
    // now gets its own ring; a background pump thread (allowed to block — it
    // is never the audio thread) forwards both into the engine ring, so it
    // ends up with exactly one producer and the audio thread still receives
    // every event class:
    //
    //   hardwareRing — producer: CoreMIDI delivery thread · consumer: pump
    //   uiRing       — producer: MainActor (pushUIEvent)   · consumer: pump
    //   outputRing   — producer: pump thread ONLY          · consumer: audio
    //
    // hardwareRing's single-producer contract rests on a CoreMIDI behaviour
    // assumption: CoreMIDI serialises MIDIReceiveBlock delivery per client
    // (one callback invocation runs at a time), so dispatchUMP →
    // enqueueHardware can never race itself and the atomics below are
    // belt-and-braces, not the primary guarantee. If a future CoreMIDI
    // version delivers concurrently (extra ports/connections), that
    // assumption must be revisited before hardwareRing stays lock-free-SPSC.
    private let hardwareRing = AtomicRingBuffer<TrackerEvent>(capacity: 1024)
    private let uiRing       = AtomicRingBuffer<TrackerEvent>(capacity: 1024)

    /// Shared, locked state for the pump thread. The pump never touches `self`
    /// directly (so `deinit` can still run) — it only holds these Sendable
    /// pieces, which outlive the manager if a final drain is in flight.
    private final class PumpState: @unchecked Sendable {
        let lock = NSLock()
        var outputRing: AtomicRingBuffer<TrackerEvent>?
        var running = true
    }
    private let pumpState = PumpState()
    private let pumpSignal = DispatchSemaphore(value: 0)

    /// Most recently wired-up manager. UI surfaces that have no AudioHost
    /// handle (PianoRollView) reach the UI-input ring through it. Assigned at
    /// the END of `setup(ringBuffer:)` — after the pump target is wired — and
    /// cleared in deinit, so a non-nil value guarantees the pump is live.
    public nonisolated(unsafe) private(set) static weak var active: MIDI2Manager?

    /// Latched "any manager has ever been wired, in this process". Set at the
    /// TOP of `setup(ringBuffer:)` — before the pump target is wired — so a UI
    /// direct-push check that observed `false` cannot race a pump that is
    /// already producing into the engine's ring (see the race note there).
    /// Unlike `active` this is never cleared: a deinit clears `active` BEFORE
    /// the pump thread is provably done draining, so `active == nil` alone does
    /// not prove the engine's eventBuffer has no second producer. UI code must
    /// treat `hasEverWired == true` as "a pump may still exist or be
    /// draining" and never push into an engine ring directly. UI-thread
    /// written/read only, hence the escape hatch.
    public nonisolated(unsafe) private(set) static var hasEverWired = false

    public init() {
        // Initialize MIDI 2.0 Client with Capability Inquiry (CI) support
        let status = MIDIClientCreate("PROJECT ToooT UMP Client" as CFString, nil, nil, &midiClient)
        if status != noErr { print("Failed to create MIDI client: \(status)") }
        // 16 channels × 128 notes, pre-allocated — dispatchUMP never allocates.
        noteIdSlots = (0..<(16 * 128)).map { _ in NoteIdSlot() }
        startPump()
    }

    /// Background forwarder: waits on `pumpSignal`, then drains the per-producer
    /// rings into the engine's eventBuffer. Blocks only on its own thread.
    private func startPump() {
        let state  = pumpState
        let signal = pumpSignal
        let hw = hardwareRing
        let ui = uiRing
        Thread.detachNewThread {
            Thread.current.name = "ToooT MIDI pump"
            Thread.current.qualityOfService = .userInitiated
            while true {
                signal.wait()
                state.lock.lock()
                let out = state.outputRing
                let running = state.running
                state.lock.unlock()
                guard running else { return }
                guard let out else { continue }   // wait for setup(ringBuffer:)
                // TrackerEvent is BitwiseCopyable — pop/push never allocate.
                while let ev = hw.pop() { _ = out.push(ev) }
                while let ev = ui.pop() { _ = out.push(ev) }
                // Re-check in case deinit landed while we were draining.
                state.lock.lock()
                let stillRunning = state.running
                state.lock.unlock()
                if !stillRunning { return }
            }
        }
    }

    public func setup(ringBuffer: AtomicRingBuffer<TrackerEvent>) {
        // Latch FIRST, before the pump target is wired or any ports exist.
        // The latch is checked by UI direct-push fallbacks (PianoRollView /
        // MetalPatternRenderer previewNote): a direct push is only legal while
        // no pump can be racing us as the engine ring's producer. If it were
        // latched only at the bottom of setup (the old ordering), a UI push
        // that read `hasEverWired == false` just before setup ran could land
        // in the engine's eventBuffer after `outputRing` is assigned below —
        // two concurrent producers on an SPSC ring. Latching up front means
        // any check that observed `false` provably predates pump wiring; the
        // only cost is that preview notes issued during setup itself are
        // dropped (best-effort by design). Never cleared, per the doc above.
        Self.hasEverWired = true

        // From here on the pump thread is the passed ring's ONLY producer
        // (single-producer invariant); hardware and UI events reach it via
        // hardwareRing / uiRing.
        pumpState.lock.lock()
        pumpState.outputRing = ringBuffer
        pumpState.lock.unlock()
        pumpSignal.signal()

        // Setup Input Port
        var status = MIDIInputPortCreateWithProtocol(midiClient, "PROJECT ToooT Hardware In" as CFString, ._2_0, &midiInPort) { [weak self] eventList, _ in
            let list = eventList.pointee
            withUnsafePointer(to: list.packet) { packetPtr in
                self?.dispatchUMP(packetPtr)
            }
        }

        if status != noErr { print("Failed to create MIDI input port: \(status)") }

        // Setup Output Port
        status = MIDIOutputPortCreate(midiClient, "PROJECT ToooT Hardware Out" as CFString, &midiOutPort)
        if status != noErr { print("Failed to create MIDI output port: \(status)") }

        let sources = MIDIGetNumberOfSources()
        if sources > 0 {
            let src = MIDIGetSource(0)
            MIDIPortConnectSource(midiInPort, src, nil)
        }

        // Advertise for UI producers only after the pump target is wired
        // (`hasEverWired` was latched at the TOP of this method — see the
        // race note there — so a non-nil `active` remains the only signal
        // that a live pump is accepting UI-ring events).
        Self.active = self
    }
    
    /// High-performance MIDI Out Dispatch
    public func sendNoteOn(note: UInt8, velocity: UInt8, channel: UInt8) {
        guard midiOutPort != 0 else { return }
        let destCount = MIDIGetNumberOfDestinations()
        guard destCount > 0 else { return }
        let dest = MIDIGetDestination(0) // Default to first destination for demo
        
        var packetList = MIDIPacketList()
        let packetPtr = MIDIPacketListInit(&packetList)
        let data: [UInt8] = [0x90 | (channel & 0x0F), note & 0x7F, velocity & 0x7F]
        _ = MIDIPacketListAdd(&packetList, 1024, packetPtr, 0, 3, data)
        
        MIDISend(midiOutPort, dest, &packetList)
    }
    
    /// Sends a MIDI 2.0 Universal MIDI Packet (Type 4) Note On
    public func sendUMPNoteOn(note: UInt8, velocity16: UInt16, channel: UInt8) {
        guard midiOutPort != 0 else { return }
        let destCount = MIDIGetNumberOfDestinations()
        guard destCount > 0 else { return }
        let dest = MIDIGetDestination(0)
        
        // Construct Type 4 UMP (64-bit)
        // Word 0: [Type:4][Group:4][Status:4][Channel:4][Note:8][AttributeType:8]
        // Word 1: [Velocity:16][AttributeData:16]
        let word0: UInt32 = (0x4 << 28) | (0x0 << 24) | (0x9 << 20) | (UInt32(channel & 0x0F) << 16) | (UInt32(note & 0x7F) << 8) | 0x00
        let word1: UInt32 = (UInt32(velocity16) << 16) | 0x0000
        
        var eventList = MIDIEventList()
        let eventPtr = MIDIEventListInit(&eventList, ._2_0)
        let words: [UInt32] = [word0, word1]
        _ = MIDIEventListAdd(&eventList, 1024, eventPtr, 0, 2, words)
        
        // Send the 64-bit UMP event list via the CoreMIDI MIDI 2.0 API.
        MIDISendEventList(midiOutPort, dest, &eventList)
    }

    /// Maps a LegacyTracker instrument's basic parameters to the MIDI 2.0 endpoint:
    ///   • Channel volume  via CC 7   (MIDI 1.0 compatible)
    ///   • Channel panning via CC 10  (MIDI 1.0 compatible)
    ///   • Pitch-bend range via RPN 0 (semitones = 2)
    /// Full MIDI 2.0 Property Exchange (PE) is left for a future protocol layer.
    public func mapInstrument(_ instrument: Instrument, to endpoint: MIDIEntityRef) {
        guard midiOutPort != 0, MIDIGetNumberOfDestinations() > 0 else { return }
        let dest = MIDIGetDestination(0)

        // Volume: CC 7, scaled from defaultVolume [0,1] to [0,127]
        let vol = UInt8(clamping: Int(instrument.defaultVolume * 127))
        sendCC(0x07, value: vol, channel: 0, dest: dest)

        // Pan: CC 10, centre = 64
        sendCC(0x0A, value: 64, channel: 0, dest: dest)

        // Pitch-bend range: RPN 0x0000 MSB = semitones (2), LSB = 0
        sendCC(0x65, value: 0x00, channel: 0, dest: dest) // RPN MSB
        sendCC(0x64, value: 0x00, channel: 0, dest: dest) // RPN LSB
        sendCC(0x06, value: 2,    channel: 0, dest: dest) // Data Entry MSB = 2 semitones
        sendCC(0x26, value: 0,    channel: 0, dest: dest) // Data Entry LSB
    }

    /// Public Control Change send. Picks the first destination if available;
    /// no-op if no MIDI destinations are connected.
    public func sendControlChange(cc: UInt8, value: UInt8, channel: UInt8) {
        guard midiOutPort != 0, MIDIGetNumberOfDestinations() > 0 else { return }
        sendCC(cc, value: value, channel: channel, dest: MIDIGetDestination(0))
    }

    private func sendCC(_ cc: UInt8, value: UInt8, channel: UInt8, dest: MIDIEndpointRef) {
        var pktList = MIDIPacketList()
        let ptr  = MIDIPacketListInit(&pktList)
        let data: [UInt8] = [0xB0 | (channel & 0x0F), cc & 0x7F, value & 0x7F]
        _ = MIDIPacketListAdd(&pktList, 1024, ptr, 0, 3, data)
        MIDISend(midiOutPort, dest, &pktList)
    }
    
    /// High-performance UMP dispatch directly to the Audio Thread.
    ///
    /// MIDI 2.0 UMP layout reminder (Type 4, 64-bit voice messages):
    ///   word0 = [type:4][group:4][status:4][channel:4][noteNum:8][attrType:8]
    ///   word1 = [16-bit velocity | pitch / per-note data][16-bit attr data]
    ///
    /// Statuses we handle:
    ///   0x9  — Note On                         (velocity16)
    ///   0x8  — Note Off                        (velocity16 as release)
    ///   0x6  — Per-Note Pitch Bend             (pitchBend32 in word1) → .pitchBend
    ///   0xA  — Poly Pressure / Per-Note Ctrl   (pressure16 in word1) → .setVolume
    ///   0xF  — Per-Note Management
    public func dispatchUMP(_ packet: UnsafePointer<MIDIEventPacket>) {
        let ump = packet.pointee.words.0
        let messageType = (ump & 0xF0000000) >> 28

        // MIDI 2.0 64-bit Voice Message (Type 4)
        if messageType == 0x4 {
            let status  = (ump & 0x00F00000) >> 20
            let channel = UInt8((ump & 0x000F0000) >> 16)
            let note    = UInt8((ump & 0x00007F00) >> 8)

            switch status {
            case 0x9:   // Note On
                let velocity16 = UInt16(packet.pointee.words.1 >> 16)
                let frequency = 440.0 * pow(2.0, (Float(note) - 69.0) / 12.0)
                let parsedVelocity = Float(velocity16) / 65535.0
                let noteId: UInt16 = nextNoteId(channel: channel, note: note, allocate: true)
                enqueueHardware(TrackerEvent(
                    type: .noteOn, channel: channel, value1: frequency, value2: parsedVelocity,
                    noteId: noteId))

            case 0x8:   // Note Off
                let noteId: UInt16 = nextNoteId(channel: channel, note: note, allocate: false)
                let frequency = 440.0 * pow(2.0, (Float(note) - 69.0) / 12.0)
                enqueueHardware(TrackerEvent(
                    type: .noteOff, channel: channel, value1: frequency,
                    noteId: noteId))

            case 0x6:   // Per-Note Pitch Bend (32-bit)
                // Bias is 0x80000000 = center; map to ±8192 (semitone scaled elsewhere).
                let raw = Int32(bitPattern: packet.pointee.words.1)
                let biased = Int64(raw) - Int64(0x80000000)
                let clamped = max(min(biased / (Int64(1) << 17), Int64(Int16.max)), Int64(Int16.min))
                let bend16 = Int16(clamped)
                let noteId = nextNoteId(channel: channel, note: note, allocate: false)
                enqueueHardware(TrackerEvent(
                    type: .pitchBend, channel: channel, value1: Float(bend16) / 8192.0,
                    noteId: noteId, perNotePitchBend: bend16))

            case 0xA:   // Poly/Per-Note Pressure (high byte of word1's upper half)
                let pressure16 = UInt16(packet.pointee.words.1 >> 16)
                let pressure7  = UInt8(pressure16 >> 9) & 0x7F
                let noteId = nextNoteId(channel: channel, note: note, allocate: false)
                // Correct UMP mapping (D-53): 0xA is per-note PRESSURE, not
                // pitch bend — the old mapping labeled it .pitchBend, so the
                // engine saw a bend it then dropped. It rides .setVolume (the
                // engine's per-voice amplitude controller) with the 7-bit
                // pressure normalized into value1; perNotePressure still
                // carries the raw value for mod-matrix consumers and noteId
                // routes it back to the voice that owns the note.
                enqueueHardware(TrackerEvent(
                    type: .setVolume, channel: channel, value1: Float(pressure7) / 127.0,
                    noteId: noteId, perNotePressure: pressure7))

            default:
                break
            }
        }
    }

    // MARK: - Hardware event entry (CoreMIDI delivery thread)

    /// Push path for UMP dispatch. Strictly non-allocating and non-blocking:
    /// TrackerEvent is BitwiseCopyable (plain struct), `AtomicRingBuffer.push`
    /// is a lock-free CAS-free write, and `DispatchSemaphore.signal` never
    /// allocates or takes a contended lock.
    @inline(__always)
    private func enqueueHardware(_ event: TrackerEvent) {
        if hardwareRing.push(event) { pumpSignal.signal() }
    }

    // MARK: - UI event entry (MainActor)

    /// Producer entry for UI-originated realtime notes (PianoRollView preview).
    /// Feeds the dedicated UI-input ring so the engine's eventBuffer keeps a
    /// single producer (the pump thread). MainActor-isolated so the uiRing's
    /// single-producer contract is enforced by the type system rather than
    /// documented convention — a non-MainActor caller fails to compile.
    @MainActor
    @discardableResult
    public func pushUIEvent(_ event: TrackerEvent) -> Bool {
        let ok = uiRing.push(event)
        if ok { pumpSignal.signal() }
        return ok
    }

    // MARK: - Note-ID allocation (for MPE voice tracking)

    /// One (channel, note) cell. A class wrapper is deliberate: copying an
    /// `Atomic` struct would snapshot its value, so every access must go
    /// through the reference to the same live storage.
    private final class NoteIdSlot {
        let value = Atomic<UInt16>(0)
    }

    /// Flat 16 × 128 slot table: (channel, note) → stable noteId. Allocated
    /// once in init so dispatchUMP never touches the heap, and lock-free so
    /// the CoreMIDI delivery thread never blocks. Slot value 0 means
    /// "unallocated"; ids start at 1 and wrap, skipping 0 (= "no MPE").
    /// dispatchUMP is the only accessor and CoreMIDI serialises delivery per
    /// client, so the atomics are belt-and-braces against future extra ports.
    private let noteIdSlots: [NoteIdSlot]
    private let noteIdCounter = Atomic<UInt16>(0)

    private func nextNoteId(channel: UInt8, note: UInt8, allocate: Bool) -> UInt16 {
        let cell = noteIdSlots[(Int(channel) << 7) | Int(note)]
        let existing = cell.value.load(ordering: .acquiring)
        if existing != 0 { return existing }
        guard allocate else { return 0 }
        while true {
            let fresh = freshNoteId()
            let (won, current) = cell.value.compareExchange(expected: 0, desired: fresh, ordering: .releasing)
            if won { return fresh }
            if current != 0 { return current }   // another producer won — reuse theirs
        }
    }

    /// CAS loop over the id counter: wraps at 0xFFFF back to 1, skipping 0.
    private func freshNoteId() -> UInt16 {
        while true {
            let current = noteIdCounter.load(ordering: .relaxed)
            let next = current == 0xFFFF ? UInt16(1) : current &+ 1
            let (won, _) = noteIdCounter.compareExchange(expected: current, desired: next, ordering: .relaxed)
            if won { return next }
        }
    }
    
    // MARK: - MIDI Clock (0xF8 — 24 pulses per quarter note)

    private var clockTimer: DispatchSourceTimer?

    /// Starts sending MIDI Timing Clock (0xF8) at 24 ppqn for the given BPM.
    /// Safe to call from @MainActor; the timer fires on a background queue.
    public func startClock(bpm: Int) {
        stopClock()
        guard midiOutPort != 0, MIDIGetNumberOfDestinations() > 0 else { return }
        let dest = MIDIGetDestination(0)
        // Interval in nanoseconds: 60s / (bpm * 24) * 1e9
        let intervalNs = UInt64(60_000_000_000 / max(1, bpm * 24))
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(intervalNs)), leeway: .microseconds(100))
        timer.setEventHandler { [midiOutPort] in
            var pktList = MIDIPacketList()
            let ptr = MIDIPacketListInit(&pktList)
            let data: [UInt8] = [0xF8]
            _ = MIDIPacketListAdd(&pktList, 64, ptr, 0, 1, data)
            MIDISend(midiOutPort, dest, &pktList)
        }
        clockTimer = timer
        timer.resume()
    }

    /// Stops MIDI clock and sends a MIDI Stop (0xFC) message.
    public func stopClock() {
        clockTimer?.cancel()
        clockTimer = nil
        guard midiOutPort != 0, MIDIGetNumberOfDestinations() > 0 else { return }
        let dest = MIDIGetDestination(0)
        var pktList = MIDIPacketList()
        let ptr = MIDIPacketListInit(&pktList)
        let data: [UInt8] = [0xFC]
        _ = MIDIPacketListAdd(&pktList, 64, ptr, 0, 1, data)
        MIDISend(midiOutPort, dest, &pktList)
    }

    deinit {
        if Self.active === self { Self.active = nil }
        // Stop the pump before tearing down. The pump thread holds only the
        // Sendable pieces (PumpState, rings, semaphore), never `self`, so this
        // deinit is not blocked by it; the final signal wakes it to exit.
        pumpState.lock.lock()
        pumpState.running = false
        pumpState.lock.unlock()
        pumpSignal.signal()
        clockTimer?.cancel()
        if midiClient != 0 {
            MIDIClientDispose(midiClient)
        }
    }
}
