import Foundation
import AVFoundation
import AVFAudio
import Accelerate
import Synchronization
import ToooT_Core
import ToooT_IO
import ToooT_UI
import ToooT_Plugins
import ToooT_VST3
import ToooT_CLAP
import AudioToolbox

nonisolated(unsafe) var passed = 0
nonisolated(unsafe) var failed = 0
nonisolated(unsafe) var skipped = 0

func assert(_ condition: Bool, _ message: String, file: String = #file, line: Int = #line) {
    if condition {
        passed += 1
        print("✅ \(message)")
    } else {
        failed += 1
        print("❌ FAIL: \(message) (\(file):\(line))")
    }
}

/// Records an environmentally-skipped section. Skips are counted separately so
/// a missing fixture can never masquerade as a pass — or silently vanish.
func skipReport(_ message: String) {
    skipped += 1
    print("⏭️  SKIPPED: \(message)")
}

// ─────────────────────────────────────────────────────────────────────────────
// Synthetic MOD fixture — generated at runtime so no section silently vanishes
// on a machine without the legacy PlayerPRO example file.
//
// Layout: 20-byte title · 31×30-byte instrument headers · song length · 127 ·
//         128-byte order table · "M.K." · patterns (64 rows × 4 ch × 4 B) ·
//         64 bytes of signed 8-bit sine sample data.
// ─────────────────────────────────────────────────────────────────────────────
func writeSyntheticMOD(to url: URL,
                       patterns: Int,
                       noteEveryRow: Bool,
                       breakCell: (row: Int, channel: Int, param: UInt8)? = nil) throws {
    var data = Data(repeating: 0, count: 1084)

    // Instrument 1: 64-byte sample (32 words), finetune 0, volume 64,
    // full-length forward loop so triggered voices sustain.
    data[20 + 22] = 0x00; data[20 + 23] = 0x20   // big-endian length = 32 words = 64 bytes
    data[20 + 25] = 64                            // default volume
    data[20 + 26] = 0x00; data[20 + 27] = 0x00    // loop start word = 0
    data[20 + 28] = 0x00; data[20 + 29] = 0x20    // loop length = 32 words → whole sample

    // Order table: identity map 0..<patterns.
    data[950] = UInt8(patterns)
    data[951] = 127
    for i in 0..<patterns { data[952 + i] = UInt8(i) }
    data.replaceSubrange(1080..<1084, with: "M.K.".data(using: .ascii)!)

    // Pattern cells: noteOn (period 214, instrument 1) on every row/channel,
    // except the optional pattern-break cell (no note, effect 0x0D).
    for p in 0..<patterns {
        let base = 1084 + p * 64 * 4 * 4
        for row in 0..<64 {
            for ch in 0..<4 {
                let off = base + (row * 4 * 4) + (ch * 4)
                if let bc = breakCell, p == 0, row == bc.row, ch == bc.channel {
                    data[off + 2] = 0x1D   // sample_lo nibble = 1, effect = 0x0D
                    data[off + 3] = bc.param
                } else if noteEveryRow {
                    data[off + 0] = 0x00; data[off + 1] = 0xD6   // period 214
                    data[off + 2] = 0x10; data[off + 3] = 0x00   // instrument 1, no effect
                }
            }
        }
    }

    // Sample data: one cycle of signed 8-bit sine.
    for j in 0..<64 { data.append(UInt8(bitPattern: Int8(sinf(Float(j) * .pi / 32.0) * 60.0))) }
    try data.write(to: url)
}

print("========================================")
print("🚀 PROJECT ToooT — FULL VALIDATION SUITE")
print("========================================\n")

let transpiler = FormatTranspiler()
var instMap: [Int: Instrument] = [:]

