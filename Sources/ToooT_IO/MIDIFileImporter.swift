/*
 *  PROJECT ToooT (ToooT_IO)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *  Standard MIDI File (.mid) import.
 */

import Foundation
import ToooT_Core

/// Turns a Standard MIDI File into a song: patterns, order list, tempo and one
/// simple instrument per part, so it plays as soon as it is opened.
public struct MIDIFileImporter {

    public enum ImportError: LocalizedError {
        case notAMIDIFile
        case noNotes

        public var errorDescription: String? {
            switch self {
            case .notAMIDIFile: return "not a Standard MIDI File"
            case .noNotes:      return "the file has no notes"
            }
        }
    }

    public struct Result {
        /// The caller owns `document.events`, as with `MADParser.parseDocument`.
        public let document: MADDocument
        public let noteCount: Int
        /// Notes that did not fit: past the 100-pattern limit, or no free channel.
        public let droppedNotes: Int
    }

    public init() {}

    public func load(from url: URL, sampleBank: UnifiedSampleBank) throws -> Result {
        try load(data: Data(contentsOf: url), sampleBank: sampleBank)
    }

    public func load(data: Data, sampleBank: UnifiedSampleBank) throws -> Result {
        let file = try MIDIFile(data: data)
        guard !file.notes.isEmpty else { throw ImportError.noNotes }
        let clock = BeatClock(file: file)
        let notes = file.notes.map {
            TimedNote(source: $0, start: clock.beat(atTick: $0.startTick), end: clock.beat(atTick: $0.endTick))
        }
        let grid = Grid.best(for: notes)

        var sounds = SoundSet(bank: sampleBank)
        let slabCount = kMaxChannels * Grid.maxRows
        let events = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: slabCount)
        events.initialize(repeating: .empty, count: slabCount)

        var firstChannel = 0
        var placed = 0
        var lastRow = 0
        let parts = Dictionary(grouping: notes) { $0.source.part }
        for part in parts.keys.sorted() {
            // Each part gets its own run of channels, one per overlapping note.
            var busyUntil: [Int] = []
            var noteOffs: [(row: Int, channel: Int)] = []
            for note in parts[part]!.sorted(by: { ($0.start, $0.source.key) < ($1.start, $1.source.key) }) {
                guard let row = grid.row(note.start) else { continue }
                let end = max(row + 1, grid.row(note.end) ?? Grid.maxRows)
                let lane = busyUntil.firstIndex { $0 <= row } ?? busyUntil.count
                let channel = firstChannel + lane
                guard channel < kMaxChannels else { continue }
                if lane == busyUntil.count { busyUntil.append(end) } else { busyUntil[lane] = end }

                let sound = sounds.sound(for: note.source, trackName: file.trackNames[part.track])
                events[row * kMaxChannels + channel] = TrackerEvent(
                    type: .noteOn, channel: UInt8(channel), instrument: sound.instrument,
                    value1: sound.frequency, value2: note.source.level)
                placed += 1
                lastRow = max(lastRow, row)
                if !sound.isOneShot, end < Grid.maxRows {
                    noteOffs.append((end, channel))
                    lastRow = max(lastRow, end)
                }
            }
            // A new note on the same row already cuts the old one.
            for off in noteOffs where events[off.row * kMaxChannels + off.channel].type == .empty {
                events[off.row * kMaxChannels + off.channel] = TrackerEvent(type: .noteOff, channel: UInt8(off.channel))
            }
            firstChannel = min(kMaxChannels, firstChannel + busyUntil.count)
        }

        let patternCount = lastRow / 64 + 1
        let document = MADDocument(
            events: events, instruments: sounds.instruments, pluginStates: [:],
            orderList: Array(0..<patternCount), songLength: patternCount,
            bpm: clock.bpm, ticksPerRow: grid.ticksPerRow)
        return Result(document: document, noteCount: placed, droppedNotes: notes.count - placed)
    }
}

