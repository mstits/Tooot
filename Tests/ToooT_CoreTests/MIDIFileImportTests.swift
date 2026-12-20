/*
 *  PROJECT ToooT (Tests)
 *  Standard MIDI File import.
 */

import XCTest
@testable import ToooT_Core
@testable import ToooT_IO

final class MIDIFileImportTests: XCTestCase {

    func testNotesTempoOrderAndLengths() throws {
        // 132 BPM, C4 for one beat, then E4 in the fifth bar (second pattern).
        let song = try load([[
            0x00, 0xFF, 0x51, 0x03] + tempo(132) + [
            0x00, 0x90, 60, 127,
            0x60, 0x80, 60, 0,
            0x8B, 0x20, 0x90, 64, 127,   // 1440 ticks later: beat 16
            0x60, 64, 0,                 // running status, velocity 0 ends it
        ]])
        XCTAssertEqual(song.document.bpm, 132)
        XCTAssertEqual(song.document.ticksPerRow, 6)
        XCTAssertEqual(song.document.orderList, [0, 1])
        XCTAssertEqual(song.document.songLength, 2)
        XCTAssertEqual(song.noteCount, 2)
        XCTAssertEqual(song.droppedNotes, 0)
        XCTAssertEqual(song.events, [
            Event(0, 0, .noteOn, 261.6), Event(4, 0, .noteOff, 0),
            Event(64, 0, .noteOn, 329.6), Event(68, 0, .noteOff, 0),
        ])
    }

    func testChordsUseSeparateChannelsAndPartsSeparateInstruments() throws {
        let song = try load([
            [0x00, 0x90, 60, 100, 0x00, 0x90, 64, 100, 0x60, 0x80, 60, 0, 0x00, 0x80, 64, 0],
            [0x00, 0x91, 48, 100, 0x60, 0x81, 48, 0],
        ])
        let starts = song.events.filter { $0.type == .noteOn }
        XCTAssertEqual(Set(starts.map(\.channel)), [0, 1, 2])
        XCTAssertEqual(song.document.instruments.count, 2)
    }

    func testTempoChangeKeepsRealTime() throws {
        // Four beats at 120, then notes one beat apart at 60 BPM. The song runs
        // at one tempo, so those beats must be twice as many rows apart.
        let song = try load([[
            0x00, 0xFF, 0x51, 0x03] + tempo(120) + [
            0x00, 0x90, 60, 100, 0x30, 0x80, 60, 0,
            0x82, 0x50, 0xFF, 0x51, 0x03] + tempo(60) + [
            0x00, 0x90, 60, 100, 0x30, 0x80, 60, 0,
            0x30, 0x90, 60, 100, 0x30, 0x80, 60, 0,
        ]])
        XCTAssertEqual(song.document.bpm, 120)
        XCTAssertEqual(song.events.filter { $0.type == .noteOn }.map(\.row), [0, 16, 24])
    }

    func testSustainPedalHoldsNotes() throws {
        let song = try load([[
            0x00, 0xB0, 64, 127, 0x00, 0x90, 60, 100, 0x18, 0x80, 60, 0,
            0x81, 0x28, 0xB0, 64, 0,     // pedal up at beat 2
        ]])
        XCTAssertEqual(song.events.map(\.row), [0, 8])
    }

    func testTripletsGetAGridThatFitsThem() throws {
        let song = try load([[
            0x00, 0x90, 60, 100, 0x10, 0x80, 60, 0,
            0x10, 0x90, 62, 100, 0x10, 0x80, 62, 0,
            0x10, 0x90, 64, 100, 0x10, 0x80, 64, 0,
        ]])
        XCTAssertEqual(song.document.ticksPerRow, 2)
        XCTAssertEqual(song.events.filter { $0.type == .noteOn }.map(\.row), [0, 4, 8])
    }

    func testDrumsPlayOneShotsWithoutNoteOffs() throws {
        let song = try load([[
            0x00, 0x99, 36, 100, 0x18, 0x89, 36, 0, 0x00, 0x99, 42, 100, 0x18, 0x89, 42, 0,
        ]])
        XCTAssertEqual(song.events.map(\.type), [.noteOn, .noteOn])
        XCTAssertEqual(Set(song.document.instruments.values.map(\.nameString)), ["Kick", "Hi-Hat"])
    }

    func testNotesPastTheLastPatternAreCounted() throws {
        let song = try load([[
            0x00, 0x90, 60, 100, 0x60, 0x80, 60, 0,
            0x8A, 0xFC, 0x00, 0x90, 60, 100, 0x60, 0x80, 60, 0,   // far past bar 400
        ]])
        XCTAssertEqual(song.noteCount, 1)
        XCTAssertEqual(song.droppedNotes, 1)
    }

    func testDamagedFilesNeverCrash() throws {
        XCTAssertThrowsError(try load(data: Data("not midi at all".utf8)))
        let good = file([[0x00, 0xFF, 0x51, 0x03] + tempo(100) + [0x00, 0x90, 60, 100, 0x60, 0x80, 60, 0, 0x00, 0xFF, 0x2F, 0x00]])
        for length in 0..<good.count { _ = try? load(data: good.prefix(length)) }
        for index in 0..<good.count {
            for value: UInt8 in [0x00, 0x7F, 0x80, 0xF0, 0xFF] {
                var bad = good
                bad[index] = value
                _ = try? load(data: bad)
            }
        }
    }