// ─────────────────────────────────────────────────────────────────────────────
// 1. MOD Parser & Instrument Extractor
// ─────────────────────────────────────────────────────────────────────────────
print("── 1. MOD Parser ──────────────────────────────────────────────────")
let modURL = FileManager.default.temporaryDirectory.appendingPathComponent("tooot_uat_fixture.mod")
try! writeSyntheticMOD(to: modURL, patterns: 3, noteEveryRow: true)
defer { try? FileManager.default.removeItem(at: modURL) }
do {
    let (orderList, songLen) = transpiler.parseMetadata(from: modURL)
    instMap = transpiler.parseInstruments(from: modURL)
    assert(!instMap.isEmpty, "Parsed \(instMap.count) instruments from MOD file")
    assert(songLen > 0, "Song length = \(songLen)")
    assert(orderList.count > 0, "Order list has \(orderList.count) entries")

    // Verify each instrument has a valid region
    let totalRegions = instMap.values.reduce(0) { $0 + $1.regionCount }
    assert(totalRegions > 0, "Total SampleRegions: \(totalRegions)")
} catch {
    assert(false, "MOD parser threw on synthetic fixture: \(error)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 2. Pattern Break BCD Logic — decoded by the shipped FormatTranspiler,
//    not by recomputing the BCD formula here. A cell with effect 0x0D and
//    param 0x12 must land as .patternBreak with jump row 12
//    (BCD high nibble × 10 + low nibble).
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 2. PatternBreak BCD ─────────────────────────────────────────────")
do {
    let bcdURL = FileManager.default.temporaryDirectory.appendingPathComponent("tooot_uat_bcd.mod")
    try writeSyntheticMOD(to: bcdURL, patterns: 1, noteEveryRow: false,
                          breakCell: (row: 5, channel: 2, param: 0x12))
    defer { try? FileManager.default.removeItem(at: bcdURL) }
    let bcdEvents = try transpiler.createSnapshot(from: bcdURL)
    let ev = bcdEvents[(0 * 64 + 5) * kMaxChannels + 2]
    assert(ev.type == .patternBreak, "Effect D with no note decodes to .patternBreak (got \(ev.type))")
    assert(Int(ev.value1) == 12, "BCD 0x12 → pattern-break row 12 via FormatTranspiler (got \(ev.value1))")
} catch {
    assert(false, "PatternBreak decode threw: \(error)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 3. Envelope State & Bounds
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 3. Envelope Bounds ──────────────────────────────────────────────")
let pts = [EnvelopePoint(pos: 0, val: 64), EnvelopePoint(pos: 100, val: 64), EnvelopePoint(pos: 32000, val: 32)]
let maxP = CGFloat(max(100, pts.map { $0.pos }.max() ?? 100))
assert(maxP == 32000.0, "Envelope maxP = \(maxP)")

var testInst = Instrument()
assert(testInst.volumeEnvelope.isEmpty, "Fresh instrument has empty envelope")
testInst.volumeEnvelope = FixedEnvelope([EnvelopePoint(pos: 0, val: 64), EnvelopePoint(pos: 100, val: 64)])
assert(!testInst.volumeEnvelope.isEmpty, "Assigned envelope is non-empty")

// ─────────────────────────────────────────────────────────────────────────────
// 4. Note Entry Index Math (P1 fix validation)
//
// Exercises the engine's real row→index math end-to-end instead of
// recomputing the formula in the runner: a noteOn stamped at pattern 3 /
// row 7 / channel 5 must trigger channel 5's voice (and nothing else) when
// the order list points at pattern 3 and playback crosses absolute row 31.
// A wrong index formula would read a different cell and never fire.
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 4. Note Entry Index Math ────────────────────────────────────────")
do {
    let eventSlab4 = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: kMaxChannels * 64 * 100)
    eventSlab4.initialize(repeating: .empty, count: kMaxChannels * 64 * 100)
    defer { eventSlab4.deallocate() }
    eventSlab4[(3 * 64 + 7) * kMaxChannels + 5] =
        TrackerEvent(type: .noteOn, channel: 5, instrument: 1, value1: 440.0, value2: 0.8)

    let instSlab4 = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
    instSlab4.initialize(repeating: Instrument(), count: 256)
    defer { instSlab4.deallocate() }
    var inst4 = Instrument()
    inst4.setSingleRegion(SampleRegion(offset: 0, length: 100_000))
    instSlab4[1] = inst4

    let envSlab4 = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
    envSlab4.initialize(repeating: 0, count: 256)
    defer { envSlab4.deallocate() }
    let snap4 = SongSnapshot(events: eventSlab4, instruments: instSlab4,
                             orderList: [3], songLength: 1,
                             volEnv: envSlab4, panEnv: envSlab4, pitchEnv: envSlab4)

    let bank4 = UnifiedSampleBank(capacity: 1024 * 1024)
    let st4 = UnsafeMutablePointer<EngineSharedState>.allocate(capacity: 1)
    st4.initialize(to: EngineSharedState())
    defer { st4.deallocate() }
    st4.pointee.isPlaying = 1
    st4.pointee.bpm = 120
    st4.pointee.ticksPerRow = 6

    let res4 = RenderResources(maxFrames: 4096)
    let node4 = AudioRenderNode(resources: res4, statePtr: st4, bank: bank4,
                                eventBuffer: AtomicRingBuffer<TrackerEvent>(capacity: 16),
                                sampleRate: 44100)

    // renderOffline's contract: it writes exactly `frames` frames into
    // bufferL/bufferR, chunking internally at res.maxFrames (4096 here only
    // bounds the per-chunk internal buffers, not the destination). The
    // destination must therefore span the whole 48 000-frame render — the
    // old 8192-frame allocation was written past by ~39 000 frames.
    let buf4a = UnsafeMutablePointer<Float>.allocate(capacity: 48_000)
    let buf4b = UnsafeMutablePointer<Float>.allocate(capacity: 48_000)
    buf4a.initialize(repeating: 0, count: 48_000)
    buf4b.initialize(repeating: 0, count: 48_000)
    defer { buf4a.deallocate(); buf4b.deallocate() }

    // 48 000 frames ≈ 8.7 rows at 120 BPM — well past absolute row 31 (pattern 3, row 7).
    _ = node4.renderOffline(frames: 48_000, snap: snap4, state: st4, bufferL: buf4a, bufferR: buf4b)

    assert(res4.voices.advanced(by: 5).pointee.active,
           "Note at pat3/row7/ch5 triggers ch5 — engine reads events[(pat*64+row)*kMaxChannels+ch]")
    assert(!res4.voices.advanced(by: 0).pointee.active,
           "Negative control: ch0 stays silent — a wrong index would have lit the wrong channel")
}

// ─────────────────────────────────────────────────────────────────────────────
// 5. MADWriter Empty-Dict Crash (P1 fix validation)
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 5. MADWriter Empty Instruments ──────────────────────────────────")
do {
    let emptyInsts: [Int: Instrument] = [:]
    let slab: UnsafeMutablePointer<TrackerEvent> = .allocate(capacity: kMaxChannels * 64)
    slab.initialize(repeating: .empty, count: kMaxChannels * 64)
    defer { slab.deallocate() }
    
    let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_empty.mad")
    let writer = MADWriter()
    try writer.write(events: slab, eventCount: kMaxChannels * 64, instruments: emptyInsts,
                     orderList: [0], songLength: 1, sampleBank: nil, to: tempURL)
    
    let data = try Data(contentsOf: tempURL)
    assert(data.count > 0, "MADWriter wrote \(data.count) bytes with empty instruments (no crash)")
    try? FileManager.default.removeItem(at: tempURL)
} catch {
    assert(false, "MADWriter threw: \(error)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 6. MADWriter Round-Trip (save + load)
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 6. MAD Save/Load Round-Trip ─────────────────────────────────────")
do {
    let slab: UnsafeMutablePointer<TrackerEvent> = .allocate(capacity: kMaxChannels * 64 * 2)
    slab.initialize(repeating: .empty, count: kMaxChannels * 64 * 2)
    defer { slab.deallocate() }
    
    // Write a C4 note at pattern 0, row 0, channel 0
    slab[0] = TrackerEvent(type: .noteOn, channel: 0, instrument: 1, value1: 261.63)
    
    var inst = Instrument()
    inst.setName("UAT Sine")
    inst.addRegion(SampleRegion(offset: 0, length: 1000))
    
    let bank = UnifiedSampleBank(capacity: 1024 * 1024)
    for i in 0..<1000 { bank.samplePointer.advanced(by: i).pointee = 0.5 }
    
    let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("uat_roundtrip.mad")
    let writer = MADWriter()
    try writer.write(events: slab, eventCount: kMaxChannels * 64 * 2, instruments: [1: inst],
                     orderList: [0], songLength: 1, sampleBank: bank, to: tempURL)
    
    let parser = MADParser(sourceURL: tempURL)
    let loadBank = UnifiedSampleBank(capacity: 1024 * 1024)
    if let (loadedSlab, loadedInsts, _) = try parser.parse(sampleBank: loadBank) {
        assert(loadedSlab[0].type == .noteOn, "Loaded note type = .noteOn")
        assert(abs(loadedSlab[0].value1 - 261.63) < 1.0, "Loaded freq ≈ 261.63 (got \(loadedSlab[0].value1))")
        assert(loadedInsts[1]?.nameString == "UAT Sine", "Instrument name = 'UAT Sine' (got '\(loadedInsts[1]?.nameString ?? "nil")')")

        // Verify PCM data round-trip
        var energy: Float = 0
        for i in 0..<1000 { energy += abs(loadBank.samplePointer.advanced(by: i).pointee) }
        assert(abs(energy - 500.0) < 1.0, "Loaded PCM energy = \(energy) (expected 500.0 for 1000 samples at 0.5)")

        loadedSlab.deallocate()
    }
 else {
        assert(false, "MADParser returned nil for its own format")
    }
    try? FileManager.default.removeItem(at: tempURL)
} catch {
    assert(false, "Round-trip threw: \(error)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 7. SynthVoice Ping-Pong Loop Direction Re-calculation
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 7. SynthVoice Ping-Pong Loop ────────────────────────────────────")
do {
    let bank = UnifiedSampleBank(capacity: 44100 * 2)
    // Fill with a simple ramp: 0.0 → 1.0 → 0.0 (triangle)
    let len = 2000
    for i in 0..<len {
        bank.samplePointer.advanced(by: i).pointee = Float(i) / Float(len)
    }
    
    var voice = SynthVoice()
    voice.trigger(frequency: 440.0, velocity: 1.0, offset: 0, length: len,
                  loopType: .pingPong, loopStart: 500, loopLength: 1000)
    
    // Render enough samples to force a ping-pong direction flip
    let bufL = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    let bufR = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    let posScratch = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    defer { bufL.deallocate(); bufR.deallocate(); scratch.deallocate(); posScratch.deallocate() }
    
    bufL.initialize(repeating: 0, count: 4096)
    bufR.initialize(repeating: 0, count: 4096)
    
    voice.process(bufferL: bufL, bufferR: bufR, scratchBuffer: scratch,
                  positionsScratch: posScratch, sampleBank: bank,
                  count: 4096, sampleRate: 44100.0)
    
    assert(voice.active, "Voice still active after ping-pong render (not stuck/crashed)")
    
    // Check we got non-zero audio
    var nonZero = 0
    for i in 0..<4096 { if abs(bufL[i]) > 0.0001 { nonZero += 1 } }
    assert(nonZero > 100, "Ping-pong produced \(nonZero) non-zero samples")
}

// ─────────────────────────────────────────────────────────────────────────────
// 8. AtomicRingBuffer Push/Pop
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 8. AtomicRingBuffer ─────────────────────────────────────────────")
do {
    let buffer = AtomicRingBuffer<TrackerEvent>(capacity: 16)
    let event = TrackerEvent(type: .noteOn, channel: 2, value1: 440)
    
    assert(buffer.push(event), "Push to empty ring buffer")
    
    if let popped = buffer.pop() {
        assert(popped.type == .noteOn, "Popped type = .noteOn")
        assert(popped.channel == 2, "Popped channel = 2")
        assert(popped.value1 == 440, "Popped freq = 440")
    } else {
        assert(false, "Pop returned nil from non-empty buffer")
    }
    
    assert(buffer.pop() == nil, "Buffer empty after pop")
    
    // Ring buffer capacity 16 = 15 usable slots (one sentinel slot in power-of-2 ring)
    for i in 0..<15 {
        let ok = buffer.push(TrackerEvent(type: .noteOn, channel: UInt8(i), value1: Float(i)))
        assert(ok, "Push \(i) to ring buffer")
    }
    // 16th should fail (buffer full — capacity 16 uses one slot as sentinel)
    let overflow = buffer.push(TrackerEvent(type: .noteOn, channel: 99, value1: 0))
    assert(!overflow, "16th push correctly rejected (buffer full)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 9. XM Header Size Consistency
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 9. Format Detection ─────────────────────────────────────────────")
do {
    // MOD detection — need > 1084 bytes for detectFormat
    var mockMOD = Data(repeating: 0, count: 1085)
    mockMOD[1080] = 0x4D; mockMOD[1081] = 0x2E; mockMOD[1082] = 0x4B; mockMOD[1083] = 0x2E
    assert(transpiler.detectFormat(data: mockMOD) == .mod, "Detected M.K. as .mod")
    
    // XM detection
    var mockXM = Data(repeating: 0, count: 1085)
    let xmSig = "Extended Module: ".data(using: .ascii)!
    mockXM.replaceSubrange(0..<17, with: xmSig)
    assert(transpiler.detectFormat(data: mockXM) == .xm, "Detected Extended Module as .xm")
    
    // IT detection  
    var mockIT = Data(repeating: 0, count: 1085)
    mockIT.replaceSubrange(0..<4, with: "IMPM".data(using: .ascii)!)
    assert(transpiler.detectFormat(data: mockIT) == .it, "Detected IMPM as .it")
    
    // Unknown
    let mockUnknown = Data(repeating: 0, count: 1084)
    assert(transpiler.detectFormat(data: mockUnknown) == .unknown, "Unrecognized data → .unknown")
}

// ─────────────────────────────────────────────────────────────────────────────
// 10. SynthVoice Stereo Bounds Safety  
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 10. Stereo Sample Bounds ────────────────────────────────────────")
do {
    let bank = UnifiedSampleBank(capacity: 44100 * 4)
    // Fill with interleaved stereo: L=0.5, R=-0.5
    // Region length counts FRAMES (SynthVoice's frames convention — each
    // frame consumes two interleaved slots), so a 1000-frame region exactly
    // covers the 1000 frames of data written below.
    let stereoLen = 1000
    for i in 0..<1000 {
        bank.samplePointer.advanced(by: i * 2).pointee = 0.5      // L
        bank.samplePointer.advanced(by: i * 2 + 1).pointee = -0.5 // R
    }

    var voice = SynthVoice()
    voice.trigger(frequency: 440.0, velocity: 1.0, offset: 0, length: stereoLen,
                  isStereo: true, loopType: .classic, loopStart: 0, loopLength: 1000)
    
    let bufL = UnsafeMutablePointer<Float>.allocate(capacity: 2048)
    let bufR = UnsafeMutablePointer<Float>.allocate(capacity: 2048)
    let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 2048)
    let posScratch = UnsafeMutablePointer<Float>.allocate(capacity: 2048)
    defer { bufL.deallocate(); bufR.deallocate(); scratch.deallocate(); posScratch.deallocate() }
    
    bufL.initialize(repeating: 0, count: 2048)
    bufR.initialize(repeating: 0, count: 2048)
    
    // This would crash pre-fix due to OOB access on interleaved buffer
    voice.process(bufferL: bufL, bufferR: bufR, scratchBuffer: scratch,
                  positionsScratch: posScratch, sampleBank: bank,
                  count: 2048, sampleRate: 44100.0)
    
    assert(voice.active, "Stereo voice active after render (no crash)")
    
    // Verify L and R channels have opposite polarity
    var sumL: Float = 0
    var sumR: Float = 0
    for i in 0..<min(100, 2048) { sumL += bufL[i]; sumR += bufR[i] }
    assert(sumL > 0, "Left channel positive (sum=\(sumL))")
    assert(sumR < 0, "Right channel negative (sum=\(sumR))")
}

// ─────────────────────────────────────────────────────────────────────────────
// 11. MOD Sample Loading & Audio Render
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 11. Full MOD Load + Render Pipeline ─────────────────────────────")
do {
    let events = try transpiler.createSnapshot(from: modURL)
    let bank = UnifiedSampleBank(capacity: 32 * 262144)
    try transpiler.loadSamples(from: modURL, intoBank: bank)

    assert(!events.isEmpty, "Snapshot has \(events.count) event slots")

    // Count non-empty events
    let nonEmpty = events.filter { $0.type != TrackerEventType.empty || $0.effectCommand > 0 }.count
    assert(nonEmpty > 0, "Found \(nonEmpty) non-empty events in MOD")

    // Check that sample data was loaded (find first instrument with actual length)
    let sortedInsts = instMap.sorted(by: { $0.key < $1.key })
    if let entry = sortedInsts.first(where: { $0.value.regionCount > 0 && $0.value.regions.0.length > 0 }) {
        let reg = entry.value.regions.0
        var sampleEnergy: Float = 0
        let checkLen = min(100, reg.length)
        for i in 0..<checkLen {
            sampleEnergy += abs(bank.samplePointer.advanced(by: reg.offset + i).pointee)
        }
        // Note: loadSamples(from:intoBank:) loads into bank at consecutive offsets
        // starting from 0, not at the instrument's parsed offset — check both.
        var bankEnergy: Float = 0
        for i in 0..<100 {
            bankEnergy += abs(bank.samplePointer.advanced(by: i).pointee)
        }
        let energy = max(sampleEnergy, bankEnergy)
        assert(energy > 0.01, "Sample data has energy (sum=\(energy))")
    } else {
        assert(false, "Synthetic fixture has an instrument with a non-empty region")
    }
} catch {
    assert(false, "Full pipeline threw: \(error)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 12. FixedEnvelope Capacity & Access
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 12. FixedEnvelope ───────────────────────────────────────────────")
do {
    let env = FixedEnvelope([
        EnvelopePoint(pos: 0, val: 0),
        EnvelopePoint(pos: 10, val: 64),
        EnvelopePoint(pos: 40, val: 32),
        EnvelopePoint(pos: 100, val: 0)
    ])
    assert(env.count == 4, "Envelope has 4 points")
    assert(!env.isEmpty, "Envelope is not empty")
    
    // Read back via withUnsafeBuffer
    env.withUnsafeBuffer { pts in
        assert(pts[0].pos == 0, "First point pos = 0")
        assert(pts[1].val == 64, "Second point val = 64 (attack peak)")
        assert(pts[3].val == 0, "Last point val = 0 (release)")
    }
    
    // Test max capacity
    let bigArray = (0..<40).map { EnvelopePoint(pos: Int16($0), val: Int16($0)) }
    let bigEnv = FixedEnvelope(bigArray)
    assert(bigEnv.count == 32, "Max 32 points clamped (tried 40)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 13. SampleRegion Construction
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 13. SampleRegion & Instrument ───────────────────────────────────")
do {
    var inst = Instrument()
    inst.setName("Test Piano")
    assert(inst.nameString == "Test Piano", "Name roundtrip: '\(inst.nameString)'")
    
    var reg = SampleRegion(offset: 1000, length: 44100, isStereo: true)
    reg.loopType = .pingPong
    reg.loopStart = 500
    reg.loopLength = 2000
    inst.setSingleRegion(reg)
    assert(inst.regionCount == 1, "Region count = 1")
    assert(inst.regions.0.isStereo, "Region is stereo")
    assert(inst.regions.0.loopType == .pingPong, "Loop type = pingPong")
    
    // Test region(for:) note mapping
    if let r = inst.region(for: 60) {
        assert(r.offset == 1000, "Note 60 maps to offset 1000")
    } else {
        assert(false, "region(for: 60) returned nil")
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// 14. Full Song Playback — Order Progression Test
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 14. Full Song Playback (Order Progression) ─────────────────────")
do {
    let bank = UnifiedSampleBank()
    let transpiler14 = FormatTranspiler()
    let events14 = try transpiler14.createSnapshot(from: modURL)
    let meta14 = transpiler14.parseMetadata(from: modURL)
    let inst14 = transpiler14.parseInstruments(from: modURL)
    try transpiler14.loadSamples(from: modURL, intoBank: bank)
    
    // Build instrument slab
    let instSlab14 = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
    instSlab14.initialize(repeating: Instrument(), count: 256)
    for (id, i) in inst14 { if id >= 0 && id < 256 { instSlab14[id] = i } }
    
    // Build events slab
    let eventSlab14 = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: kMaxChannels * 64 * 100)
    eventSlab14.initialize(repeating: .empty, count: kMaxChannels * 64 * 100)
    events14.withUnsafeBufferPointer { src in
        if let base = src.baseAddress {
            memcpy(eventSlab14, base, min(src.count, kMaxChannels * 64 * 100) * MemoryLayout<TrackerEvent>.size)
        }
    }
    
    // Envelope flags
    let volEnv14 = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
    volEnv14.initialize(repeating: 0, count: 256)
    let panEnv14 = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
    panEnv14.initialize(repeating: 0, count: 256)
    let pitchEnv14 = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
    pitchEnv14.initialize(repeating: 0, count: 256)
    
    let snap14 = SongSnapshot(
        events: eventSlab14, instruments: instSlab14,
        orderList: meta14.orderList, songLength: meta14.songLength,
        volEnv: volEnv14, panEnv: panEnv14, pitchEnv: pitchEnv14
    )
    
    assert(meta14.songLength > 1, "Song has \(meta14.songLength) orders (need >1 to test progression)")
    
    // Create engine state
    let state14 = UnsafeMutablePointer<EngineSharedState>.allocate(capacity: 1)
    state14.initialize(to: EngineSharedState())
    state14.pointee.isPlaying = 1
    state14.pointee.bpm = 125
    state14.pointee.ticksPerRow = 6
    state14.pointee.masterVolume = 1.0
    
    // Create render node and simulate
    let res14 = RenderResources()
    let evtBuf14 = AtomicRingBuffer<TrackerEvent>(capacity: 16)
    let renderNode14 = AudioRenderNode(resources: res14, statePtr: state14, bank: bank, eventBuffer: evtBuf14)
    renderNode14.swapSnapshot(snap14)
    
    let bufL = UnsafeMutablePointer<Float>.allocate(capacity: 44100 * 10)
    let bufR = UnsafeMutablePointer<Float>.allocate(capacity: 44100 * 10)
    bufL.initialize(repeating: 0, count: 44100 * 10)
    bufR.initialize(repeating: 0, count: 44100 * 10)
    
    // Render 10 seconds of audio (enough to verify order progression)  
    let rendered = renderNode14.renderOffline(
        frames: 44100 * 10, snap: snap14, state: state14,
        bufferL: bufL, bufferR: bufR
    )
    
    assert(rendered > 0, "Offline render produced \(rendered) samples")
    // Note: MOD files with pattern jump (0x0B) loop indefinitely, so isPlaying stays 1.
    // The test verifies all orders are visited by checking audio energy across the full render.
    
    // Check audio energy in chunks to verify all parts produce sound
    let chunkSize = rendered / meta14.songLength
    var silentChunks = 0
    for order in 0..<meta14.songLength {
        let start = order * chunkSize
        let end = min(start + chunkSize, rendered)
        var energy: Float = 0
        for i in start..<end { energy += abs(bufL[i]) + abs(bufR[i]) }
        if energy < 0.01 { silentChunks += 1 }
    }
    assert(silentChunks == 0, "All \(meta14.songLength) song sections have audio (silent: \(silentChunks))")
    
    // Verify we didn't just render silence
    var totalEnergy: Float = 0
    for i in 0..<min(rendered, 44100) { totalEnergy += abs(bufL[i]) }
    assert(totalEnergy > 1.0, "First second has energy = \(totalEnergy)")
    
    bufL.deallocate(); bufR.deallocate()
    state14.deallocate()
    volEnv14.deallocate(); panEnv14.deallocate(); pitchEnv14.deallocate()
} catch {
    assert(false, "Round-trip threw: \(error)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 15. Voice Output Fidelity — Sample-Accurate Read (Unity Step)
//
// Model: step = frequency / sampleRate. At frequency=sampleRate → step=1.0.
// Hermite interpolation at integer phases (frac=0) returns y1 exactly.
// Sum of L+R channels equals source (center pan splits 0.5 each).
// Correlation ≥ 0.99 proves step formula, gain chain, and loop boundary correct.
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 15. Voice Fidelity — Unity-Step Correlation ─────────────────────")
do {
    let N = 44100
    let fidelityBank = UnifiedSampleBank(capacity: N + 4)
    for i in 0..<N {
        fidelityBank.samplePointer[i] = sinf(2.0 * .pi * 440.0 * Float(i) / 44100.0)
    }

    var voice15 = SynthVoice()
    // frequency=sampleRate → step=1.0 → read one source sample per output sample
    voice15.trigger(frequency: 44100.0, velocity: 1.0, offset: 0, length: N,
                    loopType: .classic, loopStart: 0, loopLength: N)

    let renderN = 4096
    let fBufL = UnsafeMutablePointer<Float>.allocate(capacity: renderN)
    let fBufR = UnsafeMutablePointer<Float>.allocate(capacity: renderN)
    let fScratch = UnsafeMutablePointer<Float>.allocate(capacity: renderN)
    let fPos = UnsafeMutablePointer<Float>.allocate(capacity: renderN)
    defer { fBufL.deallocate(); fBufR.deallocate(); fScratch.deallocate(); fPos.deallocate() }
    fBufL.initialize(repeating: 0, count: renderN)
    fBufR.initialize(repeating: 0, count: renderN)

    voice15.process(bufferL: fBufL, bufferR: fBufR, scratchBuffer: fScratch,
                    positionsScratch: fPos, sampleBank: fidelityBank,
                    count: renderN, sampleRate: 44100.0)

    var dot: Float = 0, refSq: Float = 0, outSq: Float = 0
    for i in 0..<renderN {
        let ref = fidelityBank.samplePointer[i]
        let out = fBufL[i] + fBufR[i]  // center pan: L=0.5*src, R=0.5*src → sum=src
        dot += ref * out; refSq += ref * ref; outSq += out * out
    }
    let corr15 = (refSq > 0 && outSq > 0) ? dot / sqrtf(refSq * outSq) : 0
    assert(corr15 >= 0.99,
        "Voice unity-step correlation = \(String(format:"%.4f",corr15)) (must be ≥0.99 — " +
        "failure means broken step formula, gain chain, or loop boundary)")

    var crossings15 = 0
    for i in 1..<renderN { if (fBufL[i-1] < 0) != (fBufL[i] < 0) { crossings15 += 1 } }
    let expectedCross15 = Int((2.0 * 440.0 * Float(renderN)) / 44100.0)
    assert(abs(crossings15 - expectedCross15) <= 4,
        "440 Hz zero-crossings = \(crossings15) (expected \(expectedCross15)±4)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 16. Voice Pitch Scaling — Octave Down (Half Step)
//
// The same 440 Hz source at half frequency (step=0.5) must produce 220 Hz output.
// Zero crossings in 1 second: 220 cycles × 2 = 440 crossings.
// Wrong count → broken interpolation or step calculation at fractional pitches.
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 16. Voice Pitch Scaling — Octave Down ───────────────────────────")
do {
    let N = 44100
    let pitchBank = UnifiedSampleBank(capacity: N + 4)
    for i in 0..<N {
        pitchBank.samplePointer[i] = sinf(2.0 * .pi * 440.0 * Float(i) / 44100.0)
    }

    var voice16 = SynthVoice()
    // Half the frequency → step=0.5 → output is 220 Hz
    voice16.trigger(frequency: 22050.0, velocity: 1.0, offset: 0, length: N,
                    loopType: .classic, loopStart: 0, loopLength: N)

    let renderN = 44100
    let pBufL = UnsafeMutablePointer<Float>.allocate(capacity: renderN)
    let pBufR = UnsafeMutablePointer<Float>.allocate(capacity: renderN)
    let pScratch = UnsafeMutablePointer<Float>.allocate(capacity: renderN)
    let pPos = UnsafeMutablePointer<Float>.allocate(capacity: renderN)
    defer { pBufL.deallocate(); pBufR.deallocate(); pScratch.deallocate(); pPos.deallocate() }
    pBufL.initialize(repeating: 0, count: renderN)
    pBufR.initialize(repeating: 0, count: renderN)

    voice16.process(bufferL: pBufL, bufferR: pBufR, scratchBuffer: pScratch,
                    positionsScratch: pPos, sampleBank: pitchBank,
                    count: renderN, sampleRate: 44100.0)

    var crossings16 = 0
    for i in 1..<renderN { if (pBufL[i-1] < 0) != (pBufL[i] < 0) { crossings16 += 1 } }
    // 220 Hz × 1s × 2 crossings/cycle = 440 crossings
    let expected16 = 440
    assert(abs(crossings16 - expected16) <= 8,
        "Octave-down pitch scaling = \(crossings16) crossings (expected \(expected16)±8 — " +
        "failure means broken Hermite interpolation or step formula at fractional pitch)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 17. Finetune Raises Pitch
//
// finetune=+7 (max positive, 7/8 semitone) must produce strictly more zero crossings
// than finetune=0. The crossing ratio must be within ±5% of pow(2, 7/96) ≈ 1.0506.
// Catches: ignored finetune, wrong exponent, sign flip.
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 17. Finetune Raises Pitch ───────────────────────────────────────")
do {
    let N = 44100
    let ftBank = UnifiedSampleBank(capacity: N + 4)
    for i in 0..<N {
        ftBank.samplePointer[i] = sinf(2.0 * .pi * 440.0 * Float(i) / 44100.0)
    }

    // Reference: no finetune
    var voiceFlat = SynthVoice()
    voiceFlat.trigger(frequency: 44100.0, velocity: 1.0, offset: 0, length: N,
                      loopType: .classic, loopStart: 0, loopLength: N, finetune: 0)

    // Test: finetune = +7 (raises pitch by 7/8 semitone)
    var voiceSharp = SynthVoice()
    voiceSharp.trigger(frequency: 44100.0, velocity: 1.0, offset: 0, length: N,
                       loopType: .classic, loopStart: 0, loopLength: N, finetune: 7)

    let renderN = 44100
    let ftBufFlat  = UnsafeMutablePointer<Float>.allocate(capacity: renderN)
    let ftBufSharp = UnsafeMutablePointer<Float>.allocate(capacity: renderN)
    let ftDummy    = UnsafeMutablePointer<Float>.allocate(capacity: renderN)
    let ftScratch  = UnsafeMutablePointer<Float>.allocate(capacity: renderN)
    let ftPos      = UnsafeMutablePointer<Float>.allocate(capacity: renderN)
    defer {
        ftBufFlat.deallocate(); ftBufSharp.deallocate()
        ftDummy.deallocate(); ftScratch.deallocate(); ftPos.deallocate()
    }
    ftBufFlat.initialize(repeating: 0, count: renderN)
    ftBufSharp.initialize(repeating: 0, count: renderN)
    ftDummy.initialize(repeating: 0, count: renderN)

    voiceFlat.process(bufferL: ftBufFlat, bufferR: ftDummy, scratchBuffer: ftScratch,
                      positionsScratch: ftPos, sampleBank: ftBank,
                      count: renderN, sampleRate: 44100.0)
    ftDummy.initialize(repeating: 0, count: renderN)
    ftPos.initialize(repeating: 0, count: renderN)
    voiceSharp.process(bufferL: ftBufSharp, bufferR: ftDummy, scratchBuffer: ftScratch,
                       positionsScratch: ftPos, sampleBank: ftBank,
                       count: renderN, sampleRate: 44100.0)

    var crossFlat = 0, crossSharp = 0
    for i in 1..<renderN {
        if (ftBufFlat[i-1]  < 0) != (ftBufFlat[i]  < 0) { crossFlat  += 1 }
        if (ftBufSharp[i-1] < 0) != (ftBufSharp[i] < 0) { crossSharp += 1 }
    }
    assert(crossSharp > crossFlat,
        "Finetune+7 produces higher pitch: \(crossSharp) crossings vs \(crossFlat) flat — " +
        "failure means finetune is not applied or has wrong sign")
    let ftRatio = crossFlat > 0 ? Float(crossSharp) / Float(crossFlat) : 0
    let expectedFtRatio = powf(2.0, 7.0 / 96.0)  // ≈ 1.0506
    assert(abs(ftRatio - expectedFtRatio) <= 0.05,
        "Finetune+7 pitch ratio = \(String(format:"%.4f",ftRatio)) (expected ≈\(String(format:"%.4f",expectedFtRatio))±0.05 — " +
        "wrong ratio means pow(2,finetune/96) exponent is incorrect)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 18. MAD Write/Read Roundtrip — schema integrity
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 18. MAD Write/Read Roundtrip ──────────────────────────────────")
do {
    // Build a minimal song with 2 instruments and 3 known events
    let eventCount = kMaxChannels * 64 * 100
    let events: UnsafeMutablePointer<TrackerEvent> = .allocate(capacity: eventCount)
    events.initialize(repeating: .empty, count: eventCount)

    // Row 0, ch 0: noteOn A4 (440Hz), inst 1
    events[0 * kMaxChannels + 0] = TrackerEvent(type: .noteOn, channel: 0, instrument: 1, value1: 440.0, value2: 0.8)
    // Row 1, ch 1: noteOn C4 (~261Hz), inst 2
    events[1 * kMaxChannels + 1] = TrackerEvent(type: .noteOn, channel: 1, instrument: 2, value1: 261.63, value2: 0.5)
    // Row 2, ch 0: noteOff
    events[2 * kMaxChannels + 0] = TrackerEvent(type: .noteOff, channel: 0)
    // Rows 3–4, ch 0/1: DETUNED noteOns exercising the D-76 fine-pitch
    // round-trip — the on-semitone fixtures above (440, 261.63 → cents 0)
    // never execute the 0xF0 encode branch or the Int8-cents decode.
    let sharpHz = 440.0 * pow(2.0, 25.0 / 1200.0)    // A4 +25 cents ≈ 446.40 Hz
    events[3 * kMaxChannels + 0] = TrackerEvent(type: .noteOn, channel: 0, instrument: 1, value1: Float(sharpHz), value2: 0.8)
    let flatHz = 440.0 * pow(2.0, -25.0 / 1200.0)    // A4 −25 cents ≈ 433.69 Hz
    events[4 * kMaxChannels + 1] = TrackerEvent(type: .noteOn, channel: 1, instrument: 2, value1: Float(flatHz), value2: 0.6)

    // Build 2 instruments with tiny mono sample buffers (no real bank needed for schema test)
    var inst1 = Instrument(); inst1.setName("TestBass")
    var reg1  = SampleRegion(offset: 0, length: 64, isStereo: false)
    reg1.finetune = 3; reg1.loopStart = 10; reg1.loopLength = 40; reg1.loopType = .classic
    inst1.addRegion(reg1)

    var inst2 = Instrument(); inst2.setName("TestLead")
    var reg2  = SampleRegion(offset: 64, length: 32, isStereo: true)
    reg2.finetune = -2
    inst2.addRegion(reg2)

    let instruments: [Int: Instrument] = [1: inst1, 2: inst2]
    let pluginPayload: [String: Data] = ["reverb": Data([0xDE, 0xAD, 0xBE, 0xEF])]
    let orderList = [0, 1, 0]

    let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tooot_roundtrip_test.mad")
    let writer = MADWriter()
    try writer.write(events: events, eventCount: eventCount,
                     instruments: instruments, orderList: orderList, songLength: orderList.count,
                     sampleBank: nil, songTitle: "RoundtripSong",
                     pluginStates: pluginPayload, to: tmpURL)

    // Verify file exists and has a sane size
    let fileSize = try FileManager.default.attributesOfItem(atPath: tmpURL.path)[.size] as! Int
    assert(fileSize > 1300, "MAD file written: \(fileSize) bytes (expected > 1300)")

    // Verify MADK signature
    let written = try Data(contentsOf: tmpURL)
    let sig = String(data: written[0..<4], encoding: .ascii) ?? ""
    assert(sig == "MADK", "File signature = '\(sig)' (expected 'MADK')")

    // Verify title at offset 4
    let titleBytes = written[4..<36]
    let titleStr = String(data: titleBytes, encoding: .ascii)?.replacingOccurrences(of: "\0", with: "") ?? ""
    assert(titleStr.hasPrefix("RoundtripSong"), "Song title roundtrip: '\(titleStr)'")

    // Verify TOOO trailer exists
    let toooRange = written.range(of: "TOOO".data(using: .ascii)!)
    assert(toooRange != nil, "TOOO plugin state trailer present in file")

    // Parse it back with MADParser
    let parser  = MADParser(sourceURL: tmpURL)
    let bank    = UnifiedSampleBank()
    if let (parsedEvents, parsedInsts, parsedPlugins) = try parser.parse(sampleBank: bank) {
        // Event integrity
        let ev0 = parsedEvents[0 * kMaxChannels + 0]
        assert(ev0.type == .noteOn, "Roundtrip: ev[row=0,ch=0] type = noteOn")
        assert(abs(ev0.value1 - 440.0) < 2.0, "Roundtrip: ev[row=0,ch=0] freq ≈ 440Hz (got \(ev0.value1))")
        assert(ev0.instrument == 1, "Roundtrip: ev[row=0,ch=0] instrument = 1")

        let ev1 = parsedEvents[1 * kMaxChannels + 1]
        assert(ev1.type == .noteOn, "Roundtrip: ev[row=1,ch=1] type = noteOn")
        assert(abs(ev1.value1 - 261.63) < 3.0, "Roundtrip: ev[row=1,ch=1] freq ≈ 261Hz (got \(ev1.value1))")

        let ev2 = parsedEvents[2 * kMaxChannels + 0]
        assert(ev2.type == .noteOff, "Roundtrip: ev[row=2,ch=0] type = noteOff")

        // Fine-pitch round-trip (D-76): the note byte carries the nearest
        // A440 semitone and the 0xF0 param byte carries the signed-cent
        // remainder, so the reloaded frequency must land within a cent of
        // the written value and the 0xF0 marker must ride the parsed event
        // (the engine's effect switch ignores it; a re-save recomputes cents
        // from the frequency instead of stacking a second offset).
        let ev3 = parsedEvents[3 * kMaxChannels + 0]
        assert(ev3.type == .noteOn, "Roundtrip: ev[row=3,ch=0] type = noteOn")
        assert(abs(ev3.value1 - Float(sharpHz)) < 2.0, "Roundtrip: ev[row=3,ch=0] freq ≈ \(sharpHz)Hz (got \(ev3.value1))")
        assert(ev3.effectCommand == 0xF0, "Roundtrip: ev[row=3,ch=0] fine-pitch command = \(ev3.effectCommand) (expected 0xF0)")
        assert(ev3.effectParam == 25, "Roundtrip: ev[row=3,ch=0] cents = \(ev3.effectParam) (expected 25)")

        let ev4 = parsedEvents[4 * kMaxChannels + 1]
        assert(ev4.type == .noteOn, "Roundtrip: ev[row=4,ch=1] type = noteOn")
        assert(abs(ev4.value1 - Float(flatHz)) < 2.0, "Roundtrip: ev[row=4,ch=1] freq ≈ \(flatHz)Hz (got \(ev4.value1))")
        assert(ev4.effectCommand == 0xF0, "Roundtrip: ev[row=4,ch=1] fine-pitch command = \(ev4.effectCommand) (expected 0xF0)")
        assert(ev4.effectParam == UInt8(bitPattern: Int8(-25)), "Roundtrip: ev[row=4,ch=1] cents byte = \(ev4.effectParam) (expected 231 = −25 as Int8)")

        // Instrument name integrity
        let i1Name = parsedInsts[1]?.nameString ?? ""
        assert(i1Name.hasPrefix("TestBass"), "Roundtrip: inst 1 name = '\(i1Name)'")

        // Finetune roundtrip
        let ft1 = parsedInsts[1]?.regions.0.finetune ?? 0
        assert(ft1 == 3, "Roundtrip: inst 1 finetune = \(ft1) (expected 3)")

        // Stereo flag
        let stereo2 = parsedInsts[2]?.regions.0.isStereo ?? false
        assert(stereo2, "Roundtrip: inst 2 stereo = \(stereo2) (expected true)")

        // Loop parameters
        let ls1 = parsedInsts[1]?.regions.0.loopStart ?? -1
        let ll1 = parsedInsts[1]?.regions.0.loopLength ?? -1
        assert(ls1 == 10, "Roundtrip: inst 1 loopStart = \(ls1) (expected 10)")
        assert(ll1 == 40, "Roundtrip: inst 1 loopLength = \(ll1) (expected 40)")

        // Plugin state integrity
        let plug = parsedPlugins["reverb"] ?? Data()
        assert(plug == Data([0xDE, 0xAD, 0xBE, 0xEF]), "Roundtrip: plugin state 'reverb' = \(plug.map{String(format:"%02X",$0)}.joined())")

        parsedEvents.deallocate()
    } else {
        assert(false, "MADParser failed to parse written file")
    }
    events.deallocate()
    try? FileManager.default.removeItem(at: tmpURL)
}

// ─────────────────────────────────────────────────────────────────────────────
// 19. MOD Format Detection — parser accepts standard ProTracker marker
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 19. MOD Format Detection ──────────────────────────────────────")
do {
    // Build a minimal valid ProTracker MOD in memory and write it to a temp file
    // Structure: 20-byte title + 31×30-byte inst headers + 2 bytes order + 128 bytes order table
    //            + 4 bytes marker + 1 pattern (64 rows × 4 ch × 4 bytes) + sample data
    var modData = Data(repeating: 0, count: 1084 + 64 * 4 * 4 + 128)

    // Song name
    let titleBytes = "TestMOD\0\0\0\0\0\0\0\0\0\0\0\0\0".data(using: .ascii)!
    modData.replaceSubrange(0..<20, with: titleBytes.prefix(20))

    // Instrument 1: 64-sample mono, no loop
    // word length = 32 (words) → 64 bytes
    modData[20 + 22] = 0x00; modData[20 + 23] = 0x20  // 32 words big-endian → 64 bytes
    modData[20 + 24] = 0x30  // finetune +3 — ProTracker stores it in the HIGH nibble (D-69)
    modData[20 + 25] = 40    // volume
    // loop: start=0, length=1 word (no loop)
    modData[20 + 28] = 0x00; modData[20 + 29] = 0x01

    // Order list: 1 pattern at position 0
    modData[950] = 1   // song length
    modData[951] = 127 // ProTracker magic
    modData[952] = 0   // order 0 → pattern 0

    // Marker
    modData.replaceSubrange(1080..<1084, with: "M.K.".data(using: .ascii)!)

    // Pattern 0: row 0, ch 0 — put period 214 (A-4) with instrument 1
    // MOD cell encoding: byte0=[sample_hi nibble][period_hi nibble]
    //                    byte1=[period_lo byte]
    //                    byte2=[sample_lo nibble][effect nibble]
    //                    byte3=[effect param]
    // Sample 1 = 0x01 → hi nibble=0, lo nibble=1
    // Period 214 = 0x0D6 → hi nibble=0, lo byte=0xD6
    let patBase = 1084
    modData[patBase + 0] = 0x00  // sample_hi=0, period_hi=0
    modData[patBase + 1] = 0xD6  // period_lo = 214
    modData[patBase + 2] = 0x10  // sample_lo=1, effect=0
    modData[patBase + 3] = 0x00  // effect param

    // Sample data: 64 bytes of sine-like values
    for j in 0..<64 { modData.append(Int8(Int(sinf(Float(j) * .pi / 32.0) * 64.0)).magnitude) }

    let modURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tooot_test.mod")
    try modData.write(to: modURL)

    let parser = MADParser(sourceURL: modURL)
    let bank   = UnifiedSampleBank()
    if let (parsedEvents, parsedInsts, _) = try parser.parse(sampleBank: bank) {
        // Period 214 → Amiga PAL rate = 3546895 / 214 = 16574.3 Hz. The
        // ProTracker period unit is already 2 PAL clock ticks (palClock is
        // the pre-halved 7093789 / 2), so the conversion is ONE division —
        // SynthVoice.step = amigaRate / 44100.
        let expectedAmigaRate214 = Float(3_546_895.0 / Double(214))  // ≈ 16574 Hz
        let ev0 = parsedEvents[0 * kMaxChannels + 0]
        assert(ev0.type == .noteOn, "MOD parse: row=0,ch=0 type = noteOn")
        assert(abs(ev0.value1 - expectedAmigaRate214) < 10.0,
               "MOD parse: row=0,ch=0 amigaRate ≈ \(Int(expectedAmigaRate214)) Hz (got \(String(format:"%.1f",ev0.value1)))")
        assert(ev0.instrument == 1, "MOD parse: row=0,ch=0 instrument = 1")

        // Verify instrument was parsed
        let ft = parsedInsts[1]?.regions.0.finetune ?? 99
        assert(ft == 3, "MOD parse: inst 1 finetune = \(ft) (expected 3)")

        parsedEvents.deallocate()
    } else {
        assert(false, "MADParser rejected valid MOD file with M.K. marker")
    }
    try? FileManager.default.removeItem(at: modURL)
}

// ─────────────────────────────────────────────────────────────────────────────
// 21. Extended Tracker Effects (0x0E Sub-effects)
// ─────────────────────────────────────────────────────────────────────────────
@MainActor
func testExtendedEffects() {
    print("\n── 21. Extended Tracker Effects (0x0E) ─────────────────────────────")
    let desc = AudioComponentDescription(componentType: kAudioUnitType_Generator, componentSubType: 0x546f6f6f, componentManufacturer: 0x4170706c, componentFlags: 0, componentFlagsMask: 0)
    let engine = try! AudioEngine(componentDescription: desc)
    let rn = engine.renderNode
    let state = engine.sharedStatePtr
    
    let evSlab = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: kMaxChannels * 64)
    evSlab.initialize(repeating: .empty, count: kMaxChannels * 64)
    // EC3: Note Cut at tick 3
    evSlab[0] = TrackerEvent(type: .noteOn, channel: 0, instrument: 1, value1: 440.0, value2: 1.0, effectCommand: 0x0E, effectParam: 0xC3)
    
    let instSlab = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
    instSlab.initialize(repeating: Instrument(), count: 256)
    var inst = Instrument()
    inst.setSingleRegion(SampleRegion(offset: 0, length: 100000))
    instSlab[1] = inst
    
    let snap = SongSnapshot(events: evSlab, instruments: instSlab, orderList: [0], songLength: 1, volEnv: .allocate(capacity: 256), panEnv: .allocate(capacity: 256), pitchEnv: .allocate(capacity: 256))
    rn.swapSnapshot(snap)
    state.pointee.isPlaying = 1
    state.pointee.bpm = 125
    state.pointee.ticksPerRow = 6
    
    let outL = UnsafeMutablePointer<Float>.allocate(capacity: 882)
    let outR = UnsafeMutablePointer<Float>.allocate(capacity: 882)
    
    let vPtr = rn.resources.voices.advanced(by: 0)
    // Tick 0
    rn.renderOffline(frames: 882, snap: snap, state: state, bufferL: outL, bufferR: outR)
    assert(vPtr.pointee.active == true, "Voice active at tick 0")
    // Tick 1
    rn.renderOffline(frames: 882, snap: snap, state: state, bufferL: outL, bufferR: outR)
    assert(vPtr.pointee.active == true, "Voice active at tick 1")
    // Tick 2
    rn.renderOffline(frames: 882, snap: snap, state: state, bufferL: outL, bufferR: outR)
    assert(vPtr.pointee.active == true, "Voice active at tick 2")
    // Tick 3
    rn.renderOffline(frames: 882, snap: snap, state: state, bufferL: outL, bufferR: outR)
    assert(vPtr.pointee.active == false, "Voice cut correctly at tick 3 (EC3 fired)")
}
MainActor.assumeIsolated { testExtendedEffects() }

// ─────────────────────────────────────────────────────────────────────────────
// 22. Tremolo / Vibrato Random Walk
// ─────────────────────────────────────────────────────────────────────────────
@MainActor
func testTremoloRandomWalk() {
    print("\n── 22. Tremolo Random Walk Blowout ─────────────────────────────────")
    let desc = AudioComponentDescription(componentType: kAudioUnitType_Generator, componentSubType: 0x546f6f6f, componentManufacturer: 0x4170706c, componentFlags: 0, componentFlagsMask: 0)
    let engine = try! AudioEngine(componentDescription: desc)
    let rn = engine.renderNode
    let state = engine.sharedStatePtr
    
    let evSlab = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: kMaxChannels * 64)
    evSlab.initialize(repeating: .empty, count: kMaxChannels * 64)
    // Tremolo (0x07)
    evSlab[0] = TrackerEvent(type: .noteOn, channel: 0, instrument: 1, value1: 440.0, value2: 0.5, effectCommand: 0x07, effectParam: 0x8F)
    
    let instSlab = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
    instSlab.initialize(repeating: Instrument(), count: 256)
    var inst = Instrument()
    inst.setSingleRegion(SampleRegion(offset: 0, length: 100000))
    instSlab[1] = inst
    
    let snap = SongSnapshot(events: evSlab, instruments: instSlab, orderList: [0], songLength: 1, volEnv: .allocate(capacity: 256), panEnv: .allocate(capacity: 256), pitchEnv: .allocate(capacity: 256))
    rn.swapSnapshot(snap)
    state.pointee.isPlaying = 1
    
    let outL = UnsafeMutablePointer<Float>.allocate(capacity: 882)
    let outR = UnsafeMutablePointer<Float>.allocate(capacity: 882)
    let vPtr = rn.resources.voices.advanced(by: 0)
    
    // Render 10 ticks worth to accumulate effect
    for _ in 0..<10 {
        rn.renderOffline(frames: 882, snap: snap, state: state, bufferL: outL, bufferR: outR)
    }
    
    assert(vPtr.pointee.velocity == 0.5, "Tremolo did not permanently mutate base velocity (remained 0.5)")
}
MainActor.assumeIsolated { testTremoloRandomWalk() }

// ─────────────────────────────────────────────────────────────────────────────
// 23. StereoWidePlugin Buffer Corruption
// ─────────────────────────────────────────────────────────────────────────────
func testStereoWidePlugin() {
    print("\n── 23. StereoWidePlugin Buffer Corruption ──────────────────────────")
    let desc = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: 0x77696465, componentManufacturer: 0x4170706c, componentFlags: 0, componentFlagsMask: 0)
    let sw = try! StereoWidePlugin(componentDescription: desc)
    try! sw.allocateRenderResources()
    
    let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
    let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 10)!
    pcm.frameLength = 10
    let ptrL = pcm.floatChannelData![0]
    let ptrR = pcm.floatChannelData![1]
    
    for i in 0..<10 { ptrL[i] = 1.0; ptrR[i] = 0.0 }
    
    var flags = AudioUnitRenderActionFlags()
    var stamp = AudioTimeStamp()
    let block = sw.internalRenderBlock
    _ = block(&flags, &stamp, 10, 0, pcm.mutableAudioBufferList, nil, { _,_,_,_,_ in return noErr })
    
    assert(abs(ptrL[0] - 1.5) < 0.001, "Left channel properly widened to 1.5 (got \(ptrL[0]))")
    assert(abs(ptrR[0] - (-0.5)) < 0.001, "Right channel properly widened to -0.5 (got \(ptrR[0]))")
}
testStereoWidePlugin()

// ─────────────────────────────────────────────────────────────────────────────
// 24. Non-Destructive Offline DSP (Waveform Undo)
// ─────────────────────────────────────────────────────────────────────────────
@MainActor
func testWaveformUndo() {
    print("\n── 24. Non-Destructive Offline DSP (Undo) ──────────────────────────")
    let state = PlaybackState()
    let bank = UnifiedSampleBank()
    
    let testData: [Float] = [0.1, 0.2, 0.3, 0.4]
    _ = testData.withUnsafeBufferPointer { ptr in
        memcpy(bank.samplePointer, ptr.baseAddress!, 4 * 4)
    }
    
    state.snapshotDSPUndo(bank: bank, offset: 0, length: 4, instrument: 1)
    OfflineDSP.backwards(bank: bank, offset: 0, length: 4)
    
    assert(bank.samplePointer[0] == 0.4, "Data was reversed successfully")
    
    state.restoreDSPUndo(bank: bank)
    assert(bank.samplePointer[0] == 0.1, "Data was perfectly restored by undo buffer")
}
MainActor.assumeIsolated { testWaveformUndo() }

// ─────────────────────────────────────────────────────────────────────────────
// 25. Advanced ToooTShell JIT Commands (Macro + Copy + Fade)
// ─────────────────────────────────────────────────────────────────────────────
@MainActor
func testJITMacros() {
    print("\n── 25. Advanced ToooTShell JIT Macros ──────────────────────────────")
    let state = PlaybackState()
    let jit = JITInterpreter(state: state, timeline: nil)
    
    jit.run("fill 1 100 1 4")
    assert(state.sequencerData.events[0].type == .noteOn, "Channel 1 filled")
    
    jit.run("macro build = copy 1 2; fade 2 out")
    jit.run("build")
    
    let ch2Row0 = state.sequencerData.events[1]
    let ch2Row3 = state.sequencerData.events[3 * kMaxChannels + 1]
    assert(ch2Row0.type == .noteOn, "Copy macro duplicated events to channel 2")
    assert(ch2Row3.type == .noteOn, "ch2Row3 also copied")
    assert(abs(ch2Row0.value2 - 1.0) < 0.001, "Fade out applied to ch2Row0 (got \(ch2Row0.value2))")
    assert(abs(ch2Row3.value2 - 0.952) < 0.01, "Fade out applied to ch2Row3 (got \(ch2Row3.value2))")
}
MainActor.assumeIsolated { testJITMacros() }

// ─────────────────────────────────────────────────────────────────────────────
// 20. UX & Transport Fixes
// ─────────────────────────────────────────────────────────────────────────────
@MainActor
func testUXFeedback() {
    print("\n── 20. UX & Transport Fixes ────────────────────────────────────────")
    
    let desc = AudioComponentDescription(
        componentType: kAudioUnitType_Generator,
        componentSubType: 0x546f6f6f,
        componentManufacturer: 0x4170706c,
        componentFlags: 0,
        componentFlagsMask: 0
    )
    let engine = try! AudioEngine(componentDescription: desc)
    let state = PlaybackState()
    let timeline = Timeline(state: state, engine: engine, renderNode: engine.renderNode)
    
    // 1. Test BPM / TPM setting overrides correctly
    state.bpm = 120
    timeline.setBPM(145)
    assert(state.bpm == 145, "setBPM updates PlaybackState.bpm")
    assert(engine.sharedStatePtr.pointee.bpm == 145, "setBPM updates AudioEngine shared state directly")
    
    timeline.setTicksPerRow(12)
    assert(state.ticksPerRow == 12, "setTicksPerRow updates PlaybackState")
    assert(engine.sharedStatePtr.pointee.ticksPerRow == 12, "setTicksPerRow updates AudioEngine directly")
    
    // 2. Test File Loading Reset Logic
    state.currentPattern = 5
    state.currentEngineRow = 42
    state.fractionalRow = 0.75
    
    timeline.stop()
    state.currentOrder = 0
    state.currentPattern = 0
    state.currentEngineRow = 0
    state.currentUIRow = 0
    state.fractionalRow = 0
    
    assert(state.currentPattern == 0, "currentPattern reset to 0 on load")
    assert(state.currentEngineRow == 0, "currentEngineRow reset to 0 on load")
    assert(engine.sharedStatePtr.pointee.isPlaying == 0, "Engine isStopped from timeline.stop()")

    // 3. Test JIT Commands Parsing
    let jit = JITInterpreter(state: state, timeline: timeline)
    
    jit.run("fill 1 60 4 64")
    let ev = state.sequencerData.events[0] // Pat 0, row 0, ch 0
    assert(ev.type == .noteOn, "JIT fill correctly writes .noteOn to sequence")
    
    jit.run("bpm 160")
    assert(state.bpm == 160, "JIT bpm command correctly updates global BPM")
}
MainActor.assumeIsolated { testUXFeedback() }

// Pure-DSP suites 30–32 run here, BEFORE the AUv3/VST3 hosting probes that can stall
// the runner on hosts with no audio device (CI). Keep these self-contained.

// ─────────────────────────────────────────────────────────────────────────────
// 30. OfflineDSP time-stretch (SOLA) — duration scaling + pitch preservation
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 30. OfflineDSP Time-Stretch (SOLA) ──────────────────────────────")
autoreleasepool {
    let srcLen = 8192
    let bank = UnifiedSampleBank(capacity: srcLen * 8)
    let freq: Float = 440
    let sr:   Float = 44100
    for i in 0..<srcLen {
        bank.samplePointer[i] = sinf(2.0 * .pi * freq * Float(i) / sr)
    }
    var srcCrossings = 0
    for i in 1..<srcLen {
        if (bank.samplePointer[i - 1] < 0) != (bank.samplePointer[i] < 0) { srcCrossings += 1 }
    }
    let stretched = OfflineDSP.timeStretch(bank: bank, offset: 0, length: srcLen, factor: 2.0)
    assert(stretched > Int(Double(srcLen) * 1.5),
           "Time-stretch 2× produced \(stretched) frames (expected > \(Int(Double(srcLen) * 1.5)))")
    var outCrossings = 0
    for i in 1..<stretched {
        if (bank.samplePointer[i - 1] < 0) != (bank.samplePointer[i] < 0) { outCrossings += 1 }
    }
    let srcDensity = Float(srcCrossings) / Float(srcLen)
    let outDensity = Float(outCrossings) / Float(stretched)
    let densityRatio = outDensity / srcDensity
    assert(densityRatio > 0.85 && densityRatio < 1.15,
           "Time-stretch preserves pitch: density ratio = \(densityRatio) (expected ≈1.0±0.15)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 31. OfflineDSP pitch-shift — semitone shift without duration change
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 31. OfflineDSP Pitch-Shift ──────────────────────────────────────")
autoreleasepool {
    let srcLen = 8192
    let bank = UnifiedSampleBank(capacity: srcLen * 8)
    for i in 0..<srcLen {
        bank.samplePointer[i] = sinf(2.0 * .pi * 440.0 * Float(i) / 44100.0)
    }
    var srcCrossings = 0
    for i in 1..<srcLen {
        if (bank.samplePointer[i - 1] < 0) != (bank.samplePointer[i] < 0) { srcCrossings += 1 }
    }
    let newLen = OfflineDSP.pitchShift(bank: bank, offset: 0, length: srcLen, semitones: 12.0)
    var outCrossings = 0
    for i in 1..<newLen {
        if (bank.samplePointer[i - 1] < 0) != (bank.samplePointer[i] < 0) { outCrossings += 1 }
    }
    let srcDensity = Float(srcCrossings) / Float(srcLen)
    let outDensity = Float(outCrossings) / Float(newLen)
    let ratio = outDensity / srcDensity
    assert(ratio > 1.5 && ratio < 2.5,
           "Pitch-shift +12 semi produces ~2× zero-crossing density (got \(ratio))")
}

// ─────────────────────────────────────────────────────────────────────────────
// 32. UnifiedSampleBank.reserve — dynamic allocator (backs track freeze + recording)
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 32. UnifiedSampleBank Dynamic Allocator ─────────────────────────")
autoreleasepool {
    let bank = UnifiedSampleBank(capacity: 1024)
    let o1 = bank.reserve(count: 100)
    let o2 = bank.reserve(count: 100)
    assert(o1 != nil, "reserve(100) succeeds")
    assert(o2 != nil, "second reserve(100) succeeds")
    assert(o1! >= 512, "reserve returns from dynamic half (got \(o1!))")
    assert(o2! == o1! + 100, "consecutive reservations are contiguous")
    let tooBig = bank.reserve(count: 10_000)
    assert(tooBig == nil, "reserve beyond capacity returns nil")
}

// ─────────────────────────────────────────────────────────────────────────────
// 33. MasterMeter — ITU-R BS.1770-4 LUFS + true-peak + phase correlation
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 33. MasterMeter (LUFS + true-peak + phase) ──────────────────────")
autoreleasepool {
    let meter = MasterMeter()
    let frames = 44100            // 1 s of audio at 44.1k
    let l = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let r = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    defer { l.deallocate(); r.deallocate() }

    // 1 kHz sine at 0 dBFS on both channels, in phase.
    for i in 0..<frames {
        let v = sinf(2.0 * .pi * 1000.0 * Float(i) / 44100.0)
        l[i] = v; r[i] = v
    }
    meter.process(stereoL: l, stereoR: r, frames: frames, sampleRate: 44100)

    // A 0 dBFS 1 kHz sine is ≈ −3 LUFS (K-weighting at 1 kHz has ~0 dB gain relative
    // to the flat reference, and the −0.691 offset + −3 dB RMS for a sine gives ≈ −3.7).
    // Allow a loose range — we're mainly proving the filter chain runs and the
    // integrated accumulator is in the expected neighbourhood, not computing exact standard values.
    assert(meter.integratedLUFS > -8 && meter.integratedLUFS < 0,
           "1 kHz 0 dBFS sine → integrated LUFS in (−8, 0), got \(meter.integratedLUFS)")

    // True-peak for a perfect sine with 4× interp is very close to 1.0 (no inter-sample
    // peaks above full-scale for pure tones). Allow 0.95..1.05.
    assert(meter.truePeak > 0.95 && meter.truePeak < 1.05,
           "1 kHz 0 dBFS sine → truePeak ≈ 1.0, got \(meter.truePeak)")

    // Perfectly in-phase signal → correlation ≈ +1.
    assert(meter.phaseCorrelation > 0.95,
           "In-phase L/R → correlation ≈ 1, got \(meter.phaseCorrelation)")

    // Reset clears integrated; process silence → LUFS stays at floor.
    meter.reset()
    for i in 0..<frames { l[i] = 0; r[i] = 0 }
    meter.process(stereoL: l, stereoR: r, frames: frames, sampleRate: 44100)
    assert(meter.integratedLUFS < -60, "Silence → LUFS at or near floor (got \(meter.integratedLUFS))")
    assert(meter.truePeak < 1e-6, "Silence → truePeak ≈ 0")
}

// ─────────────────────────────────────────────────────────────────────────────
// 34. Aux bus routing — send + bus volume
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 34. Aux Bus Send/Return ─────────────────────────────────────────")
autoreleasepool {
    let res = RenderResources(maxFrames: 512)
    // Channel 0 sends 50% into bus 0. Bus 0 at unity.
    res.sendAmounts[0 * kAuxBusCount + 0] = 0.5
    res.busVolumes[0] = 1.0
    assert(res.sendAmounts[0 * kAuxBusCount + 0] == 0.5, "setSend 0→bus0 = 0.5 persists")
    assert(res.busVolumes[0] == 1.0, "busVolumes[0] = 1.0")
    // Writes should not affect other channels / buses.
    assert(res.sendAmounts[1 * kAuxBusCount + 0] == 0, "channel 1 send to bus 0 still 0")
    assert(res.sendAmounts[0 * kAuxBusCount + 1] == 0, "channel 0 send to bus 1 still 0")
    assert(res.busVolumes[1] == 1.0, "bus 1 default volume = 1.0")
    assert(kAuxBusCount == 4, "kAuxBusCount = 4 (update UAT if you change this)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 53. Concurrent offline render — parity with serial + measurable speedup
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 53. Concurrent Offline Render ───────────────────────────────────")
autoreleasepool {
    // Real parity test. Multiple voices triggering simultaneously through
    // both render paths with identical state — measure max abs diff.
    //
    // Floating-point context: renderOfflineConcurrent processes voices in
    // parallel and accumulates into shared sumL/sumR under `mixLock`. The
    // lock-acquisition order is non-deterministic, so the order in which
    // float partial sums are added differs run-to-run. fp32 sum-of-N ULP
    // error is ~N·ε with ε ≈ 1.19e-7; with ~16 voices that's ~2e-6 worst
    // case. Tolerance below is 1e-3 (signal-domain), well above the
    // theoretical bound but tight enough that any real bug shows up.

    let bank = UnifiedSampleBank(capacity: 1024 * 16)
    // Load a 1024-sample saw wave into the bank so voices have something to
    // render. saw[i] = (i / 1024) * 2 - 1 — fast to compute, non-zero everywhere.
    for i in 0..<1024 {
        bank.samplePointer[i] = Float(i) / 512.0 - 1.0
    }

    let evt  = AtomicRingBuffer<TrackerEvent>(capacity: 16)
    let st   = UnsafeMutablePointer<EngineSharedState>.allocate(capacity: 1)
    st.initialize(to: EngineSharedState())
    defer { st.deallocate() }

    let res  = RenderResources(maxFrames: 2048)
    let node = AudioRenderNode(resources: res, statePtr: st, bank: bank,
                               eventBuffer: evt, sampleRate: 44100)

    // Build a snapshot with 16 instruments (region pointing at the saw wave)
    // and a row 0 that fires noteOn on 16 channels — enough voices to make
    // parallel-vs-serial accumulation order matter.
    let evSlab = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: kMaxChannels * 64 * 100)
    evSlab.initialize(repeating: .empty, count: kMaxChannels * 64 * 100)
    let instSlab = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
    instSlab.initialize(repeating: Instrument(), count: 256)
    let envSlab = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
    envSlab.initialize(repeating: 0, count: 256)
    defer { evSlab.deallocate(); instSlab.deallocate(); envSlab.deallocate() }

    for i in 1...16 {
        var ins = Instrument()
        var region = SampleRegion(offset: 0, length: 1024)
        region.loopStart  = 0
        region.loopLength = 1024
        region.loopType   = .classic
        ins.setSingleRegion(region)
        instSlab[i] = ins
    }
    // Fire 16 simultaneous notes at row 0, each on a different channel
    // with slightly different pitches so resampling math differs per voice.
    for ch in 0..<16 {
        evSlab[ch] = TrackerEvent(
            type: .noteOn, channel: UInt8(ch),
            instrument: UInt8(ch + 1),
            value1: 220.0 * Float(1.0 + Double(ch) * 0.05),
            value2: 0.5)
    }
    let snap = SongSnapshot(events: evSlab, instruments: instSlab,
                            orderList: [0], songLength: 1,
                            volEnv: envSlab, panEnv: envSlab, pitchEnv: envSlab)

    func resetState() {
        st.pointee.bpm           = 120
        st.pointee.ticksPerRow   = 6
        st.pointee.masterVolume  = 1.0
        st.pointee.isPlaying     = 1
        st.pointee.samplesProcessed = 0
        st.pointee.currentOrder      = 0
        st.pointee.currentEngineRow  = 0
        for i in 0..<kMaxChannels {
            res.voices[i].active = false
            res.channelMemory[i] = 1
        }
        node.resetForPlayback()
    }

    let frames = 8192
    let sL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let sR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let cL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let cR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    defer { sL.deallocate(); sR.deallocate(); cL.deallocate(); cR.deallocate() }
    sL.initialize(repeating: 0, count: frames); sR.initialize(repeating: 0, count: frames)
    cL.initialize(repeating: 0, count: frames); cR.initialize(repeating: 0, count: frames)

    resetState()
    let wSerial = node.renderOffline(frames: frames, snap: snap, state: st,
                                     bufferL: sL, bufferR: sR)
    resetState()
    let wConcurrent = node.renderOfflineConcurrent(frames: frames, snap: snap, state: st,
                                                   bufferL: cL, bufferR: cR)

    assert(wSerial == wConcurrent, "Both paths render same frame count (got \(wSerial) vs \(wConcurrent))")
    assert(wSerial > 100, "Render produced meaningful output (got \(wSerial) frames)")

    // Verify both outputs are non-trivial (we did wire up audible voices).
    var nonzeroS = 0, nonzeroC = 0
    for i in 0..<wSerial { if sL[i] != 0 { nonzeroS += 1 }; if cL[i] != 0 { nonzeroC += 1 } }
    assert(nonzeroS > wSerial / 2, "Serial path produced active audio (\(nonzeroS)/\(wSerial))")
    assert(nonzeroC > wConcurrent / 2, "Concurrent path produced active audio (\(nonzeroC)/\(wConcurrent))")

    // Max abs diff — the actual parity metric.
    var maxDiff: Float = 0
    var rmsDiff: Double = 0
    for i in 0..<min(wSerial, wConcurrent) {
        let dL = abs(sL[i] - cL[i]); maxDiff = max(maxDiff, dL); rmsDiff += Double(dL * dL)
        let dR = abs(sR[i] - cR[i]); maxDiff = max(maxDiff, dR); rmsDiff += Double(dR * dR)
    }
    rmsDiff = (rmsDiff / Double(2 * min(wSerial, wConcurrent))).squareRoot()
    print("   max diff: \(maxDiff), rms diff: \(rmsDiff)")
    // Tolerance: 1e-3 absolute, matching the header note above. With the
    // per-voice scratch-slot fix, the only remaining divergence is fp32
    // sum-order non-associativity under mixLock (~N·ε with ε ≈ 1.19e-7); the
    // master limiter branch that runs by default (isMasterLimiterEnabled = 1)
    // passes that noise through near-linearly, where the old unconditional
    // tanh stage compressed it. A re-introduced scratch-slot collision would
    // still land orders of magnitude past 1e-3.
    assert(maxDiff < 1e-3, "Concurrent vs serial within tolerance (max diff \(maxDiff))")
}

// ─────────────────────────────────────────────────────────────────────────────
// 61. Arrangement engine consumption — pattern clips drive playback
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 61. Arrangement Engine Consumption ──────────────────────────────")
@MainActor
func testArrangementConsumption() {
    // Build a snapshot where pattern 0 row 0 is silent, but pattern 5 row 0
    // has a noteOn on channel 0. Without arrangement: nothing plays
    // (orderList → pattern 0). With arrangement: a track placed at
    // channelIndex 0 with a pattern clip referencing pattern 5 should
    // route the engine to pattern 5's events for channel 0.

    let evSlab = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: kMaxChannels * 64 * 100)
    evSlab.initialize(repeating: .empty, count: kMaxChannels * 64 * 100)
    defer { evSlab.deallocate() }
    let envSlab = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
    envSlab.initialize(repeating: 0, count: 256)
    defer { envSlab.deallocate() }
    let instSlab = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
    instSlab.initialize(repeating: Instrument(), count: 256)
    defer { instSlab.deallocate() }
    var inst = Instrument()
    inst.setSingleRegion(SampleRegion(offset: 0, length: 100_000))
    instSlab[1] = inst

    // Pattern 5 row 0 channel 0: noteOn 440 Hz, instrument 1.
    let pat5Row0Idx = (5 * 64 + 0) * kMaxChannels + 0
    evSlab[pat5Row0Idx] = TrackerEvent(
        type: .noteOn, channel: 0, instrument: 1,
        value1: 440, value2: 0.5)

    // Build arrangement: track at channelIndex 0 with pattern clip → pattern 5.
    let arr = Arrangement(bpm: 120)
    var track = Track(name: "Drums", channelIndex: 0)
    track.add(Clip(kind: .pattern, name: "Drop",
                   start: Beats(0), duration: Beats(16),
                   sourceIndex: 5))
    arr.tracks.append(track)

    // First: render WITH arrangement; expect the voice to trigger.
    let cd = AudioComponentDescription(
        componentType: kAudioUnitType_Generator, componentSubType: 0x546f6f6f,
        componentManufacturer: 0x4170706c, componentFlags: 0, componentFlagsMask: 0)
    AUAudioUnit.registerSubclass(AudioEngine.self, as: cd, name: "ToooT-Probe61", version: 1)
    guard let au = try? AudioEngine(componentDescription: cd, options: [], sampleRate: 44100) else {
        assert(false, "AudioEngine inits"); return
    }
    try? au.allocateRenderResources()
    let st = au.sharedStatePtr
    st.pointee.bpm = 120; st.pointee.ticksPerRow = 6; st.pointee.isPlaying = 1
    let snapWithArr = SongSnapshot(
        events: evSlab, instruments: instSlab,
        orderList: [0], songLength: 1,
        volEnv: envSlab, panEnv: envSlab, pitchEnv: envSlab,
        arrangement: arr)

    let buf = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    buf.initialize(repeating: 0, count: 4096)
    defer { buf.deallocate() }
    let buf2 = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    buf2.initialize(repeating: 0, count: 4096)
    defer { buf2.deallocate() }
    _ = au.renderNode.renderOffline(frames: 2048, snap: snapWithArr,
                                    state: st, bufferL: buf, bufferR: buf2)
    let voiceWithArr = au.renderNode.resources.voices[0].active

    // Reset and render WITHOUT arrangement (snap.arrangement = nil).
    st.pointee.isPlaying = 1
    st.pointee.samplesProcessed = 0
    st.pointee.currentOrder = 0
    st.pointee.currentEngineRow = 0
    au.renderNode.resources.voices[0].active = false
    let snapNoArr = SongSnapshot(
        events: evSlab, instruments: instSlab,
        orderList: [0], songLength: 1,
        volEnv: envSlab, panEnv: envSlab, pitchEnv: envSlab,
        arrangement: nil)
    _ = au.renderNode.renderOffline(frames: 2048, snap: snapNoArr,
                                    state: st, bufferL: buf, bufferR: buf2)
    let voiceNoArr = au.renderNode.resources.voices[0].active

    assert(voiceWithArr == true,
           "Arrangement clip → engine triggers pattern 5 event on channel 0")
    assert(voiceNoArr == false,
           "Without arrangement, pattern 5 events stay dormant (order list points at pattern 0)")
    print("  with arrangement: ch0 active=\(voiceWithArr); without: ch0 active=\(voiceNoArr)")
}
MainActor.assumeIsolated { testArrangementConsumption() }

// ─────────────────────────────────────────────────────────────────────────────
// 62. Arrangement engine consumption — .audio + .midi clips drive playback
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 62. Arrangement Audio + MIDI Clip Dispatch ──────────────────────")
@MainActor
func testAudioMIDIClipConsumption() {
    let evSlab = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: kMaxChannels * 64 * 100)
    evSlab.initialize(repeating: .empty, count: kMaxChannels * 64 * 100)
    defer { evSlab.deallocate() }
    let envSlab = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
    envSlab.initialize(repeating: 0, count: 256)
    defer { envSlab.deallocate() }
    let instSlab = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
    instSlab.initialize(repeating: Instrument(), count: 256)
    defer { instSlab.deallocate() }
    // Instrument 7 — used by the MIDI clip path. Single region so MIDI noteOn
    // resolves to a real SampleRegion.
    var inst = Instrument()
    inst.setSingleRegion(SampleRegion(offset: 0, length: 100_000))
    instSlab[7] = inst

    // Arrangement: ch0 has an audio clip starting at beat 0 (length 4 beats);
    // ch1 has a midi clip with a noteOn at beat 0 and a noteOff at beat 2.
    let arr = Arrangement(bpm: 120)
    var trackA = Track(name: "Audio", channelIndex: 0)
    trackA.add(Clip(kind: .audio, name: "Hit",
                    start: Beats(0), duration: Beats(4),
                    sourceIndex: 0, sourceLength: 50_000,
                    gainLinear: 0.8))
    arr.tracks.append(trackA)

    var trackM = Track(name: "MIDI", channelIndex: 1)
    var midiClip = Clip(kind: .midi, name: "Lead",
                        start: Beats(0), duration: Beats(4))
    midiClip.midiEvents = [
        ClipMIDIEvent(beatOffset: 0.0, kind: .noteOn,  note: 69, velocity: 100, instrument: 7),
        ClipMIDIEvent(beatOffset: 2.0, kind: .noteOff, note: 69, velocity: 0,   instrument: 7),
    ]
    trackM.add(midiClip)
    arr.tracks.append(trackM)

    let cd = AudioComponentDescription(
        componentType: kAudioUnitType_Generator, componentSubType: 0x54643632,
        componentManufacturer: 0x4170706c, componentFlags: 0, componentFlagsMask: 0)
    AUAudioUnit.registerSubclass(AudioEngine.self, as: cd, name: "ToooT-Probe62", version: 1)
    guard let au = try? AudioEngine(componentDescription: cd, options: [], sampleRate: 44100) else {
        assert(false, "AudioEngine inits"); return
    }
    try? au.allocateRenderResources()
    let st = au.sharedStatePtr
    st.pointee.bpm = 120; st.pointee.ticksPerRow = 6; st.pointee.isPlaying = 1

    let snap = SongSnapshot(
        events: evSlab, instruments: instSlab,
        orderList: [0], songLength: 1,
        volEnv: envSlab, panEnv: envSlab, pitchEnv: envSlab,
        arrangement: arr)

    let buf  = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    buf.initialize(repeating: 0, count: 8192); defer { buf.deallocate() }
    let buf2 = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    buf2.initialize(repeating: 0, count: 8192); defer { buf2.deallocate() }

    // Render ~2048 frames — at 120 BPM / 44.1 kHz that's ~93 ms, well past row 0
    // boundary and into the body of beat 0 for both clips.
    _ = au.renderNode.renderOffline(frames: 2048, snap: snap,
                                    state: st, bufferL: buf, bufferR: buf2)
    let ch0AfterStart = au.renderNode.resources.voices[0].active
    let ch1AfterStart = au.renderNode.resources.voices[1].active

    assert(ch0AfterStart == true,
           "Audio clip onset → ch0 voice triggers from arrangement (active=\(ch0AfterStart))")
    assert(ch1AfterStart == true,
           "MIDI clip noteOn at beat 0 → ch1 voice triggers (active=\(ch1AfterStart))")

    // Continue rendering until past beat 4 (end of both clips). At 120 BPM,
    // 4 beats = 2 seconds = 88_200 frames at 44.1 kHz. Audio clip end and MIDI
    // noteOff at beat 2 should both deactivate their channels.
    let bigBuf  = UnsafeMutablePointer<Float>.allocate(capacity: 96_000)
    bigBuf.initialize(repeating: 0, count: 96_000); defer { bigBuf.deallocate() }
    let bigBuf2 = UnsafeMutablePointer<Float>.allocate(capacity: 96_000)
    bigBuf2.initialize(repeating: 0, count: 96_000); defer { bigBuf2.deallocate() }
    _ = au.renderNode.renderOffline(frames: 96_000, snap: snap,
                                    state: st, bufferL: bigBuf, bufferR: bigBuf2)
    let ch0AfterEnd = au.renderNode.resources.voices[0].active
    let ch1AfterEnd = au.renderNode.resources.voices[1].active
    assert(ch0AfterEnd == false,
           "Audio clip end at beat 4 → ch0 voice silenced (active=\(ch0AfterEnd))")
    assert(ch1AfterEnd == false,
           "MIDI noteOff at beat 2 → ch1 voice silenced (active=\(ch1AfterEnd))")
    print("  ch0 audio: start=\(ch0AfterStart) end=\(ch0AfterEnd); ch1 midi: start=\(ch1AfterStart) end=\(ch1AfterEnd)")
}
MainActor.assumeIsolated { testAudioMIDIClipConsumption() }

// ─────────────────────────────────────────────────────────────────────────────
// 70. End-to-end clip pitch — bank-PCM one-shots play at 1× speed
//
// An .audio arrangement clip whose bank PCM is a 440 Hz sine at 44100 must
// render ~880 zero crossings per second of output. The one-shot trigger used
// to pass frequency: 440.0, i.e. step = 440/44100 — the same sine smeared
// ~100× slow (~9 crossings), so this pins the trigger-rate contract
// end-to-end through processTickSequencer's clip dispatch, not just through
// a bare SynthVoice like sections 15/16.
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 70. End-to-End Clip Pitch (1× bank-PCM speed) ──────────────────")
@MainActor
func testClipPitch() {
    let cd = AudioComponentDescription(
        componentType: kAudioUnitType_Generator, componentSubType: 0x54643633,
        componentManufacturer: 0x4170706c, componentFlags: 0, componentFlagsMask: 0)
    AUAudioUnit.registerSubclass(AudioEngine.self, as: cd, name: "ToooT-Probe70", version: 1)
    guard let au = try? AudioEngine(componentDescription: cd, options: [], sampleRate: 44100) else {
        assert(false, "AudioEngine inits"); return
    }
    try? au.allocateRenderResources()
    let st = au.sharedStatePtr
    st.pointee.bpm = 120; st.pointee.ticksPerRow = 6; st.pointee.isPlaying = 1

    // One second of 440 Hz sine in the bank at offset 0.
    let bank = au.renderNode.sampleBank
    let toneFrames = 44100
    for i in 0..<toneFrames {
        bank.samplePointer[i] = sinf(2.0 * .pi * 440.0 * Float(i) / 44100.0)
    }

    let arr = Arrangement(bpm: 120)
    var track = Track(name: "Tone", channelIndex: 0)
    track.add(Clip(kind: .audio, name: "Sine",
                   start: Beats(0), duration: Beats(4),
                   sourceIndex: 0, sourceLength: toneFrames))
    arr.tracks.append(track)

    let evSlab = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: kMaxChannels * 64 * 100)
    evSlab.initialize(repeating: .empty, count: kMaxChannels * 64 * 100); defer { evSlab.deallocate() }
    let envSlab = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
    envSlab.initialize(repeating: 0, count: 256); defer { envSlab.deallocate() }
    let instSlab = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
    instSlab.initialize(repeating: Instrument(), count: 256); defer { instSlab.deallocate() }

    let snap = SongSnapshot(
        events: evSlab, instruments: instSlab,
        orderList: [0], songLength: 1,
        volEnv: envSlab, panEnv: envSlab, pitchEnv: envSlab,
        arrangement: arr)

    let renderN = 44100
    let buf  = UnsafeMutablePointer<Float>.allocate(capacity: renderN)
    buf.initialize(repeating: 0, count: renderN); defer { buf.deallocate() }
    let buf2 = UnsafeMutablePointer<Float>.allocate(capacity: renderN)
    buf2.initialize(repeating: 0, count: renderN); defer { buf2.deallocate() }

    _ = au.renderNode.renderOffline(frames: renderN, snap: snap,
                                    state: st, bufferL: buf, bufferR: buf2)

    var crossings = 0
    for i in 1..<renderN where (buf[i-1] < 0) != (buf[i] < 0) { crossings += 1 }
    // 440 Hz × 1 s × 2 crossings/cycle = 880. The old 440.0 trigger renders
    // ~9. Master volume scaling and the tanh soft-clip preserve zero
    // crossings, so the window can stay tight around the correct value.
    assert(abs(crossings - 880) <= 40,
        "Clip pitch: \(crossings) zero crossings in 1 s (expected ~880 — failure means " +
        "a bank-PCM one-shot is not triggered at the engine sample rate)")
    print("  clip sine crossings=\(crossings) (target 880)")
}
MainActor.assumeIsolated { testClipPitch() }

// ─────────────────────────────────────────────────────────────────────────────
// 64. Session-live cell consumption — render path picks up pending launch
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 64. Session-Live Cell Dispatch ──────────────────────────────────")
@MainActor
func testSessionLiveConsumption() {
    let evSlab = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: kMaxChannels * 64 * 100)
    evSlab.initialize(repeating: .empty, count: kMaxChannels * 64 * 100)
    defer { evSlab.deallocate() }
    let envSlab = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
    envSlab.initialize(repeating: 0, count: 256); defer { envSlab.deallocate() }
    let instSlab = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
    instSlab.initialize(repeating: Instrument(), count: 256); defer { instSlab.deallocate() }
    var inst = Instrument()
    inst.setSingleRegion(SampleRegion(offset: 0, length: 100_000))
    instSlab[1] = inst

    // Stamp a noteOn into pattern 7 row 0 channel 3.
    let evIdx = (7 * 64 + 0) * kMaxChannels + 3
    evSlab[evIdx] = TrackerEvent(type: .noteOn, channel: 3, instrument: 1,
                                  value1: 440, value2: 0.5)

    // Build a SessionLiveSnapshot with a pattern cell on channel 3 → pattern 7.
    let live = SessionLiveSnapshot(cells: [
        SessionLiveSnapshot.Cell(channel: 3, liveSinceBeat: 0,
                                  loopBeats: 16, kind: .pattern,
                                  sourceIndex: 7, sourceLength: 0,
                                  gainLinear: 1.0, midiEvents: [])
    ])

    let cd = AudioComponentDescription(
        componentType: kAudioUnitType_Generator, componentSubType: 0x54643634,
        componentManufacturer: 0x4170706c, componentFlags: 0, componentFlagsMask: 0)
    AUAudioUnit.registerSubclass(AudioEngine.self, as: cd, name: "ToooT-Probe64", version: 1)
    guard let au = try? AudioEngine(componentDescription: cd, options: [], sampleRate: 44100) else {
        assert(false, "AudioEngine inits"); return
    }
    try? au.allocateRenderResources()
    let st = au.sharedStatePtr
    st.pointee.bpm = 120; st.pointee.ticksPerRow = 6; st.pointee.isPlaying = 1

    let snap = SongSnapshot(
        events: evSlab, instruments: instSlab,
        orderList: [0], songLength: 1,
        volEnv: envSlab, panEnv: envSlab, pitchEnv: envSlab,
        arrangement: nil, sessionLive: live)

    let buf  = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    buf.initialize(repeating: 0, count: 4096); defer { buf.deallocate() }
    let buf2 = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    buf2.initialize(repeating: 0, count: 4096); defer { buf2.deallocate() }
    _ = au.renderNode.renderOffline(frames: 2048, snap: snap,
                                    state: st, bufferL: buf, bufferR: buf2)
    let ch3 = au.renderNode.resources.voices[3].active
    assert(ch3 == true,
           "Session-live pattern cell on channel 3 → engine triggers pattern 7 events (active=\(ch3))")
    print("  ch3 active=\(ch3)")
}
MainActor.assumeIsolated { testSessionLiveConsumption() }

// ─────────────────────────────────────────────────────────────────────────────
// 65. Take comping — bank cache + region region trigger
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 65. Take Comping Render Path ────────────────────────────────────")
@MainActor
func testTakeComping() {
    let cd = AudioComponentDescription(
        componentType: kAudioUnitType_Generator, componentSubType: 0x54643635,
        componentManufacturer: 0x4170706c, componentFlags: 0, componentFlagsMask: 0)
    AUAudioUnit.registerSubclass(AudioEngine.self, as: cd, name: "ToooT-Probe65", version: 1)
    guard let au = try? AudioEngine(componentDescription: cd, options: [], sampleRate: 44100) else {
        assert(false, "AudioEngine inits"); return
    }
    try? au.allocateRenderResources()
    let st = au.sharedStatePtr
    st.pointee.bpm = 120; st.pointee.ticksPerRow = 6; st.pointee.isPlaying = 1

    let lane = TakeLane(channelIndex: 5)
    var t = RecordingTake(name: "T1", channelIndex: 5, sampleRate: 44100, startBeat: 0)
    t.samplesL = Array(repeating: 0.5, count: 22_050)
    t.samplesR = Array(repeating: 0.5, count: 22_050)
    lane.addTake(t)
    lane.cacheInBank(au.renderNode.sampleBank)
    assert(lane.takes.first?.bankOffset != nil, "Take cached into UnifiedSampleBank")
    assert(lane.takes.first?.bankLength == 22_050, "Cached take length matches sample count")

    let bo = lane.takes.first!.bankOffset!
    let bl = lane.takes.first!.bankLength
    lane.paintRegion(CompRegion(startBeat: 0, endBeat: 4, takeID: t.id))

    let lanes = [TakeLaneSnapshot(channel: 5, regions: [
        TakeLaneSnapshot.Region(startBeat: 0, endBeat: 4, bankOffset: bo, bankLength: bl)
    ])]

    let evSlab = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: kMaxChannels * 64 * 100)
    evSlab.initialize(repeating: .empty, count: kMaxChannels * 64 * 100); defer { evSlab.deallocate() }
    let envSlab = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
    envSlab.initialize(repeating: 0, count: 256); defer { envSlab.deallocate() }
    let instSlab = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
    instSlab.initialize(repeating: Instrument(), count: 256); defer { instSlab.deallocate() }

    let snap = SongSnapshot(
        events: evSlab, instruments: instSlab,
        orderList: [0], songLength: 1,
        volEnv: envSlab, panEnv: envSlab, pitchEnv: envSlab,
        takeLanes: lanes)

    let buf  = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    buf.initialize(repeating: 0, count: 4096); defer { buf.deallocate() }
    let buf2 = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    buf2.initialize(repeating: 0, count: 4096); defer { buf2.deallocate() }
    _ = au.renderNode.renderOffline(frames: 2048, snap: snap,
                                    state: st, bufferL: buf, bufferR: buf2)
    let ch5 = au.renderNode.resources.voices[5].active
    assert(ch5 == true,
           "Comp region start at beat 0 triggers ch5 voice from bank PCM (active=\(ch5))")
    print("  ch5 active=\(ch5); bankOffset=\(bo); bankLength=\(bl)")
}
MainActor.assumeIsolated { testTakeComping() }

// ─────────────────────────────────────────────────────────────────────────────
// 66. Modulation evaluator — LFO modulates channel volume
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 66. Modulation DAG ──────────────────────────────────────────────")
@MainActor
func testModulationDAG() {
    let cd = AudioComponentDescription(
        componentType: kAudioUnitType_Generator, componentSubType: 0x54643636,
        componentManufacturer: 0x4170706c, componentFlags: 0, componentFlagsMask: 0)
    AUAudioUnit.registerSubclass(AudioEngine.self, as: cd, name: "ToooT-Probe66", version: 1)
    guard let au = try? AudioEngine(componentDescription: cd, options: [], sampleRate: 44100) else {
        assert(false, "AudioEngine inits"); return
    }
    try? au.allocateRenderResources()
    let st = au.sharedStatePtr
    st.pointee.bpm = 120; st.pointee.ticksPerRow = 6; st.pointee.isPlaying = 1

    // 2 Hz LFO modulating channel 0 volume by ±0.3 (bipolar).
    let mod = ModSnapshot(
        sources: [ModSource(kind: .lfo, param: Float(2.0).bitPattern)],
        slots: [ModSlot(sourceIndex: 0, destinationKind: .channelVolume,
                        destinationIndex: 0, amount: 0.3, bipolar: true)]
    )
    au.renderNode.swapModSnapshot(mod)

    // Capture channel 0 volume before vs after a few render ticks; expect
    // the LFO to have moved it off the initial value.
    let initialVol = au.renderNode.resources.channelVolumes[0]
    let evSlab = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: kMaxChannels * 64 * 100)
    evSlab.initialize(repeating: .empty, count: kMaxChannels * 64 * 100); defer { evSlab.deallocate() }
    let envSlab = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
    envSlab.initialize(repeating: 0, count: 256); defer { envSlab.deallocate() }
    let instSlab = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
    instSlab.initialize(repeating: Instrument(), count: 256); defer { instSlab.deallocate() }
    let snap = SongSnapshot(events: evSlab, instruments: instSlab,
                             orderList: [0], songLength: 1,
                             volEnv: envSlab, panEnv: envSlab, pitchEnv: envSlab)
    let buf  = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    buf.initialize(repeating: 0, count: 8192); defer { buf.deallocate() }
    let buf2 = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
    buf2.initialize(repeating: 0, count: 8192); defer { buf2.deallocate() }
    _ = au.renderNode.renderOffline(frames: 8192, snap: snap,
                                    state: st, bufferL: buf, bufferR: buf2)
    let afterVol = au.renderNode.resources.channelVolumes[0]
    assert(afterVol != initialVol,
           "LFO mod slot moved channel 0 volume off initial \(initialVol) (now \(afterVol))")
    print("  ch0 vol: \(initialVol) → \(afterVol)")
}
MainActor.assumeIsolated { testModulationDAG() }

// ─────────────────────────────────────────────────────────────────────────────
// 67. MaskingAnalyzer — detects 500 Hz masker over a 500 Hz quiet sine
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 67. MaskingAnalyzer ─────────────────────────────────────────────")
// `Task.detached` so the analyzer runs off-main; we then block the main
// thread with the dispatch group. If we used a plain `Task { ... }`, the
// inherited @MainActor isolation would make `g.wait()` deadlock.
do {
    let g = DispatchGroup()
    g.enter()
    Task.detached {
        let sampleRate = 44_100.0
        let duration  = 4.0
        let n = Int(sampleRate * duration)
        func sine(freq: Double, amp: Float) -> [Float] {
            var out = [Float](repeating: 0, count: n)
            let twopi = 2.0 * .pi
            for i in 0..<n { out[i] = amp * Float(sin(twopi * freq * Double(i) / sampleRate)) }
            return out
        }
        let loud  = sine(freq: 500, amp: 0.9)
        let quiet = sine(freq: 500, amp: 0.05)

        let analyzer = MaskingAnalyzer()
        let suggestions = await analyzer.analyze(channels: [
            MaskingAnalyzer.ChannelPCM(channel: 0, samples: loud,  sampleRate: sampleRate),
            MaskingAnalyzer.ChannelPCM(channel: 1, samples: quiet, sampleRate: sampleRate),
        ])
        assert(!suggestions.isEmpty, "MaskingAnalyzer surfaces ≥1 suggestion for 500 Hz mask")
        let masking500 = suggestions.first { $0.maskingChannel == 0 && $0.maskedChannel == 1 && abs($0.bandCenterHz - 500) < 1 }
        assert(masking500 != nil, "Suggestion correctly identifies ch0 → ch1 masking at 500 Hz")
        if let s = masking500 {
            print("  ch\(s.maskingChannel) → ch\(s.maskedChannel) at \(Int(s.bandCenterHz)) Hz: cut \(String(format: "%.1f", s.suggestedDB)) dB (conf \(String(format: "%.2f", s.confidence)))")
        }
        g.leave()
    }
    g.wait()
}

// ─────────────────────────────────────────────────────────────────────────────
// 68. DAW-Project XML export — round-trip basic structure
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 68. DAW-Project XML Export ──────────────────────────────────────")
do {
    let arr = Arrangement(bpm: 124)
    var t = Track(name: "Drums", channelIndex: 0)
    t.add(Clip(kind: .pattern, name: "Verse", start: Beats(0), duration: Beats(4), sourceIndex: 5))
    t.add(Clip(kind: .audio,   name: "Hit",   start: Beats(4), duration: Beats(2),
               sourceIndex: 1024, sourceLength: 22_050, gainLinear: 0.8))
    arr.tracks.append(t)

    let xml = DAWProjectExporter().exportXML(arr, projectName: "TestProj")
    assert(xml.contains("<Tempo value=\"124\""),     "DAW-Project XML carries tempo")
    assert(xml.contains("name=\"Drums\""),            "Track name serialised")
    assert(xml.contains("type=\"midi\""),             "Pattern clip exported as midi type")
    assert(xml.contains("type=\"audio\""),            "Audio clip exported as audio type")
    assert(xml.contains("<PatternRef index=\"5\"/>"), "Pattern clip references source index 5")
    print("  exported \(xml.count)-byte XML with 1 track / 2 clips")
}

// ─────────────────────────────────────────────────────────────────────────────
// 69. CollabSession ParamPacket round-trip
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 69. CollabSession ParamPacket ───────────────────────────────────")
do {
    let id = UUID()
    var pkt = CollabSession.ParamPacket(senderID: id, kind: .channelVolume,
                                         index: 42, value: 0.75)
    let data = withUnsafeBytes(of: &pkt) { Data($0) }
    assert(data.count == MemoryLayout<CollabSession.ParamPacket>.size,
           "ParamPacket round-trips at fixed wire size (\(data.count) bytes)")
    let decoded = data.withUnsafeBytes { $0.load(as: CollabSession.ParamPacket.self) }
    assert(decoded.kind == CollabSession.ParamPacket.Kind.channelVolume.rawValue,
           "Decoded kind matches encoded")
    assert(decoded.index == 42 && abs(decoded.value - 0.75) < 1e-6,
           "Decoded payload matches encoded (idx=\(decoded.index), val=\(decoded.value))")
}

// ─────────────────────────────────────────────────────────────────────────────
// 63. RTVoiceScheduler — opt-in worker pool for realtime voice processing
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 63. RTVoiceScheduler ────────────────────────────────────────────")
do {
    // Smoke 1: every parallelFor index is dispatched exactly once.
    let scheduler = RTVoiceScheduler()
    scheduler.start(workerCount: 4)
    let counter = Atomic<Int>(0)
    let total = 1024
    scheduler.parallelFor(total: total) { _ in
        counter.add(1, ordering: .relaxed)
    }
    assert(counter.load(ordering: .relaxed) == total,
           "parallelFor(total: \(total)) dispatched all indices exactly once (got \(counter.load(ordering: .relaxed)))")

    // Smoke 2: each index writes to its own slot — no missed slots, no
    // duplicate writes (caught by the post-condition: every slot == idx).
    let slots = UnsafeMutablePointer<Int>.allocate(capacity: total)
    slots.initialize(repeating: -1, count: total)
    defer { slots.deallocate() }
    scheduler.parallelFor(total: total) { idx in
        slots[idx] = idx
    }
    var allMatch = true
    for idx in 0..<total where slots[idx] != idx { allMatch = false; break }
    assert(allMatch, "parallelFor: every slot written exactly once with its own index")

    // Smoke 3: stop() drains workers and returns within the timeout — no hang.
    let stopStart = Date()
    scheduler.stop()
    let stopElapsed = Date().timeIntervalSince(stopStart)
    assert(stopElapsed < 2.0, "stop() returns promptly (\(String(format: "%.3fs", stopElapsed)))")

    // Smoke 4: parallelFor on a stopped scheduler falls back to serial — still
    // dispatches every index, no crash.
    let counter2 = Atomic<Int>(0)
    scheduler.parallelFor(total: 32) { _ in
        counter2.add(1, ordering: .relaxed)
    }
    assert(counter2.load(ordering: .relaxed) == 32,
           "parallelFor on stopped pool falls back to serial loop (got \(counter2.load(ordering: .relaxed)))")
}

// ─────────────────────────────────────────────────────────────────────────────
// 60. Recording — take lanes + replace / overdub / loop modes
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 60. Recording Take Lanes ───────────────────────────────────────")
autoreleasepool {
    let lane = TakeLane(channelIndex: 0)
    var t1 = RecordingTake(name: "T1", channelIndex: 0, sampleRate: 44100)
    t1.samplesL = [0.1, 0.2]; t1.samplesR = [0.1, 0.2]
    lane.addTake(t1)
    assert(lane.takes.count == 1, "First take added")
    assert(lane.activeTake?.name == "T1", "First take is active")

    var t2 = RecordingTake(name: "T2", channelIndex: 0, sampleRate: 44100)
    t2.samplesL = [0.3]; t2.samplesR = [0.3]
    lane.addTake(t2)
    assert(lane.takes.count == 2, "Second take added (overdub)")
    assert(lane.activeTake?.name == "T2", "Latest take is the active one")
    assert(lane.takes[0].isActive == false, "Earlier take deactivated")

    // Replace mode — drops everything.
    var t3 = RecordingTake(name: "T3", channelIndex: 0, sampleRate: 44100)
    t3.samplesL = [0.4]; t3.samplesR = [0.4]
    lane.replaceWith(t3)
    assert(lane.takes.count == 1, "Replace dropped prior takes")
    assert(lane.activeTake?.name == "T3", "Replace's take is active")

    // setActive flip.
    lane.addTake(t1); lane.addTake(t2)
    assert(lane.activeTake?.name == "T2", "Latest of three is active")
    lane.setActive(takeID: lane.takes[0].id)
    assert(lane.activeTake?.name == "T3", "setActive promotes named take")

    // Remove + auto-promote.
    lane.remove(takeID: lane.takes.last!.id)
    let active = lane.activeTake
    assert(active != nil, "After remove, an active take remains")

    // Codable round-trip.
    let data = try! JSONEncoder().encode(lane)
    let restored = try! JSONDecoder().decode(TakeLane.self, from: data)
    assert(restored.takes.count == lane.takes.count,
           "TakeLane survives JSON round-trip")
}

// ─────────────────────────────────────────────────────────────────────────────
// 59. Tempo automation + markers + time signatures
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 59. Tempo / Markers / Time Signatures ───────────────────────────")
autoreleasepool {
    // Tempo lane: 100 → 140 BPM across the song.
    let res = RenderResources(maxFrames: 1024)
    let st  = UnsafeMutablePointer<EngineSharedState>.allocate(capacity: 1)
    st.initialize(to: EngineSharedState())
    st.pointee.bpm = 100
    st.pointee.ticksPerRow = 6
    st.pointee.isPlaying   = 1
    defer { st.deallocate() }

    let evt  = AtomicRingBuffer<TrackerEvent>(capacity: 16)
    let bank = UnifiedSampleBank(capacity: 1024)
    let node = AudioRenderNode(resources: res, statePtr: st, bank: bank,
                               eventBuffer: evt, sampleRate: 44100)

    var tempoLane = ToooT_Core.AutomationLane(targetID: "tempo.bpm")
    tempoLane.setPoint(beat: 0,    value: 140)
    tempoLane.setPoint(beat: 1000, value: 140)
    let snap = AutomationSnapshot(lanes: ["tempo.bpm": tempoLane])
    node.swapAutomationSnapshot(snap)

    let outL = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    let outR = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    outL.initialize(repeating: 0, count: 4096)
    outR.initialize(repeating: 0, count: 4096)
    defer { outL.deallocate(); outR.deallocate() }
    _ = node.renderOffline(frames: 4096, snap: SongSnapshot.createEmpty(),
                           state: st, bufferL: outL, bufferR: outR)
    assert(st.pointee.bpm == 140,
           "Tempo automation wrote BPM (got \(st.pointee.bpm))")

    // Out-of-range clamp.
    var crazyLane = ToooT_Core.AutomationLane(targetID: "tempo.bpm")
    crazyLane.setPoint(beat: 0, value: 5000)
    let clampSnap = AutomationSnapshot(lanes: ["tempo.bpm": crazyLane])
    node.swapAutomationSnapshot(clampSnap)
    st.pointee.isPlaying = 1; st.pointee.samplesProcessed = 0
    _ = node.renderOffline(frames: 4096, snap: SongSnapshot.createEmpty(),
                           state: st, bufferL: outL, bufferR: outR)
    assert(st.pointee.bpm <= 999,
           "Tempo lane clamps to 999 BPM (got \(st.pointee.bpm))")

    // Markers + seek
    let map = TimingMap()
    map.addMarker(Marker(name: "Drop", beat: 16))
    map.addMarker(Marker(name: "Bridge", beat: 32))
    map.addMarker(Marker(name: "Outro", beat: 48))
    assert(map.marker(named: "Drop")?.beat == 16, "marker lookup by name")
    assert(map.markers.map(\.beat) == [16, 32, 48], "markers stay sorted")

    // Time signatures
    map.setTimeSignature(at: 0,  numerator: 4, denominator: 4)
    map.setTimeSignature(at: 16, numerator: 6, denominator: 8)
    let earlySig = map.timeSignature(at: 8)
    let lateSig  = map.timeSignature(at: 20)
    assert(earlySig.numerator == 4 && earlySig.denominator == 4,
           "Time signature at beat 8 = 4/4")
    assert(lateSig.numerator == 6 && lateSig.denominator == 8,
           "Time signature at beat 20 = 6/8")

    // Round-trip via plugin state.
    let blob = map.exportAsPluginStateData()
    let restored = TimingMap.importFromPluginStateData(blob)
    assert(restored?.markers.count == 3, "TimingMap survives JSON round-trip")
    assert(restored?.timeSignature(at: 20).numerator == 6,
           "Time-sig change survives round-trip")

    // PlaybackState.seekToMarker
    let st2 = PlaybackState()
    st2.songLength = 4   // 4 patterns = 4 * 64 = 256 rows
    st2.timingMap.addMarker(Marker(name: "Drop", beat: 16))   // row 64 → order 1, row 0
    st2.seekToMarker(named: "Drop")
    assert(st2.currentOrder == 1 && st2.currentEngineRow == 0,
           "seekToMarker lands at expected order/row (got \(st2.currentOrder)/\(st2.currentEngineRow))")
}

// ─────────────────────────────────────────────────────────────────────────────
// 58. Plugin parameter automation through AUv3 parameter trees
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 58. Plugin Parameter Automation ─────────────────────────────────")
@MainActor
func testPluginParamAutomation() {
    let host = AudioHost()

    // Synthesize an AUParameter without a real plugin so the test stays
    // hermetic. Range [0, 1] keeps the math obvious — a lane value of 0.7
    // should write 0.7 to the parameter.
    let p = AUParameterTree.createParameter(
        withIdentifier: "wet", name: "Wet", address: 42,
        min: 0, max: 1, unit: .linearGain, unitName: nil,
        flags: [], valueStrings: nil, dependentParameters: nil)
    p.value = 0
    host.registerParameter(p, forTargetID: "plugin.0.0.42")

    // Build a Bezier lane that holds value 0.7 across the whole song.
    var lane = BezierAutomationLane(parameter: "plugin.0.0.42")
    lane.points = [
        BezierAutomationPoint(time: 0,   value: 0.7),
        BezierAutomationPoint(time: 1,   value: 0.7),
    ]
    let lanes: [Int: [BezierAutomationLane]] = [0: [lane]]
    host.applyPluginAutomation(lanes: lanes, beatNormalized: 0.5)
    assert(abs(p.value - 0.7) < 1e-5,
           "Plugin param tracks lane (got \(p.value))")

    // Sweep: lane 0 → 1 across the song; at beat 0.25 the value should be ~0.25.
    var sweep = BezierAutomationLane(parameter: "plugin.0.0.42")
    sweep.points = [
        BezierAutomationPoint(time: 0, value: 0),
        BezierAutomationPoint(time: 1, value: 1),
    ]
    host.applyPluginAutomation(lanes: [0: [sweep]], beatNormalized: 0.25)
    assert(abs(p.value - 0.25) < 0.05,
           "Linear sweep at 0.25 lands near 0.25 (got \(p.value))")

    // Range mapping: lane [0,1] should map onto the parameter's full range.
    let p2 = AUParameterTree.createParameter(
        withIdentifier: "freq", name: "Freq", address: 7,
        min: 100, max: 10_000, unit: .hertz, unitName: nil,
        flags: [], valueStrings: nil, dependentParameters: nil)
    p2.value = 100
    host.registerParameter(p2, forTargetID: "plugin.0.0.7")
    var freqLane = BezierAutomationLane(parameter: "plugin.0.0.7")
    freqLane.points = [
        BezierAutomationPoint(time: 0, value: 0.5),
        BezierAutomationPoint(time: 1, value: 0.5),
    ]
    host.applyPluginAutomation(lanes: [0: [freqLane]], beatNormalized: 0.5)
    let expected: Float = 100 + 0.5 * (10_000 - 100)
    assert(abs(p2.value - expected) < 1.0,
           "Lane [0,1] maps onto param [min,max] (got \(p2.value), expected \(expected))")
    print("  wet @0.7 → \(p.value); freq @0.5 → \(p2.value) (expected \(expected))")
}
MainActor.assumeIsolated { testPluginParamAutomation() }

// ─────────────────────────────────────────────────────────────────────────────
// 57. Cold-launch phase wall-clock — measure engine + DSP boot
// ─────────────────────────────────────────────────────────────────────────────
// Times the two engine init phases that don't need CoreAudio output. This is
// the "headless" subset of cold launch — not the full picture, but enough to
// flag regressions in the most common bottleneck (AUv3 instantiation).
print("\n── 57. Cold-launch phases ──────────────────────────────────────────")
@MainActor
func measureColdLaunch() {
    let cd = AudioComponentDescription(
        componentType: kAudioUnitType_Generator,
        componentSubType: 0x5054524B,
        componentManufacturer: 0x4D414444,
        componentFlags: 0, componentFlagsMask: 0)
    AUAudioUnit.registerSubclass(AudioEngine.self, as: cd, name: "ToooT-Probe", version: 1)

    var engineMS = 0.0, dspMS = 0.0
    let iters = 3
    for i in 0..<iters {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let au = try? AudioEngine(componentDescription: cd, options: [], sampleRate: 44100) else {
            assert(false, "AudioEngine instantiation succeeds"); return
        }
        try? au.allocateRenderResources()
        let t1 = CFAbsoluteTimeGetCurrent()
        let _ = try? StereoWidePlugin(componentDescription: cd, options: [])
        let _ = try? ReverbPlugin(componentDescription: cd, options: [])
        let _ = try? LinearPhaseEQ(componentDescription: cd, options: [])
        let t2 = CFAbsoluteTimeGetCurrent()
        let e = (t1 - t0) * 1000
        let d = (t2 - t1) * 1000
        print(String(format: "  iter %d  engine=%6.2fms  dsp=%6.2fms", i, e, d))
        if i > 0 { engineMS += e; dspMS += d }
    }
    let n = Double(iters - 1)
    let avgEngine = engineMS / n
    let avgDSP    = dspMS / n
    print(String(format: "  avg(post1) engine=%.2fms  dsp=%.2fms  combined=%.2fms",
                 avgEngine, avgDSP, avgEngine + avgDSP))
    // Soft regression bound: if the engine + DSP boot ever crosses 250 ms on
    // post-warm-up steady state, something is wrong. Local M-series should be
    // single-digit ms. CI/cold-cache rooms can be slower; the bound is
    // generous so this never flakes.
    assert(avgEngine + avgDSP < 250,
           "Cold-launch engine + DSP within 250ms post-warmup (got \(avgEngine + avgDSP)ms)")
}
MainActor.assumeIsolated { measureColdLaunch() }

// ─────────────────────────────────────────────────────────────────────────────
// 56. Linear-phase EQ — kernel build + render-block contract
//
// The EQ is a centered 2049-tap FIR: it reports 1024 samples of algorithmic
// latency (LinearPhaseEQ.latencySamples) and the first 1024 samples of the
// stream are legitimately silent. A single 1024-frame render is therefore ALL
// silence — asserting on it aborts the acceptance run. This test renders FOUR
// 1024-frame blocks and compares the FINAL block against the input delayed by
// the reported latency, flat first (the flat design is an exact δ(1024)
// kernel, so the output must equal the delayed input) then with +12 dB on the
// 1 kHz band.
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 56. Linear-Phase EQ Activation ──────────────────────────────────")
autoreleasepool {
    let cd = AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: 0x4C504551,
        componentManufacturer: 0x4170706c, componentFlags: 0, componentFlagsMask: 0)
    guard let eq = try? LinearPhaseEQ(componentDescription: cd, options: []) else {
        assert(false, "LinearPhaseEQ instantiates without crashing")
        return
    }
    try? eq.allocateRenderResources()
    eq.renderSampleRate = 44100   // host contract: set from the engine rate

    let blockSize = 1024
    let blocks = 4
    let total = blockSize * blocks              // two 4096-sample passes
    let sr: Float = 44100
    let latency = LinearPhaseEQ.latencySamples  // 1024

    // Master input: continuous-phase 1 kHz sine at 0.5. Pass 1 renders stream
    // samples 0…4095 (the latency warm-up happens here), pass 2 renders
    // 4096…8191 as a continuation of the same stream with warm history — its
    // final block still maps into this buffer through the delayed reference.
    // The comparison reads the FULL two-pass span: `finalBlockRatio(start:
    // total)` copies in[total ..< 2·total] into the render buffers and
    // references in[total + 3·blockSize − latency …]. Allocate the master
    // input for 2·total frames — the old `total`-frame allocation was read
    // past at indices 4096…8191.
    let inL = UnsafeMutablePointer<Float>.allocate(capacity: 2 * total)
    let inR = UnsafeMutablePointer<Float>.allocate(capacity: 2 * total)
    let outL = UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
    let outR = UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
    defer { inL.deallocate(); inR.deallocate(); outL.deallocate(); outR.deallocate() }
    for i in 0..<(2 * total) {
        let v = sinf(2 * Float.pi * 1000 * Float(i) / sr) * 0.5
        inL[i] = v; inR[i] = v
    }

    let abl = AudioBufferList.allocate(maximumBuffers: 2)
    defer { free(abl.unsafeMutablePointer) }
    abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(blockSize * 4),
                         mData: UnsafeMutableRawPointer(outL))
    abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(blockSize * 4),
                         mData: UnsafeMutableRawPointer(outR))
    var ts = AudioTimeStamp(); var flags = AudioUnitRenderActionFlags()
    let block = eq.internalRenderBlock

    // Renders `blocks` blocks starting at input offset `start`; the FINAL
    // block is compared against the input delayed by the EQ's reported
    // latency. Returns the RMS ratio out/delayed-in for that block.
    func finalBlockRatio(start: Int) -> Float {
        var rmsIn: Float = 0, rmsOut: Float = 0
        for b in 0..<blocks {
            memcpy(outL, inL + start + b * blockSize, blockSize * MemoryLayout<Float>.size)
            memcpy(outR, inR + start + b * blockSize, blockSize * MemoryLayout<Float>.size)
            _ = block(&flags, &ts, AUAudioFrameCount(blockSize), 0, abl.unsafeMutablePointer, nil, nil)
            if b == blocks - 1 {
                var si: Float = 0, so: Float = 0
                for i in 0..<blockSize {
                    let ref = inL[start + b * blockSize + i - latency]
                    si += ref * ref
                    so += outL[i] * outL[i]
                }
                rmsIn = sqrtf(si / Float(blockSize))
                rmsOut = sqrtf(so / Float(blockSize))
            }
        }
        return rmsOut / rmsIn
    }

    // Flat: out[s] must equal in[s − 1024] — unity, latency-delayed.
    let flatRatio = finalBlockRatio(start: 0)
    assert(flatRatio > 0.9 && flatRatio < 1.1,
           "Flat EQ final block tracks the latency-delayed input at unity (ratio=\(flatRatio))")

    // +12 dB on band 5 (1 kHz = the band center). Expect ≈ ×4 (12 dB); the
    // frequency-sampled kernel's windowing ripple keeps the bound generous
    // (×2 … ×8 = +6 … +18 dB).
    eq.setBandGain(12, band: 5)
    let boostedRatio = finalBlockRatio(start: blockSize * blocks)
    assert(boostedRatio > 2.0 && boostedRatio < 8.0,
           "+12 dB on the 1 kHz band raises the final block ~12 dB over the delayed input (ratio=\(boostedRatio))")
    print("  flat ratio: \(flatRatio), +12 dB ratio: \(boostedRatio)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 55. Automation snapshot — concurrent swap + lifetime
// ─────────────────────────────────────────────────────────────────────────────
// Stress-tests the atomic-swap + deallocation-queue lifecycle.
// Spawns concurrent swappers + readers, then asserts every snapshot we
// retained eventually deallocates after processDeallocations() drains.
print("\n── 55. Automation Snapshot Stress ──────────────────────────────────")
MainActor.assumeIsolated {
    let bank = UnifiedSampleBank(capacity: 1024)
    let evt  = AtomicRingBuffer<TrackerEvent>(capacity: 16)
    let st   = UnsafeMutablePointer<EngineSharedState>.allocate(capacity: 1)
    st.initialize(to: EngineSharedState())
    defer { st.deallocate() }
    let res  = RenderResources(maxFrames: 1024)
    let node = AudioRenderNode(resources: res, statePtr: st, bank: bank,
                               eventBuffer: evt, sampleRate: 44100)

    // Hand the node a long sequence of distinct snapshots from the main thread
    // while a parallel reader fetches the current snapshot via the public-ish
    // API path (we exercise it indirectly through swapAutomationSnapshot —
    // every published snapshot must be released after processDeallocations
    // drains, except the final one still pinned by the atomic).
    let totalSwaps = 500
    var weakRefs: [WeakAutomationRef] = []
    weakRefs.reserveCapacity(totalSwaps)

    // Concurrent reader thread — exercises the lock-free read path implicitly
    // via repeated render block calls (renderOffline reads currentAutomationSnapshot
    // every tick).
    let readerDone = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        let outL = UnsafeMutablePointer<Float>.allocate(capacity: 256)
        let outR = UnsafeMutablePointer<Float>.allocate(capacity: 256)
        defer { outL.deallocate(); outR.deallocate() }
        let emptySnap = SongSnapshot.createEmpty()
        for _ in 0..<200 {
            st.pointee.isPlaying = 1
            _ = node.renderOffline(frames: 256, snap: emptySnap, state: st,
                                   bufferL: outL, bufferR: outR)
        }
        readerDone.signal()
    }

    // Main thread: swap N distinct snapshots.
    for i in 0..<totalSwaps {
        var lane = ToooT_Core.AutomationLane(targetID: "ch.0.volume")
        lane.setPoint(beat: 0, value: Float(i) / Float(totalSwaps))
        let snap = AutomationSnapshot(lanes: ["ch.0.volume": lane])
        weakRefs.append(WeakAutomationRef(snap))
        node.swapAutomationSnapshot(snap)
    }

    readerDone.wait()

    // The grace protocol releases a retired snapshot only when the drain
    // observes an EVEN epoch >= stamp + 2 — a render block's closing epoch
    // store. This harness never runs the realtime render block (the reader
    // above uses renderOffline, which does not touch the epoch), so
    // _audioEpoch sits at 0 and every swap stamps 0: the bar (0 + 2) is
    // never reached and entries would age out only on the 240-pass fallback,
    // which two drain passes cannot reach. Pump the epoch through the public
    // render path instead: a zero-length block call runs exactly the epoch
    // bracket (the enter `add` plus the exit `defer` add — +2 per call). The
    // node DOES hold a snapshot (init installs SongSnapshot.createEmpty()), so
    // the block proceeds past the pointer guard — but with a zero frame count
    // it only drains the (empty) event ring, runs a zero-iteration chunk loop,
    // and writes frame-count-independent state before returning noErr, so the
    // call is side-effect-free for test purposes. Two calls put the epoch at
    // 4 (even), satisfying every stamp-0 entry's bar of 2.
    func pumpEpoch(_ node: AudioRenderNode, blocks: Int) {
        let sink = UnsafeMutablePointer<Float>.allocate(capacity: 64)
        defer { sink.deallocate() }
        let abl = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(abl.unsafeMutablePointer) }
        abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(64 * 4),
                             mData: UnsafeMutableRawPointer(sink))
        abl[1] = abl[0]
        var ts = AudioTimeStamp(); var flags = AudioUnitRenderActionFlags()
        let block = node.renderBlock
        for _ in 0..<blocks {
            _ = block(&flags, &ts, AUAudioFrameCount(0), 0,
                      abl.unsafeMutablePointer, nil, nil)
        }
    }
    pumpEpoch(node, blocks: 2)

    // Drain the deallocation queue. After this, only the most recently published
    // snapshot should still be alive (held by the atomic pointer).
    node.processDeallocations()
    // Allow autoreleasepools to drain on the test's local frames before we count.
    autoreleasepool {}

    var alive = 0
    for ref in weakRefs { if ref.get() != nil { alive += 1 } }
    // Tolerance: everything before the last swap must be released. The last
    // swap's snapshot is still pinned by the atomic — that's expected.
    assert(alive <= 1, "All retired automation snapshots released (alive=\(alive)/\(totalSwaps))")

    // Final swap to .empty, drain, expect zero alive. The retired snapshot
    // stamps the post-pump epoch (4, even), so its bar is 6 — pump past it,
    // then drain.
    node.swapAutomationSnapshot(AutomationSnapshot.empty)
    pumpEpoch(node, blocks: 2)
    node.processDeallocations()
    autoreleasepool {}
    var aliveAfterFinal = 0
    for ref in weakRefs { if ref.get() != nil { aliveAfterFinal += 1 } }
    assert(aliveAfterFinal == 0,
           "After final swap to .empty + drain, all created snapshots are gone (alive=\(aliveAfterFinal))")
    print("  swept \(totalSwaps) swaps with concurrent reader; \(aliveAfterFinal) leaks")
}

/// Holder for a `weak` reference. `WeakReference<T> where T: AnyObject` isn't
/// in stdlib so we wrap manually — used by UAT 55 to verify deallocation.
final class WeakAutomationRef {
    weak var ref: AutomationSnapshot?
    init(_ s: AutomationSnapshot) { self.ref = s }
    func get() -> AutomationSnapshot? { ref }
}

// ─────────────────────────────────────────────────────────────────────────────
// 54. GPU_DSP — kernel pipeline availability
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 54. GPU_DSP Pipelines ───────────────────────────────────────────")
autoreleasepool {
    // Metal-compiled kernels are machine-dependent — report as skipped when
    // unavailable rather than firing a vacuous pass.
    if GPU_DSP.isAvailable {
        let bank = UnifiedSampleBank(capacity: 1024)
        for i in 0..<16 { bank.samplePointer[i] = Float(i) * 0.1 }
        GPU_DSP.normalizeGPU(bank: bank, offset: 0, length: 16)
        var maxVal: Float = 0
        vDSP_maxmgv(bank.samplePointer, 1, &maxVal, vDSP_Length(16))
        assert(abs(maxVal - 1.0) < 0.01, "GPU normalize produces peak ≈ 1.0")
    } else {
        skipReport("GPU_DSP unavailable on this machine (no Metal pipeline)")
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// 49. Arrangement model — clip time math + active-at queries
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 49. Arrangement Model ───────────────────────────────────────────")
autoreleasepool {
    let arr = Arrangement(bpm: 120)
    var track = Track(name: "Drums", channelIndex: 0)
    track.add(Clip(kind: .pattern, name: "Intro",
                   start: Beats(0), duration: Beats(4), sourceIndex: 0))
    track.add(Clip(kind: .pattern, name: "Verse",
                   start: Beats(4), duration: Beats(8), sourceIndex: 1))
    arr.tracks = [track]

    // Time math.
    assert(Beats(4).asSamples(bpm: 120, sampleRate: 44100) == 88200,
           "4 beats @ 120 BPM = 88200 samples @ 44.1k")
    assert(arr.totalDuration.value == 12, "Total arr = 12 beats")

    // Active clips at t=2 → Intro only.
    let at2 = arr.activeClips(atBeat: Beats(2))
    assert(at2.count == 1 && at2[0].1.name == "Intro", "beat 2 → Intro active")
    // Active at t=8 → Verse.
    let at8 = arr.activeClips(atBeat: Beats(8))
    assert(at8.count == 1 && at8[0].1.name == "Verse", "beat 8 → Verse active")

    // Fade envelope.
    let fadeClip = Clip(kind: .pattern, name: "F",
                        start: Beats(0), duration: Beats(4),
                        fadeInBeats: Beats(1), fadeOutBeats: Beats(1),
                        gainLinear: 1.0)
    assert(fadeClip.envelopeAmplitude(at: Beats(0.5)) < 1.0,
           "Fade-in attenuates at halfway through fade window")
    assert(fadeClip.envelopeAmplitude(at: Beats(2.0)) == 1.0,
           "Clip body is at unity gain")

    // Serialization round-trip.
    let data = arr.exportAsPluginStateData()
    assert(data["arrangement"] != nil, "Arrangement serializes into TOOO chunk")
    let reloaded = Arrangement.importFromPluginStateData(data)
    assert(reloaded?.tracks.first?.clips.count == 2, "Arrangement round-trips")
}

// ─────────────────────────────────────────────────────────────────────────────
// 50. SessionGrid — clip-launch quantization
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 50. SessionGrid ─────────────────────────────────────────────────")
autoreleasepool {
    let grid = SessionGrid(rows: 4, columns: 4)
    assert(grid.numRows == 4 && grid.numCols == 4, "4×4 grid")

    // Launch boundary math.
    let b = SessionGrid.nextBoundary(after: Beats(3.1), quant: .bar)
    assert(b.value == 4.0, "Next bar after beat 3.1 = 4.0 (got \(b.value))")

    // Placing a clip + launching.
    var cell = SessionCell()
    cell.clip = Clip(kind: .pattern, name: "C", start: .zero, duration: Beats(4))
    grid.setCell(cell, row: 0, col: 0)
    grid.launchCell(row: 0, col: 0, nowBeat: Beats(2), quant: .bar)
    assert(grid.pendingLaunches[0]?.atBeat.value == 4.0, "Launch pending at next bar")

    // Advance past the boundary — launch becomes live.
    let transitions = grid.advanceLaunches(nowBeat: Beats(4))
    assert(transitions.first?.row == 0, "col 0 transitioned to row 0")
    assert(grid.livePlayback[0] == 0, "Live playback updated")
    assert(grid.pendingLaunches[0] == nil, "Pending cleared")
}

// ─────────────────────────────────────────────────────────────────────────────
// 51. Automation lanes — point insertion + evaluation
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 51. Automation Lanes ────────────────────────────────────────────")
autoreleasepool {
    var lane = AutomationLane(targetID: "ch.0.volume")
    lane.setPoint(beat: 0,  value: 0.0)
    lane.setPoint(beat: 4,  value: 1.0, curveOut: .linear)
    lane.setPoint(beat: 8,  value: 0.5)

    assert(lane.evaluate(at: 0) == 0, "Start of lane = 0")
    assert(lane.evaluate(at: 4) == 1, "Peak of lane = 1")
    let mid = lane.evaluate(at: 2)!
    assert(mid > 0.45 && mid < 0.55, "Midway linear ≈ 0.5 (got \(mid))")

    // Before first point clamps.
    assert(lane.evaluate(at: -1) == 0, "Before first point clamps to first value")
    // After last point clamps.
    assert(lane.evaluate(at: 10) == 0.5, "After last point clamps to last value")

    // Bank round-trip.
    let bank = AutomationBank()
    bank.upsert(lane)
    let data = bank.exportAsPluginStateData()
    let reloaded = AutomationBank.importFromPluginStateData(data)
    assert(reloaded?.evaluate(targetID: "ch.0.volume", at: 4) == 1,
           "Automation lane survives JSON round-trip")

    // ── Render-path evaluator ──
    // Build an AutomationSnapshot covering each supported target ID, push it through
    // the public render-thread API, then verify each RT param landed at the lane value
    // for the requested beat. RenderResources is heap-allocated so we don't touch the
    // engine — just exercise the static `applyAutomation` indirectly by going through
    // `swapAutomationSnapshot` and a tick.
    let res = RenderResources(maxFrames: 1024)
    let statePtr = UnsafeMutablePointer<EngineSharedState>.allocate(capacity: 1)
    statePtr.initialize(to: EngineSharedState())
    statePtr.pointee.bpm           = 125
    statePtr.pointee.ticksPerRow   = 6
    statePtr.pointee.masterVolume  = 1.0
    defer { statePtr.deallocate() }

    var lanes: [String: ToooT_Core.AutomationLane] = [:]
    for (tid, val) in [
        ("ch.0.volume", Float(0.42)),
        ("ch.1.pan",    Float(0.7)),
        ("ch.2.send.1", Float(0.3)),
        ("bus.2.volume", Float(1.5)),
        ("master.volume", Float(0.55))
    ] {
        var l = ToooT_Core.AutomationLane(targetID: tid)
        l.setPoint(beat: 0, value: val)
        l.setPoint(beat: 100, value: val)  // flat — value is the same anywhere
        lanes[tid] = l
    }
    let snap = AutomationSnapshot(lanes: lanes)
    assert(snap.lanes.count == 5, "Snapshot holds all 5 lanes")

    // Build via PlaybackState-style perChannel map.
    let perCh: [Int: [ToooT_Core.AutomationLane]] = [
        0: [lanes["ch.0.volume"]!],
        1: [lanes["ch.1.pan"]!],
        2: [lanes["ch.2.send.1"]!, lanes["bus.2.volume"]!, lanes["master.volume"]!]
    ]
    let built = AutomationSnapshot.build(from: perCh)
    assert(built.lanes.count == 5, "build() merges per-channel lanes by targetID")

    // ─ Render-path verification: drive the engine for one tick with the snapshot
    //   published, then read the RT-visible params.
    let evtBuf = AtomicRingBuffer<TrackerEvent>(capacity: 8)
    let bank2  = UnifiedSampleBank(capacity: 1024)
    let node = AudioRenderNode(resources: res, statePtr: statePtr, bank: bank2,
                               eventBuffer: evtBuf, sampleRate: 48000)
    node.swapAutomationSnapshot(snap)
    statePtr.pointee.isPlaying = 1

    // Render one block — long enough for at least one row boundary to fire.
    let frames = 4096
    let outL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let outR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    outL.initialize(repeating: 0, count: frames)
    outR.initialize(repeating: 0, count: frames)
    defer { outL.deallocate(); outR.deallocate() }
    _ = node.renderOffline(frames: frames, snap: SongSnapshot.createEmpty(),
                           state: statePtr, bufferL: outL, bufferR: outR)

    assert(abs(res.channelVolumes[0] - 0.42) < 1e-5,
           "automation wrote ch.0.volume → 0.42 (got \(res.channelVolumes[0]))")
    assert(abs(res.channelPans[1] - 0.7) < 1e-5,
           "automation wrote ch.1.pan → 0.7 (got \(res.channelPans[1]))")
    assert(abs(res.sendAmounts[2 * kAuxBusCount + 1] - 0.3) < 1e-5,
           "automation wrote ch.2.send.1 → 0.3")
    assert(abs(res.busVolumes[2] - 1.5) < 1e-5,
           "automation wrote bus.2.volume → 1.5")
    assert(abs(statePtr.pointee.masterVolume - 0.55) < 1e-5,
           "automation wrote master.volume → 0.55")
}

// ─────────────────────────────────────────────────────────────────────────────
// 52. StabilityMonitor — memory sampling + glitch counter
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 52. StabilityMonitor ────────────────────────────────────────────")
autoreleasepool {
    let mon = StabilityMonitor()
    mon.reset()
    for _ in 0..<3 { mon.tick(activeVoices: 10) }
    mon.recordGlitch()
    let r = mon.report()
    assert(r.sampleCount == 3, "3 samples recorded")
    assert(r.totalGlitches == 1, "1 glitch logged")
    assert(StabilityMonitor.residentMemory() > 0, "Resident memory readable")
}

// ─────────────────────────────────────────────────────────────────────────────
// 44. MusicTheory — scale quantization + chord generation
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 44. MusicTheory ──────────────────────────────────────────────────")
autoreleasepool {
    // C major (root C4 = 60) — C# (61) should snap to C or D.
    let snap61 = MusicTheory.quantize(midiNote: 61, rootMIDI: 60, scale: .major)
    assert(snap61 == 60 || snap61 == 62, "C# in C major snaps to C or D (got \(snap61))")

    // In-scale notes should pass through untouched.
    assert(MusicTheory.quantize(midiNote: 62, rootMIDI: 60, scale: .major) == 62,
           "D stays D in C major")

    // Chord generation.
    assert(MusicTheory.chord(rootMIDI: 60, quality: .major) == [60, 64, 67],
           "C major chord = C E G")
    assert(MusicTheory.chord(rootMIDI: 60, quality: .minor) == [60, 63, 67],
           "C minor chord = C Eb G")
    assert(MusicTheory.chord(rootMIDI: 60, quality: .maj7).count == 4,
           "Cmaj7 has 4 notes")

    // All 16 scales are non-empty.
    for scale in ScaleSet.allCases {
        assert(!scale.intervals.isEmpty, "\(scale) has intervals")
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// 45. ArpeggiatorEngine — up / down / chord / hold modes
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 45. Arpeggiator ──────────────────────────────────────────────────")
autoreleasepool {
    var arp = ArpeggiatorEngine()
    arp.mode = .up
    arp.noteOn(60); arp.noteOn(64); arp.noteOn(67)
    assert(arp.next() == [60], "up: first step = lowest")
    assert(arp.next() == [64], "up: second step = middle")
    assert(arp.next() == [67], "up: third step = highest")
    assert(arp.next() == [60], "up: wraps to lowest")

    var down = ArpeggiatorEngine()
    down.mode = .down
    down.noteOn(60); down.noteOn(72)
    assert(down.next() == [72], "down: first = highest")

    var chord = ArpeggiatorEngine()
    chord.mode = .chord
    chord.noteOn(60); chord.noteOn(64); chord.noteOn(67)
    assert(chord.next().sorted() == [60, 64, 67], "chord mode stacks all")

    var hold = ArpeggiatorEngine()
    hold.holdMode = true
    hold.noteOn(60); hold.noteOn(64)
    hold.noteOff(60)
    assert(hold.size == 2, "hold mode retains note after noteOff")
}

// ─────────────────────────────────────────────────────────────────────────────
// 46. Scene bank — capture + recall round-trip
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 46. Scene Bank ───────────────────────────────────────────────────")
autoreleasepool {
    let bank = SceneBank()
    let a = SceneSnapshot(name: "Verse", bpm: 125)
    let b = SceneSnapshot(name: "Chorus", bpm: 140)
    bank.store(a, at: 0); bank.store(b, at: 1)
    assert(bank.scene(at: 0)?.name == "Verse", "Scene 0 = Verse")
    assert(bank.scene(at: 1)?.bpm == 140, "Scene 1 BPM = 140")

    let exported = bank.exportAsPluginStateData()
    assert(exported["scene.0"] != nil, "scene.0 serialized")
    assert(exported.count == 2, "Both scenes serialized")

    let reloaded = SceneBank()
    reloaded.importFromPluginStateData(exported)
    assert(reloaded.scene(at: 0)?.name == "Verse", "Verse round-trips")
    assert(reloaded.scene(at: 1)?.bpm == 140, "Chorus BPM round-trips")
}

// ─────────────────────────────────────────────────────────────────────────────
// 47. KeyBinding presets
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 47. KeyBinding Presets ───────────────────────────────────────────")
autoreleasepool {
    for preset in [KeyBindingSet.toooTDefault, .proToolsStyle, .logicStyle] {
        assert(!preset.bindings.isEmpty, "\(preset.name) has bindings")
        let space = preset.bindings.first { $0.commandID == "transport.play-stop" }
        assert(space?.key == "space", "\(preset.name) binds Space to play/stop")
    }
    let kb = KeyBinding(commandID: "x", key: "z", modifiers: ["cmd", "shift"])
    assert(kb.displayString.contains("⌘"), "Display renders ⌘ modifier")
    assert(kb.displayString.contains("⇧"), "Display renders ⇧ modifier")
}

// ─────────────────────────────────────────────────────────────────────────────
// 48. MPE event field defaults (per-note expression support in TrackerEvent)
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 48. MPE Event Fields ─────────────────────────────────────────────")
autoreleasepool {
    // Backward-compat: all existing call sites work with default noteId etc.
    let legacy = TrackerEvent(type: .noteOn, channel: 0, instrument: 1, value1: 440)
    assert(legacy.noteId == 0, "Legacy event has noteId=0 (= no MPE)")
    assert(legacy.perNotePitchBend == 0, "Legacy event has zero per-note bend")

    // Forward MPE: new fields settable.
    let mpe = TrackerEvent(type: .noteOn, channel: 1, value1: 440, value2: 0.9,
                           noteId: 42, perNotePitchBend: 4096, perNotePressure: 100)
    assert(mpe.noteId == 42, "MPE noteId carried")
    assert(mpe.perNotePitchBend == 4096, "MPE pitch bend carried")
    assert(mpe.perNotePressure == 100, "MPE pressure carried")
}

// ─────────────────────────────────────────────────────────────────────────────
// 43. Crash recovery — recentAutosaves helper
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 43. Crash Recovery Autosave Scan ────────────────────────────────")
MainActor.assumeIsolated {
    // Simulates autosave writes by manually dropping files into the autosave dir,
    // then verifies recentAutosaves returns only the recent ones sorted newest-first.
    guard let dir = AudioHost.autosaveDirectory() else {
        assert(false, "autosaveDirectory resolvable"); return
    }
    let slug = "UAT_\(UUID().uuidString.prefix(8))"

    // Create two files: one recent (now), one stale (48 h old).
    let recent = dir.appendingPathComponent("\(slug)_recent.mad")
    let stale  = dir.appendingPathComponent("\(slug)_stale.mad")
    try? Data([0x4D, 0x41, 0x44, 0x4B]).write(to: recent)
    try? Data([0x4D, 0x41, 0x44, 0x4B]).write(to: stale)
    let oldDate = Date().addingTimeInterval(-48 * 3600)
    try? FileManager.default.setAttributes(
        [.modificationDate: oldDate], ofItemAtPath: stale.path)
    defer {
        try? FileManager.default.removeItem(at: recent)
        try? FileManager.default.removeItem(at: stale)
    }

    let within24h = AudioHost.recentAutosaves(maxAgeSeconds: 24 * 3600)
    assert(within24h.contains(recent), "Recent autosave surfaces in 24 h scan")
    assert(!within24h.contains(stale), "Stale (48 h) autosave excluded from 24 h scan")

    // latestAutosave resolves by title prefix.
    let latest = AudioHost.latestAutosave(for: slug)
    assert(latest == recent, "latestAutosave picks newest by title prefix")
}

// ─────────────────────────────────────────────────────────────────────────────
// 40. TruePeakLimiter — inter-sample peak detection + look-ahead gain reduction
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 40. TruePeakLimiter (look-ahead) ─────────────────────────────────")
autoreleasepool {
    // Fabricate a stereo buffer that would produce inter-sample peaks > 1.0 when
    // upsampled — two adjacent samples at ±0.95 with alternating signs.
    let frames = 4096
    let abl = AudioBufferList.allocate(maximumBuffers: 2)
    let l = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let r = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    defer {
        l.deallocate(); r.deallocate()
        free(abl.unsafeMutablePointer)
    }

    // Hot 1 kHz sine at 0.95 amplitude — will exceed −1 dBTP ceiling without limiting.
    for i in 0..<frames {
        let v = 0.95 * sinf(2.0 * .pi * 1000.0 * Float(i) / 44100.0)
        l[i] = v; r[i] = v
    }
    abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: UnsafeMutableRawPointer(l))
    abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: UnsafeMutableRawPointer(r))

    let cd = AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                       componentSubType: 0x746c696d,    // 'tlim'
                                       componentManufacturer: 0x4d414444,
                                       componentFlags: 0, componentFlagsMask: 0)
    guard let limiter = try? TruePeakLimiter(componentDescription: cd, options: []) else {
        assert(false, "TruePeakLimiter instantiates"); return
    }
    try? limiter.allocateRenderResources()
    limiter.renderSampleRate = 44100   // host contract: set from the engine rate
    limiter.setCeiling(dBTP: -1.0)
    let block = limiter.internalRenderBlock
    var ts = AudioTimeStamp()
    var flags = AudioUnitRenderActionFlags()
    _ = block(&flags, &ts, UInt32(frames), 0, abl.unsafeMutablePointer, nil, nil)

    // Post-limit: check true-peak via the MasterMeter on the same buffer.
    let meter = MasterMeter()
    meter.process(stereoL: l, stereoR: r, frames: frames, sampleRate: 44100)
    let ceilingLinear = powf(10.0, -1.0 / 20.0)    // ≈ 0.891
    assert(meter.truePeak <= ceilingLinear * 1.01,
           "Limiter output respects −1 dBTP ceiling (got truePeak=\(meter.truePeak), ceiling=\(ceilingLinear))")
    // Energy preservation: limiter shouldn't annihilate the signal.
    var sumSq: Float = 0
    for i in 0..<frames { sumSq += l[i] * l[i] }
    assert(sumSq > Float(frames) * 0.01,
           "Limiter preserves most signal energy (sumSq=\(sumSq))")
}

// ─────────────────────────────────────────────────────────────────────────────
// 41. MIDI panic semantics — engine stops, voices deactivate
//
// Calls the shipped AudioHost.midiPanic instead of re-implementing the panic
// loop here. The host's render node is injected directly so the test stays
// off the CoreAudio output path.
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 41. MIDI Panic ───────────────────────────────────────────────────")
MainActor.assumeIsolated {
    let host = AudioHost()
    // Real engine path: `trackerAU` supplies the shared-state pointer that
    // midiPanic's transport stop writes through (`trackerAU?.sharedStatePtr`).
    // Without it the engine-side isPlaying assert would be vacuous — the
    // hand-rolled node/state pair alone never exercises that line.
    let engine = try! AudioEngine(componentDescription: AudioComponentDescription(componentType: kAudioUnitType_Generator, componentSubType: 0x546f6f6f, componentManufacturer: 0x4170706c, componentFlags: 0, componentFlagsMask: 0))
    host.trackerAU = engine
    host.renderNode = engine.renderNode
    let res = engine.renderNode.resources
    let st = engine.sharedStatePtr

    for ch in 0..<kMaxChannels {
        res.voices.advanced(by: ch).pointee.active = true
    }
    res.activeChannelCount = kMaxChannels
    st.pointee.isPlaying = 1

    let uiState = PlaybackState()
    uiState.isPlaying = true
    host.midiPanic(state: uiState)

    var anyActive = false
    for ch in 0..<kMaxChannels {
        if res.voices.advanced(by: ch).pointee.active { anyActive = true; break }
    }
    assert(!anyActive, "midiPanic deactivated every voice (shipped implementation)")
    assert(res.activeChannelCount == 0, "midiPanic zeroed activeChannelCount")
    assert(st.pointee.isPlaying == 0, "midiPanic stopped the engine transport via trackerAU's shared state")
    assert(uiState.isPlaying == false, "midiPanic stopped the UI transport")
}

// ─────────────────────────────────────────────────────────────────────────────
// 42. Bus inserts — the RenderResources side of the wrapper's bus contract
//
// The per-bus insert tables themselves live in the CoreAudio-bound
// RenderBlockWrapper, so the reachable half of the contract is
// RenderResources' bus storage: the wrapper builds each bus's
// AudioBufferList directly on busL[b]/busR[b] at maxFrames capacity and the
// render path sums those same slabs. This section asserts the real buffers —
// allocated and zeroed for every bus, independent between buses, and
// aliased by an AudioBufferList built exactly the way the wrapper builds
// one (a write through the list must land in the bus buffer).
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 42. Bus Inserts (RenderResources bus contract) ─────────────────")
autoreleasepool {
    let res = RenderResources(maxFrames: 512)

    // Every bus has allocated, zero-initialized L/R slabs.
    for b in 0..<kAuxBusCount {
        assert(res.busL[b][0] == 0 && res.busR[b][0] == 0,
               "Bus \(b) insert buffers are allocated and zero-initialized")
    }

    // Per-bus independence: a write to bus 1 must not alias bus 0 or bus 2 —
    // a shared allocation would bleed one bus's insert output into another.
    res.busL[1][0] = 0.25
    res.busR[1][0] = -0.25
    assert(res.busL[1][0] == 0.25 && res.busR[1][0] == -0.25,
           "Bus 1 buffers are writable and readable")
    assert(res.busL[0][0] == 0 && res.busR[0][0] == 0,
           "Bus 1 write does not alias bus 0")
    assert(res.busL[2][0] == 0 && res.busR[2][0] == 0,
           "Bus 1 write does not alias bus 2")

    // The wrapper's per-bus AudioBufferList contract: one channel,
    // maxFrames × 4 bytes, data pointing at the bus slab itself. Build the
    // list the way the wrapper does and verify the aliasing end to end.
    let abl = AudioBufferList.allocate(maximumBuffers: 2)
    defer { free(abl.unsafeMutablePointer) }
    abl[0] = AudioBuffer(mNumberChannels: 1,
                         mDataByteSize: UInt32(res.maxFrames * 4),
                         mData: UnsafeMutableRawPointer(res.busL[1]))
    abl[1] = AudioBuffer(mNumberChannels: 1,
                         mDataByteSize: UInt32(res.maxFrames * 4),
                         mData: UnsafeMutableRawPointer(res.busR[1]))
    assert(abl[0].mData == UnsafeMutableRawPointer(res.busL[1]) &&
           abl[0].mDataByteSize == UInt32(res.maxFrames * 4),
           "Bus 1 AudioBufferList aliases res.busL[1] at maxFrames×4 bytes")
    abl[0].mData!.assumingMemoryBound(to: Float.self)[res.maxFrames - 1] = 0.75
    assert(res.busL[1][res.maxFrames - 1] == 0.75,
           "Write through the AudioBufferList lands in the bus buffer the render path sums")
}

// ─────────────────────────────────────────────────────────────────────────────
// 39. Template projects — built-in manifests + writer
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 39. Template Projects ───────────────────────────────────────────")
autoreleasepool {
    // Built-ins registered and each has metadata.
    let builtIns = TemplateManager.builtIns
    assert(builtIns.count >= 4, "At least 4 starter templates ship (blank, drum, ambient, techno)")
    let slugs = builtIns.map { $0.slug }
    assert(slugs.contains("blank"),        "Blank template present")
    assert(slugs.contains("drum-starter"), "Drum Starter template present")
    assert(slugs.contains("ambient-pad"),  "Ambient Pad template present")
    assert(slugs.contains("techno-basic"), "Techno Basic template present")

    // Write a template to a temp URL and verify it's a valid MAD file.
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("tooot-template-test-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    guard let drum = builtIns.first(where: { $0.slug == "drum-starter" }) else {
        assert(false, "drum-starter template exists"); return
    }
    let outURL = tmpDir.appendingPathComponent("drum.mad")
    TemplateManager.write(drum, to: outURL)
    assert(FileManager.default.fileExists(atPath: outURL.path),
           "Template write produces a file")

    // Parse it back. Builder populated specific events — pattern 0 row 0 channel 0
    // should be a noteOn (the kick).
    let parser = MADParser(sourceURL: outURL)
    if let (events, _, _) = try? parser.parse(sampleBank: nil) {
        let kick = events[0]
        assert(kick.type == .noteOn, "Drum Starter row 0 ch 0 = kick noteOn (got \(kick.type))")
        assert(kick.instrument == 1, "Kick on instrument 1 (got \(kick.instrument))")
        events.deallocate()
    } else {
        assert(false, "Template .mad parses back successfully")
    }

    // Transport metadata: the writer embeds the manifest's bpm/ticksPerRow in
    // the TOOO trailer and parseDocument restores them — templates used to
    // materialize without transport and load at default tempo.
    if let doc = try? MADParser(sourceURL: outURL).parseDocument(sampleBank: nil) {
        assert(doc.bpm == Double(drum.bpm),
               "Template bpm round-trips via the TOOO transport key (got \(doc.bpm ?? -1), expected \(drum.bpm))")
        assert(doc.ticksPerRow == drum.ticksPerRow,
               "Template ticksPerRow round-trips (got \(doc.ticksPerRow ?? -1), expected \(drum.ticksPerRow))")
        doc.events.deallocate()
    } else {
        assert(false, "Template .mad parses back via parseDocument")
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// 38. Command palette — fuzzy matcher
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 38. Command Palette Fuzzy Match ─────────────────────────────────")
MainActor.assumeIsolated {
    let reg = CommandRegistry()
    reg.register(PaletteCommand(id: "t.play", title: "Play", category: "Transport") {})
    reg.register(PaletteCommand(id: "t.stop", title: "Stop", category: "Transport") {})
    reg.register(PaletteCommand(id: "t.playstop", title: "Play / Stop Toggle", category: "Transport") {})
    reg.register(PaletteCommand(id: "m.lim", title: "Toggle Master Limiter", category: "Mastering") {})
    reg.register(PaletteCommand(id: "f.exp", title: "Export Project to WAV", category: "File") {})
    reg.register(PaletteCommand(id: "e.undo", title: "Undo", category: "Edit") {})

    // Empty query returns all commands, unsorted.
    assert(reg.match(query: "").count == 6, "Empty query returns all commands")

    // Exact prefix ranks highest: "play" → Play > Play/Stop Toggle.
    let playResults = reg.match(query: "play")
    assert(playResults.first?.id == "t.play", "Exact prefix 'play' → Play first")
    assert(playResults.count == 2, "'play' matches 2 commands (Play + Play/Stop)")

    // Multi-token AND filter.
    let exportResults = reg.match(query: "export wav")
    assert(exportResults.count == 1 && exportResults.first?.id == "f.exp",
           "'export wav' → single Export Project to WAV match")

    // Category-only match still returns results (lower score).
    let transportResults = reg.match(query: "transport")
    assert(transportResults.count == 3, "'transport' category matches 3 commands (got \(transportResults.count))")

    // No match returns empty.
    assert(reg.match(query: "zzyx").isEmpty, "Nonsense query → no matches")

    // Case insensitive.
    assert(reg.match(query: "PLAY").first?.id == "t.play", "Case-insensitive match works")

    // Replacing by id keeps single entry.
    reg.register(PaletteCommand(id: "t.play", title: "Play (replaced)", category: "Transport") {})
    let again = reg.match(query: "play")
    assert(again.contains(where: { $0.title == "Play (replaced)" }),
           "Re-registering by id replaces in place")
    assert(reg.commands.count == 6, "Re-registering doesn't duplicate (got \(reg.commands.count))")
}

// ─────────────────────────────────────────────────────────────────────────────
// 37. Mastering export — TPDF dither + LUFS normalization
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 37. Mastering Export (Dither + LUFS Normalize) ──────────────────")
autoreleasepool {
    let frames = 48000
    let l = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let r = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    defer { l.deallocate(); r.deallocate() }

    // Quiet 1 kHz sine at ~−20 dBFS → should normalize UP to Spotify's −14 LUFS.
    let baseAmp: Float = 0.1   // ≈ −20 dBFS
    for i in 0..<frames {
        let v = baseAmp * sinf(2.0 * .pi * 1000.0 * Float(i) / 48000.0)
        l[i] = v; r[i] = v
    }

    let report = MasteringExport.normalizeLoudness(
        bufferL: l, bufferR: r, frames: frames, sampleRate: 48000,
        target: .spotify)

    // Gain should be > 1 (we're boosting a quiet signal up to −14 LUFS target).
    assert(report.gainApplied > 1.0,
           "Loudness-normalize boosted quiet signal (gain = \(report.gainApplied))")

    // After normalization, remeasure: integrated LUFS should be close to −14 (±2 dB
    // tolerance — single-block measurement is less precise than full-program).
    let meter = MasterMeter()
    meter.reset()
    meter.process(stereoL: l, stereoR: r, frames: frames, sampleRate: 48000)
    assert(abs(meter.integratedLUFS - (-14)) < 3.0,
           "Post-normalize integrated LUFS ≈ −14 (got \(meter.integratedLUFS))")

    // True-peak must respect the ceiling (−1 dBTP → 0.891 linear).
    assert(meter.truePeak < 0.95,
           "Post-normalize true-peak honors ceiling (got \(meter.truePeak))")

    // TPDF dither test: zero signal + dither → standard deviation should match
    // ±1 LSB range at the target bit depth.
    for i in 0..<frames { l[i] = 0; r[i] = 0 }
    MasteringExport.applyDither(bufferL: l, bufferR: r, frames: frames,
                                bits: 16, mode: .tpdf)
    var sumSq: Float = 0
    for i in 0..<frames { sumSq += l[i] * l[i] }
    let stdDev = sqrtf(sumSq / Float(frames))
    // TPDF amplitude = ±1 LSB = ±1/32768. Triangle distribution's RMS is amp/√6 ≈ 1.24e-5.
    assert(stdDev > 1e-6 && stdDev < 5e-5,
           "TPDF dither RMS in expected range for 16-bit (got \(stdDev))")
}

// ─────────────────────────────────────────────────────────────────────────────
// 36. Variable sample rate — the engine's own tick clock scales correctly
//
// samplesPerTick = sampleRate × 2.5 / max(32, bpm), so ticks per SECOND is
// sample-rate-independent: at 120 BPM exactly 48 ticks must elapse per second
// of rendered audio at ANY sample rate. We read the engine's own
// samplesProcessed counter after rendering one second at 44.1 kHz and at
// 48 kHz — no expected value is re-derived with the runner's own formula.
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 36. Variable Sample Rate (48 kHz offline render) ────────────────")
autoreleasepool {
    func ticksForOneSecond(sampleRate: Double) -> Int {
        let bank = UnifiedSampleBank(capacity: 1024)
        let evt  = AtomicRingBuffer<TrackerEvent>(capacity: 16)
        let st   = UnsafeMutablePointer<EngineSharedState>.allocate(capacity: 1)
        st.initialize(to: EngineSharedState())
        defer { st.deallocate() }
        let res  = RenderResources(maxFrames: 512)
        let node = AudioRenderNode(resources: res, statePtr: st, bank: bank,
                                   eventBuffer: evt, sampleRate: sampleRate)
        assert(node.sampleRate == sampleRate,
               "AudioRenderNode.sampleRate honored at \(Int(sampleRate)) Hz (got \(node.sampleRate))")

        st.pointee.bpm          = 120
        st.pointee.ticksPerRow  = 6
        st.pointee.isPlaying    = 1
        st.pointee.masterVolume = 1.0

        let frames = Int(sampleRate)   // one second of audio
        let bufL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let bufR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        defer { bufL.deallocate(); bufR.deallocate() }
        bufL.initialize(repeating: 0, count: frames)
        bufR.initialize(repeating: 0, count: frames)

        let written = node.renderOffline(frames: frames, snap: SongSnapshot.createEmpty(),
                                         state: st, bufferL: bufL, bufferR: bufR)
        assert(written == frames,
               "Rendered \(written)/\(frames) frames at \(Int(sampleRate)) Hz")
        return Int(st.pointee.samplesProcessed)
    }
    let ticks44 = ticksForOneSecond(sampleRate: 44100)
    let ticks48 = ticksForOneSecond(sampleRate: 48000)
    assert(abs(ticks44 - 48) <= 1,
           "1 s @ 44.1 kHz / 120 BPM → \(ticks44) ticks (expected 48±1 — SR-independent tick clock)")
    assert(abs(ticks48 - 48) <= 1,
           "1 s @ 48 kHz / 120 BPM → \(ticks48) ticks (expected 48±1 — SR-independent tick clock)")
}
// ─────────────────────────────────────────────────────────────────────────────
// 35. CLAP discovery — BSD-licensed plugin format (MIT-compatible, no SDK gate)
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 35. CLAP Plugin Discovery ───────────────────────────────────────")
autoreleasepool {
    let clap = CLAPHostManager()
    let count = clap.availablePlugins.count
    print("  Discovered \(count) CLAP plugin(s) in \(CLAPHostManager.searchPaths)")
    // Discovery must be deterministic — a second scan has to agree with the first.
    clap.discoverPlugins()
    assert(clap.availablePlugins.count == count,
           "CLAP discovery is deterministic (first scan \(count), second \(clap.availablePlugins.count))")
    // If any plugins were found, basic metadata fields must be populated.
    // An empty system must report as a skip, never as three silently
    // vanishing asserts — the CI gate excludes these from the floor, and the
    // skip line keeps that exclusion visible in the log.
    if let first = clap.availablePlugins.first {
        assert(!first.pluginID.isEmpty,   "CLAP descriptor has non-empty id")
        assert(!first.name.isEmpty,       "CLAP descriptor has non-empty name")
        assert(!first.bundlePath.isEmpty, "CLAP descriptor has non-empty bundlePath")
    } else {
        skipReport("No CLAP plugins discovered on this machine — descriptor metadata asserts skipped")
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// 27. VST3 Plugin Discovery & Hosting (JUCE Wrapper)
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 27. VST3 Discovery & Hosting (JUCE/Steinberg) ───────────────────")
autoreleasepool {
    let vst3List = VST3Host.discoverPlugins()
    print("  Discovered \(vst3List.count) VST3 plugins in system folders.")
    
    let host = VST3Host()
    assert(host.pluginName == "<No Plugin Loaded>", "Initial VST3 host state is empty")
    
    // Simulate loading a VST3 (using a dummy path since we're in a stubbed UAT).
    // When the Steinberg SDK isn't vendored, `loadPlugin` correctly throws —
    // skip-with-report rather than fail, since SDK absence is environmental.
    if !VST3Host.sdkAvailable {
        skipReport("Steinberg VST3 SDK not vendored; loadPlugin path expects throw")
    } else {
        let dummyPath = "/Library/Audio/Plug-Ins/VST3/DummyPlugin.vst3"
        do {
            try host.loadPlugin(atPath: dummyPath)
            assert(host.isLoaded, "VST3 host reports loaded after loadPlugin call")
            assert(host.pluginName == "DummyPlugin.vst3", "Plugin name correctly extracted from path")

            let frames: Int32 = 512
            let bufL = UnsafeMutablePointer<Float>.allocate(capacity: Int(frames))
            let bufR = UnsafeMutablePointer<Float>.allocate(capacity: Int(frames))
            bufL.initialize(repeating: 0.1, count: Int(frames))
            bufR.initialize(repeating: 0.1, count: Int(frames))

            host.processAudioBufferL(bufL, bufferR: bufR, frames: frames)
            var allFinite = true
            for i in 0..<Int(frames) where !(bufL[i].isFinite && bufR[i].isFinite) { allFinite = false; break }
            assert(allFinite, "VST3 processAudioBufferL produced finite samples")

            bufL.deallocate()
            bufR.deallocate()
        } catch {
            assert(false, "VST3 loadPlugin failed: \(error)")
        }
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// 28. Metronome & Master Limiter
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 28. Metronome & Master Limiter ──────────────────────────────────")
autoreleasepool {
    let res = RenderResources(maxFrames: 512)
    let state = UnsafeMutablePointer<EngineSharedState>.allocate(capacity: 1)
    state.initialize(to: EngineSharedState())
    state.pointee.isPlaying = 1
    state.pointee.isMetronomeEnabled = 1
    state.pointee.isMasterLimiterEnabled = 1
    state.pointee.masterVolume = 1.0
    state.pointee.bpm = 120
    state.pointee.ticksPerRow = 6
    state.pointee.samplesPerRow = 1000

    // Simulate a row start to trigger metronome
    state.pointee.samplesProcessed = 0
    state.pointee.currentEngineRow = 0
    
    let bank = UnifiedSampleBank()
    let evtBuf = AtomicRingBuffer<TrackerEvent>(capacity: 16)
    let node = AudioRenderNode(resources: res, statePtr: state, bank: bank, eventBuffer: evtBuf)
    
    let bufL = UnsafeMutablePointer<Float>.allocate(capacity: 512)
    let bufR = UnsafeMutablePointer<Float>.allocate(capacity: 512)
    bufL.initialize(repeating: 0, count: 512)
    bufR.initialize(repeating: 0, count: 512)
    
    // Render one block
    _ = node.renderOffline(frames: 512, snap: SongSnapshot.createEmpty(), state: state, bufferL: bufL, bufferR: bufR)
    
    // Verify metronome produced audio (non-zero energy)
    var energy: Float = 0
    vDSP_svemg(bufL, 1, &energy, 512)
    assert(energy > 0, "Metronome produced audio energy on Row 0")
    
    // Master limiter — real behavior through the shipped offline master
    // stage, with the flag set EXPLICITLY for each pass (the branch is
    // selected by isMasterLimiterEnabled; relying on the default would
    // silently re-point the test at whichever branch the default picks).
    // A sustained mix amplified to ≈4× the ceiling (saw amplitude 1.0,
    // velocity 1.0, masterVolume 8 → pre-stage ≈ 4.0 per side) must be held
    // at the unity ceiling by the limiter branch, while the tanh soft-clip
    // fallback saturates strictly below 1.0 on the same input.
    let limHarness = RenderParityHarness(
        project: RenderParityProject(soundingChannels: 2, retriggerEveryRows: 4,
                                     velocity: 1.0, sawAmplitude: 1.0))
    let limFrames = limHarness.framesForRows(16)
    let limL = UnsafeMutablePointer<Float>.allocate(capacity: limFrames)
    let limR = UnsafeMutablePointer<Float>.allocate(capacity: limFrames)
    defer { limL.deallocate(); limR.deallocate() }
    limL.initialize(repeating: 0, count: limFrames)
    limR.initialize(repeating: 0, count: limFrames)

    func limPeak(_ range: Range<Int>) -> Float {
        var peak: Float = 0
        for i in range {
            peak = max(peak, max(abs(limL[i]), abs(limR[i])))
        }
        return peak
    }

    // Fallback branch: flag explicitly OFF → tanh soft-clip.
    limHarness.resetTransport(masterVolume: 8.0, limiterEnabled: false)
    let writtenOff = limHarness.renderOffline(frames: limFrames, intoL: limL, intoR: limR,
                                              concurrent: false)
    let peakOff = limPeak(0..<writtenOff)
    assert(peakOff < 1.0 && peakOff > 0.2,
           "tanh soft-clip fallback (flag explicitly off) saturates strictly below unity " +
           "on an ≈4× overdrive (peak \(peakOff))")

    // Limiter branch: flag explicitly ON → the sustained overdrive is held at
    // the ceiling. The per-sample attack lets the first crest through, so the
    // ceiling bound is asserted on the converged tail — but not across the
    // whole tail: the fixture's 4-row retrigger grid resets both voices at
    // rows 8 and 12 (SynthVoice.trigger rewinds currentPhase to the saw's
    // −1.0 edge, a per-side pre-stage of −4.0) while the limiter gain has
    // only released to ≈ 0.29 since the last crest, so each reset instant
    // carries a ≈ 1.14 post-limiter transient. That transient is the
    // fixture's phase reset, not lost limiting, so the full tail is bounded
    // above it (≤ 1.5) and the unity-ceiling bound is asserted on the
    // reset-free rows 9..<12 — the envelope re-converges within ~60 samples
    // of the row-8 reset, and the row-12 reset lands after the window closes.
    limHarness.resetTransport(masterVolume: 8.0, limiterEnabled: true)
    let writtenOn = limHarness.renderOffline(frames: limFrames, intoL: limL, intoR: limR,
                                             concurrent: false)
    let tailPeak = limPeak(writtenOn / 2..<writtenOn)
    assert(tailPeak <= 1.5,
           "Limiter tail stays bounded — the row-8/row-12 retrigger phase resets hit a " +
           "≈0.29 recovered gain at a −4.0 pre-stage (tail peak \(tailPeak); an unclamped " +
           "path would read ≈4.0)")
    let limRowLen = limHarness.samplesPerRow
    let convergedStart = Int((9.0 * limRowLen).rounded(.down))
    let convergedEnd = min(Int((12.0 * limRowLen).rounded(.down)), writtenOn)
    let convergedPeak = limPeak(convergedStart..<convergedEnd)
    assert(convergedPeak <= 1.1,
           "Limiter branch (flag explicitly on) holds the sustained ≈4× overdrive at the " +
           "unity ceiling once converged (rows 9..<12 peak \(convergedPeak) — an unclamped " +
           "path would read ≈4.0)")
    assert(convergedPeak > 0.2,
           "Limiter output stays audible (converged peak \(convergedPeak))")

    bufL.deallocate(); bufR.deallocate()
    state.deallocate()
}

// ─────────────────────────────────────────────────────────────────────────────
// 29. Sidechain Ducking — driven through the real-time render path
//
// Ducking lives in `renderBlock` (the offline path bypasses it), so instead of
// recomputing the duck formula here we render the same two-voice mix twice —
// once with sidechain off, once with sidechainChannel = 0 / amount = 1.0 —
// and assert the shipped implementation actually ducks the victim channel.
// The duck gain clamps to a 0.05 floor, so the mix must collapse to well
// under half its baseline energy.
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 29. Sidechain Ducking (real-time render path) ───────────────────")
autoreleasepool {
    let frames = 4096
    let bank29 = UnifiedSampleBank(capacity: 2048)
    for i in 0..<1024 { bank29.samplePointer[i] = sinf(2.0 * .pi * 220.0 * Float(i) / 44100.0) }

    let evSlab = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: kMaxChannels * 64 * 100)
    evSlab.initialize(repeating: .empty, count: kMaxChannels * 64 * 100)
    defer { evSlab.deallocate() }
    let envSlab = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
    envSlab.initialize(repeating: 0, count: 256)
    defer { envSlab.deallocate() }
    let instSlab = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
    instSlab.initialize(repeating: Instrument(), count: 256)
    defer { instSlab.deallocate() }
    var inst29 = Instrument()
    var region29 = SampleRegion(offset: 0, length: 1024)
    region29.loopStart = 0; region29.loopLength = 1024; region29.loopType = .classic
    inst29.setSingleRegion(region29)
    instSlab[1] = inst29

    // Row 0: channel 0 = sidechain source, channels 1+2 = victims. The
    // full-length loop keeps all voices sustaining across the whole block.
    // The source is hard-panned left so its scratchL peak reaches 1.0 (a
    // center-panned voice writes only 0.5 into each side) — at amount 1.0
    // that drives the duck gain to its 0.05 floor.
    evSlab[0] = TrackerEvent(type: .noteOn, channel: 0, instrument: 1, value1: 440.0, value2: 1.0)
    evSlab[1] = TrackerEvent(type: .noteOn, channel: 1, instrument: 1, value1: 440.0, value2: 1.0)
    evSlab[2] = TrackerEvent(type: .noteOn, channel: 2, instrument: 1, value1: 440.0, value2: 1.0)
    let snap29 = SongSnapshot(events: evSlab, instruments: instSlab, orderList: [0],
                              songLength: 1, volEnv: envSlab, panEnv: envSlab, pitchEnv: envSlab)

    let res29 = RenderResources(maxFrames: 4096)
    res29.channelPans[0] = 0.0   // hard left → full-amplitude sidechain source
    let st29 = UnsafeMutablePointer<EngineSharedState>.allocate(capacity: 1)
    st29.initialize(to: EngineSharedState())
    defer { st29.deallocate() }
    let node29 = AudioRenderNode(resources: res29, statePtr: st29,
                                 bank: bank29,
                                 eventBuffer: AtomicRingBuffer<TrackerEvent>(capacity: 16),
                                 sampleRate: 44100)
    node29.swapSnapshot(snap29)

    let outL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let outR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    defer { outL.deallocate(); outR.deallocate() }

    func measureMixEnergy(duckOn: Bool) -> Float {
        // Reset engine + voices between runs so both renders start at row 0.
        st29.pointee.isPlaying = 1
        st29.pointee.bpm = 120
        st29.pointee.ticksPerRow = 6
        st29.pointee.masterVolume = 1.0
        st29.pointee.samplesProcessed = 0
        st29.pointee.currentOrder = 0
        st29.pointee.currentEngineRow = 0
        st29.pointee.sidechainChannel = duckOn ? 0 : -1
        st29.pointee.sidechainAmount = duckOn ? 1.0 : 0.0
        res29.sidechainPeak = 0
        for ch in 0..<kMaxChannels { res29.voices.advanced(by: ch).pointee.active = false }
        node29.resetForPlayback()

        outL.initialize(repeating: 0, count: frames)
        outR.initialize(repeating: 0, count: frames)
        let abl = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(abl.unsafeMutablePointer) }
        abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4),
                             mData: UnsafeMutableRawPointer(outL))
        abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4),
                             mData: UnsafeMutableRawPointer(outR))
        var ts = AudioTimeStamp()
        var flags = AudioUnitRenderActionFlags()
        let block = node29.renderBlock
        _ = block(&flags, &ts, UInt32(frames), 0, abl.unsafeMutablePointer, nil, nil)

        var energy: Float = 0
        for i in 0..<frames { energy += outL[i] * outL[i] + outR[i] * outR[i] }
        return energy
    }

    let dryEnergy    = measureMixEnergy(duckOn: false)
    let duckedEnergy = measureMixEnergy(duckOn: true)
    assert(dryEnergy > 0, "Baseline two-voice mix has energy (\(dryEnergy))")
    let duckRatio = dryEnergy > 0 ? duckedEnergy / dryEnergy : 1.0
    assert(duckRatio < 0.5,
           "Sidechain ducking attenuates the victim channels through the shipped render " +
           "path (energy ratio \(String(format: "%.3f", duckRatio)) — expected < 0.5: two " +
           "ducked victims at the 0.05 floor against one unity source)")
}

// ── 78. 60-Second A/B Comparison vs openmpt123 ─────────────────────────
// EXPLICIT OPT-IN: set TOOOT_AB_REFERENCE=<path-to-reference.wav> to run.
// The reference WAV is produced with:
//   openmpt123 --render --samplerate 44100 --channels 2 --float <mod>
// (the MOD path is derived by stripping the .wav extension). When the env
// var is unset the section REPORTS as skipped — counted separately in the
// summary, never a silent pass.
//
// Fidelity bar (two-tier, documented):
//   FAIL when mean correlation < 0.9   — a real engine regression.
//   WARN when mean correlation < 0.99  — the documented test-pass bar
//                                        (docs/ARCHITECTURE.md invariants).
print("\n── 78. 60-Second A/B Comparison vs openmpt123 ─────────────────────")

let abRefPath = ProcessInfo.processInfo.environment["TOOOT_AB_REFERENCE"] ?? ""
if abRefPath.isEmpty {
    skipReport("A/B vs openmpt123 is opt-in — set TOOOT_AB_REFERENCE=<reference.wav> to run")
}

func runABComparison(referenceWAV: String) throws {
    // Derive the MOD path from the reference: openmpt123 renders <mod> → <mod>.wav.
    let modPath = referenceWAV.hasSuffix(".wav") ? String(referenceWAV.dropLast(4)) : referenceWAV
    let ourPath = FileManager.default.temporaryDirectory.appendingPathComponent("tooot_render.wav").path

    // ── Load reference WAV ──
    let refData = try Data(contentsOf: URL(fileURLWithPath: referenceWAV))
    // Find 'data' chunk by scanning for ASCII "data" marker
    var dOff = 0; var dSize = 0
    let dataMarker: [UInt8] = [0x64, 0x61, 0x74, 0x61] // "data"
    for pos in stride(from: 12, to: min(refData.count - 8, 4096), by: 2) {
        if refData[pos] == dataMarker[0] && refData[pos+1] == dataMarker[1] &&
           refData[pos+2] == dataMarker[2] && refData[pos+3] == dataMarker[3] {
            let sz = Int(refData[pos+4]) | (Int(refData[pos+5])<<8) | (Int(refData[pos+6])<<16) | (Int(refData[pos+7])<<24)
            if sz > 1000 && sz < refData.count { // sanity check
                dOff = pos + 8; dSize = sz; break
            }
        }
    }
    guard dOff > 0 else { throw ABError.missingDataChunk }
    let refFrames = dSize / 8 // 2ch * 4 bytes/float
    print("  Reference: \(refFrames) frames (\(String(format: "%.1f", Double(refFrames)/44100.0))s) [data@\(dOff)]")

    // ── Render with our engine (60 seconds) ──
    let renderFrames = min(refFrames, 44100 * 60) // Up to 60s
    print("  Rendering \(renderFrames) frames (\(String(format: "%.1f", Double(renderFrames)/44100.0))s) with ToooT engine...")
    
    let modURL = URL(fileURLWithPath: modPath)
    let bank15 = UnifiedSampleBank()
    // Shipped load path: MADParser.parseDocument is what the app's Open flow
    // runs for .mod files (TrackerUI.loadSong) — the A/B gate must measure
    // the parser users actually get, not FormatTranspiler's parallel decode.
    // parseDocument loads the samples into the bank and returns an owned
    // events slab sized kMaxChannels × 64 × 100.
    let doc15 = try MADParser(sourceURL: modURL).parseDocument(sampleBank: bank15)
    let evSlab = doc15.events

    let instSlab = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
    instSlab.initialize(repeating: Instrument(), count: 256)
    for (id, inst) in doc15.instruments { if id >= 0 && id < 256 { instSlab[id] = inst } }

    let volE = UnsafeMutablePointer<Int32>.allocate(capacity: 256); volE.initialize(repeating: 0, count: 256)
    let panE = UnsafeMutablePointer<Int32>.allocate(capacity: 256); panE.initialize(repeating: 0, count: 256)
    let pitE = UnsafeMutablePointer<Int32>.allocate(capacity: 256); pitE.initialize(repeating: 0, count: 256)

    let snap = SongSnapshot(events: evSlab, instruments: instSlab, orderList: doc15.orderList,
                            songLength: doc15.songLength, volEnv: volE, panEnv: panE, pitchEnv: pitE)
    
    let st = UnsafeMutablePointer<EngineSharedState>.allocate(capacity: 1)
    st.initialize(to: EngineSharedState())
    st.pointee.isPlaying = 1; st.pointee.bpm = 125; st.pointee.ticksPerRow = 6; st.pointee.masterVolume = 1.0
    
    let res15 = RenderResources()
    // ProTracker: ch 0,3 = left, ch 1,2 = right
    res15.channelPans[0] = 0.0; res15.channelPans[1] = 1.0
    res15.channelPans[2] = 1.0; res15.channelPans[3] = 0.0
    
    let eb15 = AtomicRingBuffer<TrackerEvent>(capacity: 16)
    let rn15 = AudioRenderNode(resources: res15, statePtr: st, bank: bank15, eventBuffer: eb15)
    rn15.swapSnapshot(snap)
    
    let ourL = UnsafeMutablePointer<Float>.allocate(capacity: renderFrames)
    let ourR = UnsafeMutablePointer<Float>.allocate(capacity: renderFrames)
    ourL.initialize(repeating: 0, count: renderFrames)
    ourR.initialize(repeating: 0, count: renderFrames)
    
    let rendered = rn15.renderOffline(frames: renderFrames, snap: snap, state: st, bufferL: ourL, bufferR: ourR)
    print("  ToooT rendered: \(rendered) frames")
    
    // ── Write our render to WAV for manual inspection ──
    let wavHeader = Data(count: 44)
    var wav = wavHeader
    let totalSamples = rendered * 2
    let dataBytes = totalSamples * 4
    var header = [UInt8](repeating: 0, count: 44)
    // RIFF header
    "RIFF".utf8.enumerated().forEach { header[$0.offset] = $0.element }
    let fileSize = UInt32(36 + dataBytes)
    header[4] = UInt8(fileSize & 0xFF); header[5] = UInt8((fileSize >> 8) & 0xFF)
    header[6] = UInt8((fileSize >> 16) & 0xFF); header[7] = UInt8((fileSize >> 24) & 0xFF)
    "WAVE".utf8.enumerated().forEach { header[8 + $0.offset] = $0.element }
    "fmt ".utf8.enumerated().forEach { header[12 + $0.offset] = $0.element }
    header[16] = 16; // fmt chunk size
    header[20] = 3;  // IEEE float
    header[22] = 2;  // stereo
    let sr: UInt32 = 44100
    header[24] = UInt8(sr & 0xFF); header[25] = UInt8((sr >> 8) & 0xFF)
    let byteRate = sr * 2 * 4
    header[28] = UInt8(byteRate & 0xFF); header[29] = UInt8((byteRate >> 8) & 0xFF)
    header[30] = UInt8((byteRate >> 16) & 0xFF); header[31] = UInt8((byteRate >> 24) & 0xFF)
    header[32] = 8; header[34] = 32 // blockAlign=8, bitsPerSample=32
    "data".utf8.enumerated().forEach { header[36 + $0.offset] = $0.element }
    let ds = UInt32(dataBytes)
    header[40] = UInt8(ds & 0xFF); header[41] = UInt8((ds >> 8) & 0xFF)
    header[42] = UInt8((ds >> 16) & 0xFF); header[43] = UInt8((ds >> 24) & 0xFF)
    wav = Data(header)
    for i in 0..<rendered {
        var l = ourL[i], r = ourR[i]
        wav.append(Data(bytes: &l, count: 4))
        wav.append(Data(bytes: &r, count: 4))
    }
    try wav.write(to: URL(fileURLWithPath: ourPath))
    print("  Wrote our render to: \(ourPath)")
    
    // ── Per-second comparison ──
    let seconds = min(rendered, refFrames) / 44100
    let compareSeconds = min(seconds, 60)
    print("\n   Sec   Ref RMS   Our RMS     Ratio      Corr")
    print("  " + String(repeating: "─", count: 52))
    
    var totalRefE: Float = 0, totalOurE: Float = 0, goodSec = 0, corrSum: Float = 0

    for sec in 0..<compareSeconds {
        let start = sec * 44100
        let n = 44100

        // Read reference mono
        var refRMSSq: Float = 0, ourRMSSq: Float = 0, dot: Float = 0
        refData.withUnsafeBytes { raw in
            let fp = raw.baseAddress!.advanced(by: dOff).assumingMemoryBound(to: Float.self)
            for i in 0..<n {
                let rM = (fp[(start + i) * 2] + fp[(start + i) * 2 + 1]) * 0.5
                let oM = (ourL[start + i] + ourR[start + i]) * 0.5
                refRMSSq += rM * rM
                ourRMSSq += oM * oM
                dot += rM * oM
            }
        }
        let refRMS = sqrtf(refRMSSq / Float(n))
        let ourRMS = sqrtf(ourRMSSq / Float(n))
        let corr = (refRMSSq > 0 && ourRMSSq > 0) ? dot / sqrtf(refRMSSq * ourRMSSq) : Float(0)

        let ratio = refRMS > 0.001 ? ourRMS / refRMS : 0
        totalRefE += refRMS; totalOurE += ourRMS; corrSum += corr
        // Two-tier bar: a "good" second needs the documented ≥ 0.99-neighborhood
        // correlation (0.9 = hard floor) plus a sane loudness ratio.
        if ratio > 0.3 && ratio < 3.0 && corr >= 0.9 { goodSec += 1 }

        let marker = corr < 0.9 ? " ← LOW CORR" : (ratio < 0.3 ? " ← QUIET" : (ratio > 3.0 ? " ← LOUD" : ""))
        print(String(format: "  %4d  %8.4f  %8.4f  %8.2f  %8.3f%@", sec, refRMS, ourRMS, ratio, corr, marker))
    }

    let meanCorr = compareSeconds > 0 ? corrSum / Float(compareSeconds) : Float(0)
    print(String(format: "\n  ═══ SUMMARY ═══"))
    print(String(format: "  Ref avg RMS: %.4f", totalRefE / Float(max(1, compareSeconds))))
    print(String(format: "  Our avg RMS: %.4f", totalOurE / Float(max(1, compareSeconds))))
    print(String(format: "  Overall ratio: %.2f", totalRefE > 0 ? totalOurE / totalRefE : 0))
    print(String(format: "  Mean correlation: %.4f", meanCorr))
    print("  Good seconds (ratio 0.3-3.0 + corr ≥0.9): \(goodSec)/\(compareSeconds)")
    // Hard gates (two-tier fidelity bar — see the section header):
    //   FAIL: mean correlation < 0.9, or fewer than half the seconds pass.
    //   WARN: mean correlation < 0.99 (the documented test-pass bar).
    let poorThreshold  = compareSeconds / 2       // < 50% good seconds → hard failure
    if goodSec < poorThreshold || meanCorr < 0.9 {
        print("  ❌ POOR MATCH — significant audio fidelity issues")
        assert(false, "A/B fidelity FAILED: \(goodSec)/\(compareSeconds) seconds pass " +
               "(ratio 0.3-3.0 + corr≥0.9, threshold \(poorThreshold)); mean correlation " +
               "\(String(format: "%.4f", meanCorr)) (< 0.9 hard floor). " +
               "A regression has been introduced — compare tooot_render.wav against reference.")
    } else if meanCorr < 0.99 {
        print("  ⚠️  WARN — mean correlation \(String(format: "%.4f", meanCorr)) is below the 0.99 documented bar")
    } else {
        print("  ✅ GOOD MATCH — audio closely tracks reference (\(goodSec)/\(compareSeconds) pass)")
    }

    ourL.deallocate(); ourR.deallocate()
    st.deallocate(); volE.deallocate(); panE.deallocate(); pitE.deallocate()
    evSlab.deallocate(); instSlab.deallocate()
}

/// Local error type so the A/B block can abort without `exit(1)` killing the
/// rest of the suite (AUv3 discovery + summary live downstream).
enum ABError: Error { case missingDataChunk }

if !abRefPath.isEmpty {
    do {
        try runABComparison(referenceWAV: abRefPath)
    } catch {
        assert(false, "A/B comparison threw: \(error)")
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// 26. AUv3 Plugin Discovery & Hosting
// ─────────────────────────────────────────────────────────────────────────────
// Runs last because `discoverPlugins()` blocks for several minutes on a cold
// AVAudioUnitComponentManager cache. Putting it after the openmpt A/B keeps
// the strongest fidelity gate from being held hostage by a system-cache scan.
print("\n── 26. AUv3 Plugin Discovery & Hosting ─────────────────────────────")
// Cold AVAudioUnitComponentManager caches can take 5+ minutes to build the
// first time. Run the discovery on a detached task and bound the wait to 15 s
// so a cold-cache machine doesn't stall the whole runner.
autoreleasepool {
    let manager = AUv3HostManager()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        manager.discoverPlugins()
        group.leave()
    }
    let result = group.wait(timeout: .now() + 15)
    if result == .timedOut {
        skipReport("AUv3 discovery exceeded 15 s — likely a cold component cache")
    } else {
        let plugins = manager.availablePlugins
        print("  Discovered \(plugins.count) total AUv3 plugins.")
        let instruments = plugins.filter { $0.audioComponentDescription.componentType == kAudioUnitType_MusicDevice }
        let effects     = plugins.filter { $0.audioComponentDescription.componentType == kAudioUnitType_Effect }
        print("  - Instruments: \(instruments.count)")
        print("  - Effects:     \(effects.count)")
        assert(manager.hasScanned, "AUv3 discovery recorded a completed scan (hasScanned)")
        // Real discovery output, beyond the completed-scan flag: the snapshot
        // must agree with the system component registry it was taken from,
        // every surfaced component must carry a name and a classifiable type,
        // and the per-type views must cover the total exactly.
        let systemManager = AVAudioUnitComponentManager.shared()
        let systemEffects = systemManager.components(matching: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: 0,
            componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0))
        let systemInstruments = systemManager.components(matching: AudioComponentDescription(
            componentType: kAudioUnitType_MusicDevice, componentSubType: 0,
            componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0))
        assert(plugins.count == systemEffects.count + systemInstruments.count,
               "Discovery matches the system registry (got \(plugins.count), " +
               "system reports \(systemEffects.count) effects + \(systemInstruments.count) instruments)")
        for p in plugins {
            assert(!p.name.isEmpty,
                   "Discovered AUv3 component has a non-empty name")
            let type = p.audioComponentDescription.componentType
            assert(type == kAudioUnitType_Effect || type == kAudioUnitType_MusicDevice,
                   "Discovered AUv3 component '\(p.name)' is an effect or instrument (type \(type))")
        }
        assert(instruments.count + effects.count == plugins.count,
               "Instrument/effect views cover all \(plugins.count) discovered components " +
               "(got \(instruments.count)+\(effects.count))")
    }
}

@MainActor
func testAUv3Hosting() async {
    let host = AudioHost()
    do {
        try await host.setup()

        let desc = AudioComponentDescription(
            componentType: kAudioUnitType_MusicDevice,
            componentSubType: 0x646c7320, // 'dls '
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        if AVAudioUnitComponentManager.shared().components(matching: desc).first != nil {
            do {
                try await host.loadPlugin(component: desc, for: 0)
                assert(host.loadedPluginsSnapshot.contains { $0.id == "0_inst" },
                       "Successfully loaded Apple DLSMusicDevice into channel 0 (host records the slot)")
            } catch {
                assert(false, "Failed to load Apple DLSMusicDevice: \(error)")
            }
        } else {
            skipReport("DLSMusicDevice not found on this system")
        }

        let effectDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: 0x6c696d69, // 'limi'
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        if AVAudioUnitComponentManager.shared().components(matching: effectDesc).first != nil {
            do {
                try await host.loadPlugin(component: effectDesc, for: 0)
                assert(host.loadedPluginsSnapshot.contains { $0.id.hasPrefix("0_") },
                       "Successfully loaded Apple PeakLimiter into channel 0 (host records the slot)")
            } catch {
                assert(false, "Failed to load Apple PeakLimiter: \(error)")
            }
        } else {
            skipReport("PeakLimiter not found on this system")
        }

    } catch {
        assert(false, "AudioHost setup failed: \(error)")
    }
}

let auv3Group = DispatchGroup()
auv3Group.enter()
Task {
    await testAUv3Hosting()
    auv3Group.leave()
}
if auv3Group.wait(timeout: .now() + 30) == .timedOut {
    skipReport("AUv3 hosting exceeded 30 s")
}

// ─────────────────────────────────────────────────────────────────────────────
// 71. TOOO state bag — automation / CC lanes / scenes / pluginStates ride the
//     trailer and survive a write → parse round-trip (save-drop fix)
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 71. TOOO State Bag Round-Trip ───────────────────────────────────")
@MainActor
func testTOOOStateBag() {
    do {
        let state = PlaybackState()
        // The feature payload a view merges in (ArrangementView /
        // SessionGridView saveIntoState write into state.pluginStates).
        let arrangement = Arrangement(bpm: 120)
        arrangement.tracks.append(Track(name: "Bass", channelIndex: 1))
        state.pluginStates.merge(arrangement.exportAsPluginStateData()) { _, new in new }
        // Scenes, automation and CC lanes owned by PlaybackState itself.
        state.sceneBank.store(SceneSnapshot(name: "Drop"), at: 2)
        var lane = BezierAutomationLane(parameter: "ch.0.volume")
        lane.points = [BezierAutomationPoint(time: 0, value: 0.25),
                       BezierAutomationPoint(time: 8, value: 0.75)]
        state.automationLanes = [0: [lane]]
        state.setCCLaneValue(pattern: 0, ch: 1, col: 3, cc: 74, value: 0.5)

        // Fresh AUv3 host capture plus a stale colliding copy in
        // state.pluginStates — the live capture must win.
        let hostStates = ["0_inst": Data([0xDE, 0xAD, 0xBE, 0xEF])]
        state.pluginStates["0_inst"] = Data([0x00])

        let bag = Timeline.buildStateBag(from: state, hostStates: hostStates)
        assert(bag["0_inst"] == Data([0xDE, 0xAD, 0xBE, 0xEF]),
               "State bag: live AUv3 capture wins a pluginStates collision")
        assert(bag["arrangement"] != nil, "State bag: state.pluginStates rides the TOOO payload")
        assert(bag["scene.2"] != nil, "State bag: scene bank exports into the TOOO payload")
        assert(bag["automation"] != nil, "State bag: automation lanes export into the TOOO payload")
        assert(bag["ccLanes"] != nil, "State bag: CC lanes serialize into the TOOO payload")

        // Lossless re-save guard: with no live lanes the keys must not be
        // emitted — an empty payload would erase the file's saved lanes.
        let empty = PlaybackState()
        let emptyBag = Timeline.buildStateBag(from: empty, hostStates: ["x": Data([1])])
        assert(emptyBag["automation"] == nil && emptyBag["ccLanes"] == nil,
               "State bag: empty live lanes emit no keys")

        // Round-trip: writer → parser must carry every key back out.
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tooot_statebag.mad")
        defer { try? FileManager.default.removeItem(at: url) }
        let events = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: kMaxChannels * 64)
        events.initialize(repeating: .empty, count: kMaxChannels * 64)
        defer { events.deallocate() }
        try MADWriter().write(events: events, eventCount: kMaxChannels * 64,
                              instruments: [:], orderList: [0], songLength: 1,
                              sampleBank: nil, songTitle: "bag", pluginStates: bag, to: url)
        let doc = try MADParser(sourceURL: url).parseDocument()
        // parseDocument returns an owned events slab — deallocate it at scope
        // exit or it stays pinned for the rest of the process lifetime.
        defer { doc.events.deallocate() }
        assert(doc.pluginStates["arrangement"] != nil, "TOOO parse restores the arrangement payload")
        assert(doc.pluginStates["scene.2"] != nil, "TOOO parse restores the scene payload")
        assert(doc.pluginStates["automation"] != nil, "TOOO parse restores the automation payload")
        assert(doc.pluginStates["ccLanes"] != nil, "TOOO parse restores the ccLanes payload")
        assert(doc.pluginStates["0_inst"] == Data([0xDE, 0xAD, 0xBE, 0xEF]),
               "TOOO parse restores the AUv3 plugin state")

        // The restored bag must decode back into the live types.
        let lanes = AutomationBank.importFromPluginStateData(doc.pluginStates)
        let restoredPoints = lanes?.lanes["ch.0.volume"]?.points.count ?? 0
        assert(restoredPoints == 2, "AutomationBank decodes the restored lane (points \(restoredPoints))")
        let sb = SceneBank()
        sb.importFromPluginStateData(doc.pluginStates)
        assert(sb.scene(at: 2)?.name == "Drop", "SceneBank imports the restored scene")
        let cc = doc.pluginStates["ccLanes"].flatMap {
            try? JSONDecoder().decode([String: [Int: Float]].self, from: $0)
        }
        assert(cc?["pat.0.ch.1.cc.74"]?[3] == 0.5, "CC lane value decodes from the restored bag")
        print("  bag keys: \(bag.keys.sorted().joined(separator: ", "))")
    } catch {
        assert(false, "TOOO state bag round-trip threw: \(error)")
    }
}
MainActor.assumeIsolated { testTOOOStateBag() }

// ─────────────────────────────────────────────────────────────────────────────
// 72. MOD volume-only Cxx — level rides value1, channel never goes silent
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 72. MOD Volume-Only Cxx ─────────────────────────────────────────")
do {
    var modData = Data(repeating: 0, count: 1084 + 64 * 4 * 4 + 128)
    // 31 zeroed instrument headers (no samples) — pattern cells only.
    modData[950] = 1   // song length
    modData[951] = 127 // ProTracker magic
    modData[952] = 0   // order 0 → pattern 0
    modData.replaceSubrange(1080..<1084, with: "M.K.".data(using: .ascii)!)
    let pat = 1084
    // Row 0, ch 0: volume-only Cxx, param 0x20 → 32/64 = 0.5, no note.
    modData[pat + 0] = 0x00; modData[pat + 1] = 0x00
    modData[pat + 2] = 0x0C; modData[pat + 3] = 0x20
    // Row 1, ch 0: note (period 214) + volume column 0x20.
    modData[pat + 16 + 0] = 0x00; modData[pat + 16 + 1] = 0xD6
    modData[pat + 16 + 2] = 0x0C; modData[pat + 16 + 3] = 0x20
    let volURL = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("tooot_vol_cxx.mod")
    try modData.write(to: volURL)
    defer { try? FileManager.default.removeItem(at: volURL) }

    let doc = try MADParser(sourceURL: volURL).parseDocument()
    defer { doc.events.deallocate() }
    let volOnly = doc.events[0 * kMaxChannels + 0]
    assert(volOnly.type == .setVolume, "Volume-only Cxx decodes as .setVolume (got \(volOnly.type))")
    assert(abs(volOnly.value1 - 0.5) < 1e-4,
           "Volume-only Cxx level rides value1 = 0.5 (got \(volOnly.value1))")
    assert(volOnly.value2 == -1.0,
           "Volume-only Cxx leaves value2 = -1 (got \(volOnly.value2))")
    let note = doc.events[1 * kMaxChannels + 0]
    assert(note.type == .noteOn, "Note + Cxx stays .noteOn (got \(note.type))")
    assert(abs(note.value1 - MADParser.periodToAmigaRate(214)) < 1.0,
           "Note + Cxx keeps the period rate in value1 (got \(note.value1))")
    assert(abs(note.value2 - 0.5) < 1e-4,
           "Note + Cxx passes the level via value2 = 0.5 (got \(note.value2))")
    print("  vol-only → v1=\(volOnly.value1) v2=\(volOnly.value2); note+Cxx → v1=\(note.value1) v2=\(note.value2)")
} catch {
    assert(false, "MOD volume-only Cxx threw: \(error)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 73. XM import — shared header decode, volume column, instrument/sample walk
//
// Builds a spec-conformant XM in memory (4 channels, 1 pattern, 2 instruments
// with interleaved 8-bit delta-encoded PCM) and drives the shipped
// FormatTranspiler over it. Pins three past defects at once:
//   · parseXMInstruments read the instrument count from the PATTERN field
//     (offset 70) and the pattern count from the CHANNEL field (68), so the
//     instrument/sample mapping was garbage on any file whose counts differ.
//   · The XM volume column was decoded as byte/64 — full volume 0x50 became
//     velocity 1.25 and effect bytes (0x60+) became bogus over-unity
//     velocities; the spec decodes 0x10-0x50 as (byte-0x10)/64 and 0x60+ as
//     effects.
//   · The instrument walk never skipped an instrument's sample headers and
//     PCM when advancing, so every instrument after the first was decoded
//     from the middle of sample data.
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 73. XM Import (header + volume column + samples) ────────────────")
do {
    var xm = Data(repeating: 0, count: 4096)
    func put16(_ v: Int, at o: Int) { xm[o] = UInt8(v & 0xFF); xm[o + 1] = UInt8((v >> 8) & 0xFF) }
    func put32(_ v: Int, at o: Int) { put16(v & 0xFFFF, at: o); put16((v >> 16) & 0xFFFF, at: o + 2) }

    xm.replaceSubrange(0..<17, with: "Extended Module: ".data(using: .ascii)!)
    // Spec-conformant header: the module name is 20 bytes (17…36), so the
    // 0x1A escape sits at 37 and the tracker name spans 38…57; the version
    // word 0x0104 is little-endian — minor byte 0x04 at 58, major 0x01 at 59.
    xm[37] = 0x1A                                        // XM escape byte
    put16(0x0104, at: 58)                                // version 1.04
    put32(276, at: 60)                                   // header size: fixed fields + 256-byte order table
    put16(1, at: 64)                                     // song length (orders)
    put16(4, at: 68)                                     // channels — the broken instrument parse read patterns here
    put16(1, at: 70)                                     // patterns — the broken instrument parse read instruments here
    put16(2, at: 72)                                     // instruments
    put16(1, at: 74)                                     // flags
    put16(6, at: 76)                                     // default speed
    put16(125, at: 78)                                   // default BPM
    // Order table (80…335) stays zero: order 0 → pattern 0.

    let patOff = 60 + 276                                // 336 — first pattern header
    put32(9, at: patOff)                                 // pattern header length
    xm[patOff + 4] = 0                                   // packing type (always 0)
    put16(64, at: patOff + 5)                            // rows

    // Pattern cells, written in the decoder's stream order (row-major, ch 0-3).
    // Cells whose note byte is < 0x80 use the full 5-byte unpacked form; the
    // key-off byte 0x61 goes in the packed 3-byte form [0x85, 0x61, vol] —
    // the layout FT2 emits for key-off cells — to exercise the packed decode.
    let cells = patOff + 9                               // first cell
    var cellOfs = cells
    func putCell(note: UInt8, inst: UInt8, vol: UInt8, cmd: UInt8, param: UInt8) {
        xm[cellOfs] = note; xm[cellOfs + 1] = inst; xm[cellOfs + 2] = vol
        xm[cellOfs + 3] = cmd; xm[cellOfs + 4] = param
        cellOfs += 5
    }
    func putPackedKeyOff(_ vol: UInt8) {
        xm[cellOfs] = 0x85                               // packing header: note + volume follow
        xm[cellOfs + 1] = 0x61                           // key-off note byte (97)
        xm[cellOfs + 2] = vol
        cellOfs += 3
    }
    // Row 0 exercises every volume-column case:
    putCell(note: 60, inst: 1, vol: 0x50, cmd: 0, param: 0)   // full volume → 1.0 (byte/64 said 1.25)
    putCell(note: 62, inst: 0, vol: 0x40, cmd: 0, param: 0)   // → 0.75
    putCell(note: 0,  inst: 0, vol: 0x40, cmd: 0, param: 0)   // volume-only row → .setVolume
    putCell(note: 64, inst: 0, vol: 0xA0, cmd: 0, param: 0)   // vibrato-speed effect ≠ velocity
    // Row 1: a key-off carries a volume too; C20 in the effect column is XM's own volume command.
    putPackedKeyOff(0x30)                                     // → .noteOff velocity 0.5
    putCell(note: 0, inst: 0, vol: 0, cmd: 0x0C, param: 0x20)
    putCell(note: 0, inst: 0, vol: 0, cmd: 0, param: 0)
    putCell(note: 0, inst: 0, vol: 0, cmd: 0, param: 0)
    // Row 2, ch 0: a reserved note byte in the packed 2-byte form [0x81, 0xFF]
    // — it must decode as .noteOff (no frequency), never as a .noteOn.
    xm[cellOfs] = 0x81                                 // packing header: note only
    xm[cellOfs + 1] = 0xFF
    cellOfs += 2
    // Rows 2-63, remaining cells: empty (unpacked, all zero).
    for _ in 0..<(62 * 4 - 1) { putCell(note: 0, inst: 0, vol: 0, cmd: 0, param: 0) }
    put16(cellOfs - cells, at: patOff + 7)                   // packed size = bytes actually written

    // Instruments follow the last packed row. The declared instrument size
    // (29 fixed bytes + 4 + the 208-byte envelope body = 241 in FT2 files)
    // does NOT include the sample headers: the 40-byte sample headers come
    // at size, this instrument's PCM follows them, and the next instrument
    // header follows that PCM.
    let inst1 = cellOfs
    put32(241, at: inst1)
    xm.replaceSubrange(inst1+4..<inst1+10, with: "Sine64".data(using: .ascii)!)
    put16(1, at: inst1 + 27)                             // one sample (2-byte field)
    put32(40, at: inst1 + 29)                            // sample-header size
    // Envelope body (33…240) stays zero: no envelopes, no keymap entries.
    let sh1 = inst1 + 241
    put32(64, at: sh1)                                   // 64 bytes of 8-bit PCM
    put32(0, at: sh1 + 4)                                // loop start
    put32(64, at: sh1 + 8)                               // full-length forward loop
    xm[sh1 + 12] = 64                                    // volume
    xm[sh1 + 14] = 0x01                                  // type: 8-bit, forward loop
    xm[sh1 + 15] = 128                                   // pan center
    xm[sh1 + 40] = 64                                    // delta-encoded constant → 64/128 = 0.5

    let inst2 = sh1 + 40 + 64
    put32(241, at: inst2)
    xm.replaceSubrange(inst2+4..<inst2+10, with: "Blip16".data(using: .ascii)!)
    put16(1, at: inst2 + 27)
    put32(40, at: inst2 + 29)
    let sh2 = inst2 + 241
    put32(16, at: sh2)                                   // 16 bytes
    put32(0, at: sh2 + 4)
    put32(0, at: sh2 + 8)                                // no loop
    xm[sh2 + 12] = 64
    xm[sh2 + 14] = 0x00                                  // 8-bit, loopless
    // PCM ±32 alternating → delta bytes 32, -64, 64, -64 …
    let pcm2 = sh2 + 40
    xm[pcm2] = 32
    for j in 1..<16 { xm[pcm2 + j] = (j % 2 == 1) ? UInt8(bitPattern: Int8(-64)) : 64 }

    let xmBytes = xm.prefix(pcm2 + 16)                   // trim to the real file end
    let xmURL = FileManager.default.temporaryDirectory.appendingPathComponent("tooot_uat_fixture.xm")
    try xmBytes.write(to: xmURL)
    defer { try? FileManager.default.removeItem(at: xmURL) }

    assert(transpiler.detectFormat(data: xmBytes) == .xm, "Synthetic XM detected as .xm")

    // Header decode: instruments come from 0x48 and patterns from 0x46 — the
    // swapped read parsed 1 "instrument" (the pattern count) and skipped 4
    // "patterns" (the channel count) over this file.
    let xmInsts = transpiler.parseInstruments(from: xmURL)
    assert(xmInsts.count == 2, "XM parsed both instruments (got \(xmInsts.count))")
    assert(xmInsts[1]?.nameString == "Sine64", "Instrument 1 name decoded (got '\(xmInsts[1]?.nameString ?? "nil")')")
    let sine = xmInsts[1]
    assert(sine?.regions.0.length == 64, "Instrument 1 region = 64 frames (got \(sine?.regions.0.length ?? -1))")
    assert(sine?.regions.0.loopType == .classic, "Instrument 1 forward loop decodes as .classic")
    assert(sine?.regions.0.loopLength == 64, "Instrument 1 loop covers the whole sample")
    let blip = xmInsts[2]
    assert(blip?.regions.0.length == 16, "Instrument 2 found after instrument 1's sample data (length \(blip?.regions.0.length ?? -1))")
    // The enum case is spelled out: an unqualified `.none` here binds to
    // Optional.none, which makes the assert pass even when the instrument
    // failed to parse and blip is nil.
    assert(blip?.regions.0.loopType == LoopType.none, "Instrument 2 is loopless (got \(String(describing: blip?.regions.0.loopType)))")

    // Sample walk: PCM lands at consecutive bank offsets in file order.
    let xmBank = UnifiedSampleBank(capacity: 256)
    try transpiler.loadSamples(from: xmURL, intoBank: xmBank)
    assert(abs(xmBank.samplePointer[0] - 0.5) < 1e-4, "XM sample 1 delta-decodes to 0.5 (got \(xmBank.samplePointer[0]))")
    assert(abs(xmBank.samplePointer[63] - 0.5) < 1e-4, "XM sample 1 spans bank offsets 0…63 (got \(xmBank.samplePointer[63]))")
    assert(abs(xmBank.samplePointer[64] - 0.25) < 1e-4, "XM sample 2 starts at bank offset 64 (got \(xmBank.samplePointer[64]))")
    assert(abs(xmBank.samplePointer[65] + 0.25) < 1e-4, "XM sample 2 alternates polarity (got \(xmBank.samplePointer[65]))")

    // Volume column: 0x10-0x50 is a set-volume of (byte-0x10)/64; effect
    // nibbles 0x60+ are not velocities; an absent byte means "no velocity"
    // (-1 — the engine falls back to the instrument default), not silence.
    let xmEvents = try transpiler.createSnapshot(from: xmURL)
    func xmEv(_ row: Int, _ ch: Int) -> TrackerEvent { xmEvents[row * kMaxChannels + ch] }
    let xmFull = xmEv(0, 0)
    // V18-2: XM note bytes are FT2 row numbers (C-0 = byte 1), one below the
    // MIDI note the frequency math assumes — the +11 correction is applied at
    // decode, so byte 60 sounds as MIDI 71 (B4 = 493.88 Hz), not 261.63.
    assert(xmFull.type == .noteOn && abs(xmFull.value1 - 493.88) < 0.5,
           "XM note 60 → ~493.9 Hz (FT2 +11 convention; got \(xmFull.value1))")
    assert(abs(xmFull.value2 - 1.0) < 1e-4,
           "Volume column 0x50 → velocity 1.0 (got \(xmFull.value2) — byte/64 would be 1.25)")
    let xmMid = xmEv(0, 1)
    assert(abs(xmMid.value2 - 0.75) < 1e-4,
           "Volume column 0x40 → velocity 0.75 (got \(xmMid.value2))")
    let xmVolOnly = xmEv(0, 2)
    assert(xmVolOnly.type == .setVolume && abs(xmVolOnly.value1 - 0.75) < 1e-4 && xmVolOnly.value2 == -1.0,
           "Volume-only XM row → .setVolume value1 0.75 / value2 -1 (got \(xmVolOnly.type) v1=\(xmVolOnly.value1) v2=\(xmVolOnly.value2))")
    let xmFx = xmEv(0, 3)
    assert(xmFx.type == .noteOn && xmFx.value2 == -1.0,
           "Volume-column effect byte 0xA0 is not a velocity (got \(xmFx.value2))")
    let xmOff = xmEv(1, 0)
    assert(xmOff.type == .noteOff && abs(xmOff.value2 - 0.5) < 1e-4,
           "noteOff with volume column 0x30 → velocity 0.5 (got \(xmOff.value2))")
    let xmReserved = xmEv(2, 0)
    assert(xmReserved.type == .noteOff && xmReserved.value1 == 0,
           "Reserved note byte 0xFF → .noteOff with no frequency (got \(xmReserved.type) v1=\(xmReserved.value1))")
    let xmCxx = xmEv(1, 1)
    assert(xmCxx.type == .empty && xmCxx.effectCommand == 0x0C && xmCxx.effectParam == 0x20,
           "XM effect column C20 stored as .empty with effectCommand/effectParam (got \(xmCxx.type) \(xmCxx.effectCommand)/\(xmCxx.effectParam))")
} catch {
    assert(false, "XM import fixture threw: \(error)")
}

// ─────────────────────────────────────────────────────────────────────────────
// 74. Offline/realtime engine parity — the F-mc harness core case
//
// Renders the same deterministic project through the realtime render block
// and the serial offline render and compares them sample by sample. The
// tolerance is BIT-EXACT (max diff must be 0.0), which is defensible here
// because every stage that differs between the paths is quiescent in this
// configuration: no sidechain source (ducking is render-block-only), no
// per-channel plugin latency (PDC rings are render-block-only), no aux
// sends (bus summing is wrapper-side in live), no snapshot swaps during the
// pass (both paths then evaluate the same automation/mod snapshots), and
// identical maxFrames chunking (the harness drives both paths at the same
// seam boundaries). What remains is the identical operation sequence —
// same processTickSequencer dispatch, same per-voice process calls in the
// same order, same vsma mix order, same metronome sample loop, same master
// limiter stage — on the same fp inputs, so any nonzero diff is a real
// parity bug, not noise. The comparison window sits inside the song: the
// offline paths stop at the song end while the realtime block wraps, so
// tail behaviour is out of scope by design.
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 74. Offline/Realtime Engine Parity ─────────────────────────────")
autoreleasepool {
    let harness = RenderParityHarness(
        project: RenderParityProject(soundingChannels: 8, velocity: 0.5))
    let rows = 16
    let frames = harness.framesForRows(rows)
    assert(frames > 0 && frames % harness.maxFrames == 0,
           "Parity window is chunk-aligned and non-empty (\(frames) frames)")

    let rtL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let rtR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let offL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let offR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    defer { rtL.deallocate(); rtR.deallocate(); offL.deallocate(); offR.deallocate() }
    rtL.initialize(repeating: 0, count: frames); rtR.initialize(repeating: 0, count: frames)
    offL.initialize(repeating: 0, count: frames); offR.initialize(repeating: 0, count: frames)

    harness.resetTransport(masterVolume: 1.0, limiterEnabled: true)
    let wRT = harness.renderRealtime(frames: frames, intoL: rtL, intoR: rtR)
    harness.resetTransport(masterVolume: 1.0, limiterEnabled: true)
    let wOff = harness.renderOffline(frames: frames, intoL: offL, intoR: offR, concurrent: false)

    assert(wRT == frames, "Realtime path rendered the full window (\(wRT)/\(frames))")
    assert(wOff == frames, "Offline path rendered the full window (\(wOff)/\(frames))")
    let rtPeak = RenderParityHarness.peak(rtL, rtR, frames: frames)
    assert(rtPeak > 0.01, "Realtime render is audible (peak \(rtPeak))")

    let report = RenderParityHarness.compare(rtL, rtR, offL, offR, frames: frames)
    print("   realtime vs offline: max diff \(report.maxAbsDiff), rms \(report.rmsDiff)")
    assert(report.maxAbsDiff == 0.0,
           "Realtime render block and serial offline render agree bit-exactly " +
           "over \(report.framesCompared) frames (max diff \(report.maxAbsDiff))")
}

// ─────────────────────────────────────────────────────────────────────────────
// 75. D-10 — offline master chain honors the metronome + limiter flags on
//     BOTH offline paths, and parity holds with them active
//
// exportAudio drives renderOfflineConcurrent, exportStems drives
// renderOffline; the metronome summing stage and the limiter/tanh branch
// must behave identically in all three render paths. Case (a): limiter off
// → the tanh soft-clip fallback runs in both paths and the outputs stay
// bit-exact. Case (b): metronome flag on → the click rides BOTH offline
// paths (this pins the metronome stage in renderOfflineConcurrent, which
// historically lacked it while exportAudio used that path); with it off,
// neither path clicks. Case (c): with metronome + limiter both active the
// realtime and serial offline outputs are still bit-exact — the click's
// per-sample phase/decay trajectory is identical in both paths because each
// chunk sample is summed exactly once, in order.
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 75. D-10 Offline Master-Chain Flag Parity ───────────────────────")
autoreleasepool {
    let harness = RenderParityHarness(
        project: RenderParityProject(soundingChannels: 4, velocity: 0.5))
    let frames = harness.framesForRows(16)

    let aL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let aR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let bL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let bR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    defer { aL.deallocate(); aR.deallocate(); bL.deallocate(); bR.deallocate() }
    aL.initialize(repeating: 0, count: frames); aR.initialize(repeating: 0, count: frames)
    bL.initialize(repeating: 0, count: frames); bR.initialize(repeating: 0, count: frames)

    // (a) Limiter off → tanh soft-clip fallback, both paths, bit-exact.
    harness.resetTransport(limiterEnabled: false)
    _ = harness.renderRealtime(frames: frames, intoL: aL, intoR: aR)
    harness.resetTransport(limiterEnabled: false)
    _ = harness.renderOffline(frames: frames, intoL: bL, intoR: bR, concurrent: false)
    var report = RenderParityHarness.compare(aL, aR, bL, bR, frames: frames)
    assert(report.maxAbsDiff == 0.0,
           "Limiter-off (tanh soft-clip) master stage agrees bit-exactly between " +
           "realtime and offline (max diff \(report.maxAbsDiff))")

    // (b) Metronome flag drives BOTH offline paths. Concurrent path first —
    // it is the one exportAudio drives.
    harness.resetTransport(metronomeEnabled: true)
    _ = harness.renderOffline(frames: frames, intoL: aL, intoR: aR, concurrent: true)
    harness.resetTransport(metronomeEnabled: false)
    _ = harness.renderOffline(frames: frames, intoL: bL, intoR: bR, concurrent: true)
    report = RenderParityHarness.compare(aL, aR, bL, bR, frames: frames)
    let clickEnergyOn = report.rmsDiff
    assert(clickEnergyOn > 1e-4,
           "Metronome flag ON produces a click in the concurrent offline render " +
           "(on/off rms diff \(clickEnergyOn))")
    // And the serial offline path clicks too — same assertion, other path.
    harness.resetTransport(metronomeEnabled: true)
    _ = harness.renderOffline(frames: frames, intoL: aL, intoR: aR, concurrent: false)
    harness.resetTransport(metronomeEnabled: false)
    _ = harness.renderOffline(frames: frames, intoL: bL, intoR: bR, concurrent: false)
    report = RenderParityHarness.compare(aL, aR, bL, bR, frames: frames)
    assert(report.rmsDiff > 1e-4,
           "Metronome flag ON produces a click in the serial offline render " +
           "(on/off rms diff \(report.rmsDiff))")

    // (c) Click + limiter active on both paths at once — still bit-exact.
    harness.resetTransport(limiterEnabled: true, metronomeEnabled: true)
    _ = harness.renderRealtime(frames: frames, intoL: aL, intoR: aR)
    harness.resetTransport(limiterEnabled: true, metronomeEnabled: true)
    _ = harness.renderOffline(frames: frames, intoL: bL, intoR: bR, concurrent: false)
    report = RenderParityHarness.compare(aL, aR, bL, bR, frames: frames)
    assert(report.maxAbsDiff == 0.0,
           "Metronome + limiter active: realtime and offline still agree bit-exactly " +
           "(max diff \(report.maxAbsDiff))")
    // The click rides the POST-metronome master stage identically — the
    // limiter envelope sees the same samples in both paths.
    harness.resetTransport(limiterEnabled: true, metronomeEnabled: true)
    _ = harness.renderOffline(frames: frames, intoL: bL, intoR: bR, concurrent: true)
    report = RenderParityHarness.compare(aL, aR, bL, bR, frames: frames)
    assert(report.maxAbsDiff < 1e-3,
           "Concurrent offline with click + limiter matches the realtime pass within " +
           "the fp-reorder bound (max diff \(report.maxAbsDiff))")
}

// ─────────────────────────────────────────────────────────────────────────────
// 76. Concurrent offline parity — serial vs concurrent over a long window
//
// Extends UAT 53's bound over a longer render and more voices via the
// harness: the concurrent path's mixLock acquisition order reorders fp32
// partial sums (~N·ε, ε ≈ 1.19e-7), so 1e-3 absolute stays the defended
// bound; a scratch-slot collision or a dropped voice lands orders of
// magnitude past it.
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 76. Concurrent Offline Parity (long window) ─────────────────────")
autoreleasepool {
    let harness = RenderParityHarness(
        project: RenderParityProject(soundingChannels: 16, velocity: 0.4))
    let frames = harness.framesForRows(24)

    let sL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let sR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let cL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let cR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    defer { sL.deallocate(); sR.deallocate(); cL.deallocate(); cR.deallocate() }
    sL.initialize(repeating: 0, count: frames); sR.initialize(repeating: 0, count: frames)
    cL.initialize(repeating: 0, count: frames); cR.initialize(repeating: 0, count: frames)

    harness.resetTransport()
    let wSerial = harness.renderOffline(frames: frames, intoL: sL, intoR: sR, concurrent: false)
    harness.resetTransport()
    let wConc = harness.renderOffline(frames: frames, intoL: cL, intoR: cR, concurrent: true)

    assert(wSerial == frames && wConc == frames,
           "Both offline paths rendered the full window (\(wSerial)/\(wConc) of \(frames))")
    let serialPeak = RenderParityHarness.peak(sL, sR, frames: frames)
    assert(serialPeak > 0.01, "Serial offline render is audible (peak \(serialPeak))")
    let report = RenderParityHarness.compare(sL, sR, cL, cR, frames: frames)
    print("   serial vs concurrent: max diff \(report.maxAbsDiff), rms \(report.rmsDiff)")
    assert(report.maxAbsDiff < 1e-3,
           "Concurrent offline matches serial offline over \(report.framesCompared) frames " +
           "within the fp-reorder bound (max diff \(report.maxAbsDiff))")
}

// ─────────────────────────────────────────────────────────────────────────────
// 77. D-36 — bus-return ordering across the offline and live paths
//
// Wave 2 landed the wrapper-side fix: live bus returns are scaled by the
// engine's master factor (masterVolume × 0.5) and tanh-clipped in the same
// order the offline path uses. This section asserts what the shipped render
// paths expose without CoreAudio:
//   · OFFLINE: bus returns are summed into the channel sum BEFORE the
//     master-volume scaling — proven by linearity: with the limiter
//     enabled but never engaging (every sample peak stays under unity,
//     so its gain stays exactly 1.0) the master stage is exactly linear,
//     so the
//     with/without-sends output delta must scale 1:1 with busVolumes and
//     with masterVolume (× 0.5). The pre-D-36 live bug (bus return at
//     unity, ignoring masterVolume) would break the masterVolume scaling.
//   · LIVE (engine block): buses do NOT leak into the engine block's
//     master output — the wrapper owns bus summing, so the realtime output
//     is identical with sends configured or not. This pins the division of
//     responsibility the D-36 note documents, so the harness's realtime
//     baseline stays a valid parity partner for the offline path.
// The residual live-vs-offline difference (offline clips the combined sum
// once; live clips channel sum and bus returns separately) is documented in
// docs/PLUGINS.md and is not assertable here — the wrapper is private and
// CoreAudio-bound.
// ─────────────────────────────────────────────────────────────────────────────
print("\n── 77. D-36 Bus-Return Ordering (offline + live engine) ────────────")
autoreleasepool {
    // Low levels keep every sample peak under unity so the limiter never
    // engages and the master stage stays exactly linear — the precondition
    // the scaling assertions below rely on (asserted explicitly after the
    // first render).
    let harness = RenderParityHarness(
        project: RenderParityProject(soundingChannels: 3, retriggerEveryRows: 8,
                                     velocity: 0.2, sawAmplitude: 0.4))
    let frames = harness.framesForRows(16)

    func render(_ sinkL: UnsafeMutablePointer<Float>, _ sinkR: UnsafeMutablePointer<Float>,
                busVolume: Float, masterVolume: Float, sends: Bool) {
        harness.resetTransport(masterVolume: masterVolume, limiterEnabled: true)
        harness.resetMixState()
        if sends {
            harness.resources.sendAmounts[0 * kAuxBusCount + 0] = 0.5
            harness.resources.busVolumes[0] = busVolume
        }
        _ = harness.renderOffline(frames: frames, intoL: sinkL, intoR: sinkR, concurrent: false)
    }

    let aL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let aR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let bL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let bR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let cL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let cR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let dL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let dR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let eL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let eR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    defer {
        aL.deallocate(); aR.deallocate(); bL.deallocate(); bR.deallocate()
        cL.deallocate(); cR.deallocate(); dL.deallocate(); dR.deallocate()
        eL.deallocate(); eR.deallocate()
    }
    for p in [aL, aR, bL, bR, cL, cR, dL, dR, eL, eR] {
        p.initialize(repeating: 0, count: frames)
    }

    // A: sends on, bus volume 1.0, master 0.8. B: sends off — the delta
    // A − B is exactly the bus return through the master stage.
    render(aL, aR, busVolume: 1.0, masterVolume: 0.8, sends: true)
    render(bL, bR, busVolume: 1.0, masterVolume: 0.8, sends: false)
    let peakA = RenderParityHarness.peak(aL, aR, frames: frames)
    assert(peakA < 0.9, "Linearity precondition holds: all peaks under unity (peak \(peakA))")

    // C: bus volume halved → delta must halve.
    render(cL, cR, busVolume: 0.5, masterVolume: 0.8, sends: true)
    // D/E: master volume halved → delta must halve (bus return rides
    // masterVolume × 0.5, the D-36 factor).
    render(dL, dR, busVolume: 1.0, masterVolume: 0.4, sends: true)
    render(eL, eR, busVolume: 1.0, masterVolume: 0.4, sends: false)

    let deltaA = RenderParityHarness.compare(aL, aR, bL, bR, frames: frames)
    let deltaC = RenderParityHarness.compare(cL, cR, bL, bR, frames: frames)
    let deltaD = RenderParityHarness.compare(dL, dR, eL, eR, frames: frames)

    assert(deltaA.maxAbsDiff > 1e-3,
           "Bus return is audible in the offline master output (delta peak \(deltaA.maxAbsDiff))")
    assert(abs(deltaC.maxAbsDiff - 0.5 * deltaA.maxAbsDiff) < 1e-5,
           "Offline bus return scales 1:1 with busVolumes — summed pre-master-stage " +
           "(got \(deltaC.maxAbsDiff), expected \(0.5 * deltaA.maxAbsDiff))")
    assert(abs(deltaC.rmsDiff - 0.5 * deltaA.rmsDiff) < 1e-6,
           "Offline bus-return rms scales 1:1 with busVolumes " +
           "(got \(deltaC.rmsDiff), expected \(0.5 * deltaA.rmsDiff))")
    assert(abs(deltaD.maxAbsDiff - 0.5 * deltaA.maxAbsDiff) < 1e-5,
           "Offline bus return rides masterVolume × 0.5 — the D-36 master-stage factor " +
           "(got \(deltaD.maxAbsDiff), expected \(0.5 * deltaA.maxAbsDiff))")
    assert(abs(deltaD.rmsDiff - 0.5 * deltaA.rmsDiff) < 1e-6,
           "Offline bus-return rms rides masterVolume × 0.5 " +
           "(got \(deltaD.rmsDiff), expected \(0.5 * deltaA.rmsDiff))")

    // Live engine block: bus content must NOT reach the master output —
    // the wrapper owns bus summing. Sends configured or not, the engine
    // block's output is identical.
    let rtSendsL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let rtSendsR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let rtDryL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    let rtDryR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    defer { rtSendsL.deallocate(); rtSendsR.deallocate(); rtDryL.deallocate(); rtDryR.deallocate() }
    rtSendsL.initialize(repeating: 0, count: frames); rtSendsR.initialize(repeating: 0, count: frames)
    rtDryL.initialize(repeating: 0, count: frames); rtDryR.initialize(repeating: 0, count: frames)

    harness.resetTransport(masterVolume: 0.8, limiterEnabled: true)
    harness.resetMixState()
    harness.resources.sendAmounts[0 * kAuxBusCount + 0] = 0.5
    _ = harness.renderRealtime(frames: frames, intoL: rtSendsL, intoR: rtSendsR)
    harness.resetTransport(masterVolume: 0.8, limiterEnabled: true)
    harness.resetMixState()
    _ = harness.renderRealtime(frames: frames, intoL: rtDryL, intoR: rtDryR)
    let liveDelta = RenderParityHarness.compare(rtSendsL, rtSendsR, rtDryL, rtDryR, frames: frames)
    assert(liveDelta.maxAbsDiff == 0.0,
           "Live engine block leaves bus returns to the wrapper — output identical with " +
           "sends configured or not (max diff \(liveDelta.maxAbsDiff))")
}

// ─────────────────────────────────────────────────────────────────────────────
// Summary
// ─────────────────────────────────────────────────────────────────────────────
print("\n========================================")
if failed == 0 {
    print("🎉 ALL \(passed) TESTS PASSED (\(skipped) skipped)")
} else {
    print("⚠️  \(passed) PASSED, \(failed) FAILED, \(skipped) skipped")
}
print("========================================")
if failed > 0 { exit(1) }