// MARK: - File reading

/// One instrument line: a MIDI channel within a track. Files often reuse the
/// same channel on several tracks, so the channel alone is not enough.
private struct MIDIPart: Hashable, Comparable {
    let track: Int
    let channel: UInt8
    static func < (a: MIDIPart, b: MIDIPart) -> Bool { (a.track, a.channel) < (b.track, b.channel) }
}

private struct MIDINote {
    let part: MIDIPart
    let key: Int
    let program: UInt8
    /// Velocity scaled by the channel volume, 0...1.
    let level: Float
    let startTick: Int
    var endTick: Int
}

private struct MIDIFile {
    private(set) var ticksPerBeat = 480.0
    private(set) var tempos: [(tick: Int, microsecondsPerBeat: Double)] = []
    private(set) var notes: [MIDINote] = []
    private(set) var trackNames: [Int: String] = [:]

    init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= 14, bytes[0..<4].elementsEqual("MThd".utf8) else {
            throw MIDIFileImporter.ImportError.notAMIDIFile
        }
        let timecodeBased = bytes[12] & 0x80 != 0
        if timecodeBased {
            // Frames per second times ticks per frame, counted as 120 BPM beats.
            let framesPerSecond = -Double(Int8(bitPattern: bytes[12]))
            ticksPerBeat = max(1, framesPerSecond * Double(bytes[13]) / 2)
        } else {
            ticksPerBeat = Double(max(1, Int(bytes[12]) << 8 | Int(bytes[13])))
        }

        var position = 8 + Self.length(bytes, at: 4)
        var track = 0
        while position + 8 <= bytes.count {
            let start = position + 8
            let end = min(bytes.count, start + Self.length(bytes, at: position + 4))
            if bytes[position..<position + 4].elementsEqual("MTrk".utf8) {
                readTrack(bytes, from: start, to: end, track: track)
                track += 1
            }
            position = end
        }
        if timecodeBased { tempos = [] }   // fixed clock: tempo events do not apply
        tempos.sort { $0.tick < $1.tick }
    }

    private static func length(_ bytes: [UInt8], at i: Int) -> Int {
        Int(bytes[i]) << 24 | Int(bytes[i + 1]) << 16 | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
    }

    /// Reads events until the track ends or stops making sense. Notes read
    /// before any damage are kept.
    private mutating func readTrack(_ bytes: [UInt8], from start: Int, to end: Int, track: Int) {
        var i = start
        var tick = 0
        var status: UInt8 = 0
        var program = [UInt8](repeating: 0, count: 16)
        var volume = [Float](repeating: 100, count: 16)
        var pedal = [Bool](repeating: false, count: 16)
        /// Indices into `notes`, oldest first, keyed by channel * 128 + key.
        var held: [Int: [Int]] = [:]
        /// Released while the pedal was down, by channel.
        var sustained: [Int: [Int]] = [:]

        func variableLength() -> Int? {
            var value = 0
            for _ in 0..<4 {
                guard i < end else { return nil }
                let byte = bytes[i]
                i += 1
                value = value << 7 | Int(byte & 0x7F)
                if byte & 0x80 == 0 { return value }
            }
            return nil
        }

        reading: while let delta = variableLength(), i < end {
            tick += delta
            var event = status
            if bytes[i] & 0x80 != 0 { event = bytes[i]; i += 1 }

            switch event {
            case 0xFF:
                guard i < end else { break reading }
                let kind = bytes[i]
                i += 1
                guard let count = variableLength(), i + count <= end else { break reading }
                let body = bytes[i..<i + count]
                i += count
                if kind == 0x2F { break reading }
                if kind == 0x51, count == 3 {
                    let tempo = body.reduce(0) { $0 << 8 | Int($1) }
                    if tempo > 0 { tempos.append((tick, Double(tempo))) }
                } else if kind == 0x03, trackNames[track] == nil {
                    // Instrument names are fixed 32-byte fields, so keep ASCII.
                    let name = String(decoding: body.filter { (0x20...0x7E).contains($0) }, as: UTF8.self)
                        .trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty { trackNames[track] = name }
                }
            case 0xF0, 0xF7:
                guard let count = variableLength(), i + count <= end else { break reading }
                i += count
            case 0x80...0xEF:
                status = event
                let channel = Int(event & 0x0F)
                let size = (0xC0...0xDF).contains(event) ? 1 : 2
                guard i + size <= end else { break reading }
                let first = Int(bytes[i] & 0x7F)
                let second = size == 2 ? Int(bytes[i + 1] & 0x7F) : 0
                i += size

                switch event & 0xF0 {
                case 0x90 where second > 0:
                    held[channel * 128 + first, default: []].append(notes.count)
                    notes.append(MIDINote(
                        part: MIDIPart(track: track, channel: UInt8(channel)), key: first,
                        program: program[channel], level: Float(second) / 127 * volume[channel] / 127,
                        startTick: tick, endTick: -1))
                case 0x80, 0x90:
                    let slot = channel * 128 + first
                    guard let note = held[slot]?.first else { break }
                    held[slot]!.removeFirst()
                    if pedal[channel] { sustained[channel, default: []].append(note) } else { notes[note].endTick = tick }
                case 0xB0 where first == 7:
                    volume[channel] = Float(second)
                case 0xB0 where first == 64:
                    pedal[channel] = second >= 64
                    if !pedal[channel] {
                        for note in sustained.removeValue(forKey: channel) ?? [] { notes[note].endTick = tick }
                    }
                case 0xC0:
                    program[channel] = UInt8(first)
                default: break
                }
            default:
                break reading   // data byte with no status to apply it to
            }
        }
        for note in held.values.joined() { notes[note].endTick = tick }
        for note in sustained.values.joined() { notes[note].endTick = tick }
    }
}