    func testImportSurvivesSaveAndReload() throws {
        let bank = UnifiedSampleBank(capacity: 1 << 20)
        let data = file([[0x00, 0xFF, 0x51, 0x03] + tempo(132) + [0x00, 0x90, 61, 100, 0x60, 0x80, 61, 0]])
        let document = try MIDIFileImporter().load(data: data, sampleBank: bank).document
        defer { document.events.deallocate() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("midi-\(UUID()).mad")
        defer { try? FileManager.default.removeItem(at: url) }
        try MADWriter().write(events: document.events, eventCount: kMaxChannels * 64, instruments: document.instruments,
                              orderList: document.orderList, songLength: document.songLength, sampleBank: bank,
                              bpm: document.bpm, ticksPerRow: document.ticksPerRow, to: url)
        let reloaded = try MADParser(sourceURL: url).parseDocument(sampleBank: UnifiedSampleBank(capacity: 1 << 20))
        defer { reloaded.events.deallocate() }
        XCTAssertEqual(reloaded.bpm, 132)
        XCTAssertEqual(reloaded.events[0].value1, document.events[0].value1, accuracy: 0.2)
        XCTAssertEqual(reloaded.events[4 * kMaxChannels].type, .noteOff)
        let before = try XCTUnwrap(document.instruments[1]).regions.0
        let after = try XCTUnwrap(reloaded.instruments[1]).regions.0
        XCTAssertEqual(after.naturalRateHz, before.naturalRateHz)
        XCTAssertEqual(after.loopLength, before.loopLength)
    }

    /// A4 for one beat at 120 BPM must sound at 440 Hz for half a second.
    func testRenderedPitchAndLength() throws {
        let bank = UnifiedSampleBank(capacity: 1 << 20)
        let data = file([[0x00, 0x90, 69, 127, 0x60, 0x80, 69, 0]])
        let document = try MIDIFileImporter().load(data: data, sampleBank: bank).document
        defer { document.events.deallocate() }
        let audio = OfflineSong.render(document, bank: bank, seconds: 1)
        let tone = Array(audio[4_410..<17_640])
        let crossings = zip(tone, tone.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        XCTAssertEqual(Double(crossings) / 0.3, 440, accuracy: 5)
        XCTAssertGreaterThan(tone.map(abs).max()!, 0.02)
        XCTAssertLessThan(audio[24_000...].map(abs).max()!, 0.001, "note must stop after one beat")
    }

    // MARK: - Helpers

    struct Event: Equatable {
        let row: Int, channel: Int, type: TrackerEventType, hz: Float
        init(_ row: Int, _ channel: Int, _ type: TrackerEventType, _ hz: Float) {
            self.row = row; self.channel = channel; self.type = type; self.hz = (hz * 10).rounded() / 10
        }
    }

    struct Song {
        let document: MADDocument, noteCount: Int, droppedNotes: Int, events: [Event]
    }

    private func tempo(_ bpm: Double) -> [UInt8] {
        let value = Int((60_000_000 / bpm).rounded())
        return [UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }

    /// Format 1 file at 96 ticks per beat.
    private func file(_ tracks: [[UInt8]]) -> Data {
        var data = Data("MThd".utf8) + [0, 0, 0, 6, 0, 1, 0, UInt8(tracks.count), 0, 96]
        for track in tracks {
            data += Data("MTrk".utf8) + [0, 0, UInt8(track.count >> 8), UInt8(track.count & 0xFF)] + track
        }
        return data
    }

    private func load(_ tracks: [[UInt8]]) throws -> Song { try load(data: file(tracks)) }

    private func load(data: Data) throws -> Song {
        let result = try MIDIFileImporter().load(data: data, sampleBank: UnifiedSampleBank(capacity: 1 << 18))
        defer { result.document.events.deallocate() }
        var events: [Event] = []
        for row in 0..<(result.document.songLength * 64) {
            for channel in 0..<kMaxChannels {
                let event = result.document.events[row * kMaxChannels + channel]
                if event.type != .empty { events.append(Event(row, channel, event.type, event.value1)) }
            }
        }
        return Song(document: result.document, noteCount: result.noteCount, droppedNotes: result.droppedNotes, events: events)
    }
}

/// Renders a loaded song offline and returns the left channel at 44.1 kHz.
enum OfflineSong {
    static func render(_ document: MADDocument, bank: UnifiedSampleBank, seconds: Int) -> [Float] {
        let instruments = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
        instruments.initialize(repeating: Instrument(), count: 256)
        let flags = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
        flags.initialize(repeating: 0, count: 256)
        let state = UnsafeMutablePointer<EngineSharedState>.allocate(capacity: 1)
        state.initialize(to: EngineSharedState())
        defer { instruments.deallocate(); flags.deallocate(); state.deallocate() }
        for (id, instrument) in document.instruments { instruments[id] = instrument }
        state.pointee.isPlaying = 1
        state.pointee.bpm = Int32(document.bpm ?? 125)
        state.pointee.ticksPerRow = Int32(document.ticksPerRow ?? 6)
        state.pointee.masterVolume = 0.8

        let snapshot = SongSnapshot(events: document.events, instruments: instruments,
                                    orderList: document.orderList, songLength: document.songLength,
                                    volEnv: flags, panEnv: flags, pitchEnv: flags)
        let node = AudioRenderNode(resources: RenderResources(maxFrames: 4096), statePtr: state,
                                   bank: bank, eventBuffer: AtomicRingBuffer<TrackerEvent>(capacity: 16))
        let frames = 44_100 * seconds
        var left = [Float](repeating: 0, count: frames)
        var right = left
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                _ = node.renderOffline(frames: frames, snap: snapshot, state: state,
                                       bufferL: l.baseAddress!, bufferR: r.baseAddress!)
            }
        }
        return left
    }
}