// MARK: - Timing

private struct TimedNote {
    let source: MIDINote
    let start: Double
    let end: Double
}

/// Converts ticks to beats at one fixed tempo. The sequencer has no tempo
/// changes inside a song, so sections at another tempo are stretched to keep
/// their real-time length.
private struct BeatClock {
    let bpm: Double
    private var segments: [(tick: Int, beat: Double, beatsPerTick: Double)] = []

    init(file: MIDIFile) {
        var changes: [(tick: Int, microsecondsPerBeat: Double)] = [(0, 500_000)]
        for tempo in file.tempos {
            if changes.last!.tick == tempo.tick { changes.removeLast() }
            changes.append(tempo)
        }
        // The song tempo is the one in force for the most ticks.
        let lastTick = file.notes.reduce(0) { max($0, $1.endTick) }
        var ticksAtTempo: [Double: Int] = [:]
        for (i, change) in changes.enumerated() {
            let next = i + 1 < changes.count ? changes[i + 1].tick : lastTick
            ticksAtTempo[change.microsecondsPerBeat, default: 0] += max(0, min(next, lastTick) - change.tick)
        }
        let main = changes.map(\.microsecondsPerBeat).max { ticksAtTempo[$0]! < ticksAtTempo[$1]! }!

        // Bring extreme tempos into the 32...255 range the transport accepts.
        var tempo = 60_000_000 / main
        var scale = 1.0
        while tempo > 255 { tempo /= 2; scale /= 2 }
        while tempo < 32 { tempo *= 2; scale *= 2 }
        bpm = tempo.rounded()

        var beat = 0.0
        for (i, change) in changes.enumerated() {
            if i > 0 { beat += Double(change.tick - changes[i - 1].tick) * segments[i - 1].beatsPerTick }
            segments.append((change.tick, beat, change.microsecondsPerBeat / main * scale / file.ticksPerBeat))
        }
    }

    func beat(atTick tick: Int) -> Double {
        var low = 0, high = segments.count
        while high - low > 1 {
            let middle = (low + high) / 2
            if segments[middle].tick <= tick { low = middle } else { high = middle }
        }
        let segment = segments[low]
        return segment.beat + Double(tick - segment.tick) * segment.beatsPerTick
    }
}

/// Rows per beat. Every option has 24 sequencer ticks per beat, which is what
/// makes the transport tempo a true BPM.
private struct Grid {
    static let maxRows = 64 * MADParser.kMaxStoredPatterns
    let rowsPerBeat: Int
    var ticksPerRow: Int { 24 / rowsPerBeat }

    func row(_ beat: Double) -> Int? {
        let row = (beat * Double(rowsPerBeat)).rounded()
        return row < Double(Self.maxRows) ? Int(row) : nil
    }

    /// Sixteenth notes by default. Finer grids (12 also covers triplets) are
    /// used only when they place notes clearly better and the song still fits.
    static func best(for notes: [TimedNote]) -> Grid {
        let end = notes.reduce(0) { max($0, $1.end) }
        func averageError(_ rowsPerBeat: Int) -> Double {
            notes.reduce(0) { sum, note in
                let position = note.start * Double(rowsPerBeat)
                return sum + abs(position - position.rounded()) / Double(rowsPerBeat)
            } / Double(notes.count)
        }
        var best = Grid(rowsPerBeat: 4)
        for candidate in [8, 12] where end * Double(candidate) < Double(maxRows) {
            if averageError(candidate) < averageError(best.rowsPerBeat) * 0.7 - 0.001 { best = Grid(rowsPerBeat: candidate) }
        }
        return best
    }
}

// MARK: - Sounds

/// Builds the instruments a file needs. Each uses one region at root note 60
/// with a content rate, because that is what a .mad file can store.
private struct SoundSet {
    struct Sound {
        let instrument: UInt8
        let frequency: Float
        let isOneShot: Bool
    }

    private enum Drum: CaseIterable {
        case kick, snare, hat, cymbal, tom

        init(key: Int) {
            switch key {
            case 35, 36:             self = .kick
            case 37...40:            self = .snare
            case 42, 44, 46, 54, 69, 70: self = .hat
            case 49, 51, 52, 53, 55, 57, 59: self = .cymbal
            default:                 self = .tom
            }
        }

        var name: String {
            switch self {
            case .kick: return "Kick"
            case .snare: return "Snare"
            case .hat: return "Hi-Hat"
            case .cymbal: return "Cymbal"
            case .tom: return "Tom / Perc"
            }
        }
    }

    private static let rootFrequency = 261.6256   // MIDI note 60
    private static let drumRate = 44_100.0
    private static let cycle = 256

    private let bank: UnifiedSampleBank
    private var nextOffset = 0
    private var partInstruments: [MIDIPart: UInt8] = [:]
    private var drumInstruments: [Drum: UInt8] = [:]
    private(set) var instruments: [Int: Instrument] = [:]

    init(bank: UnifiedSampleBank) { self.bank = bank }

    mutating func sound(for note: MIDINote, trackName: String?) -> Sound {
        if note.part.channel == 9 {
            let drum = Drum(key: note.key)
            let instrument = drumInstruments[drum] ?? add(drum.name, region: drumRegion(drum))
            drumInstruments[drum] = instrument
            // Toms keep their pitch order; other drums always play as recorded.
            let key = drum == .tom ? max(48, min(72, note.key + 12)) : 60
            return Sound(instrument: instrument, frequency: Self.frequency(key), isOneShot: true)
        }
        let instrument = partInstruments[note.part]
            ?? add(trackName ?? "MIDI Channel \(note.part.channel + 1)", region: toneRegion(program: note.program))
        partInstruments[note.part] = instrument
        return Sound(instrument: instrument, frequency: Self.frequency(note.key), isOneShot: false)
    }

    private static func frequency(_ key: Int) -> Float { Float(440 * pow(2, Double(key - 69) / 12)) }

    private mutating func add(_ name: String, region: SampleRegion) -> UInt8 {
        // Past 255 parts the last instrument is shared.
        let id = min(255, instruments.count + 1)
        if instruments[id] == nil {
            var instrument = Instrument()
            instrument.setName(name)
            instrument.addRegion(region)
            instruments[id] = instrument
        }
        return UInt8(id)
    }

    private mutating func store(_ samples: [Float], rate: Double) -> SampleRegion {
        let offset = nextOffset
        bank.overwriteRegion(offset: offset, data: samples)
        nextOffset += samples.count
        return SampleRegion(offset: offset, length: samples.count, naturalRateHz: Float(rate))
    }

    /// One looped cycle, so a note holds until its note-off.
    private mutating func toneRegion(program: UInt8) -> SampleRegion {
        let harmonics: [Float]
        switch program {
        case 16...23: harmonics = [1, 0.6, 0.4, 0.3, 0, 0.2]               // organ
        case 32...39: harmonics = [1, 0.6, 0.35, 0.2, 0.1]                 // bass
        case 40...55: harmonics = [1, 0.5, 0.33, 0.25, 0.2, 0.16, 0.14]    // strings, voices
        case 56...71: harmonics = [1, 0.7, 0.5, 0.35, 0.25, 0.15]          // brass, reeds
        case 80:      harmonics = [1, 0, 0.33, 0, 0.2, 0, 0.14]            // square lead
        case 81...87: harmonics = [1, 0.5, 0.33, 0.25, 0.2, 0.16, 0.14]    // other leads
        default:      harmonics = [1, 0.35, 0.15, 0.08]
        }
        let scale = 0.3 / harmonics.reduce(0, +)
        let samples = (0..<Self.cycle).map { i -> Float in
            let phase = 2 * Float.pi * Float(i) / Float(Self.cycle)
            return scale * harmonics.enumerated().reduce(0) { $0 + $1.element * sinf(phase * Float($1.offset + 1)) }
        }
        var region = store(samples, rate: Self.rootFrequency * Double(Self.cycle))
        region.loopType = .classic
        region.loopLength = samples.count
        return region
    }

    private mutating func drumRegion(_ drum: Drum) -> SampleRegion {
        let seconds: Double, tone: Float, startHz: Double, endHz: Double, level: Float
        switch drum {
        case .kick:   (seconds, tone, startHz, endHz, level) = (0.30, 1.00, 130, 45, 0.8)
        case .snare:  (seconds, tone, startHz, endHz, level) = (0.20, 0.35, 210, 170, 0.5)
        case .hat:    (seconds, tone, startHz, endHz, level) = (0.06, 0, 0, 0, 0.2)
        case .cymbal: (seconds, tone, startHz, endHz, level) = (0.90, 0, 0, 0, 0.2)
        case .tom:    (seconds, tone, startHz, endHz, level) = (0.25, 0.90, 190, 120, 0.5)
        }
        let count = Int(seconds * Self.drumRate)
        var seed: UInt32 = 0x2545_F491   // fixed, so every import sounds the same
        var phase = 0.0
        var previous: Float = 0
        let samples = (0..<count).map { i -> Float in
            let progress = Double(i) / Double(count)
            phase += 2 * .pi * (endHz + (startHz - endHz) * exp(-8 * progress)) / Self.drumRate
            seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
            let white = Float(seed) / Float(UInt32.max) * 2 - 1
            let bright = (white - previous) / 2   // high-passed, for cymbals
            previous = white
            let noise = drum == .hat || drum == .cymbal ? bright : white
            let fade = Float(exp(-5 * progress) * (1 - progress))
            return level * fade * (tone * Float(sin(phase)) + (1 - tone) * noise)
        }
        return store(samples, rate: Self.drumRate)
    }
}
