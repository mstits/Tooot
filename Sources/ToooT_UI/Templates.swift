/*
 *  PROJECT ToooT (ToooT_UI)
 *  Starter project templates.
 *
 *  Templates are generated programmatically — not shipped as binary .mad blobs —
 *  so they stay in sync with the schema and diff-readable in git. On first app
 *  launch (or on demand) TemplateManager writes the built-ins to
 *  `~/Library/Application Support/ToooT/templates/<slug>.mad` using MADWriter;
 *  users can add their own by saving any open project there.
 */

import Foundation
import ToooT_Core
import ToooT_IO

public struct TemplateManifest: Identifiable, Sendable {
    public var id: String { slug }
    public let slug:        String   // filename-safe
    public let title:       String
    public let description: String
    public let bpm:         Int
    public let ticksPerRow: Int
    public let numChannels: Int
    /// Builder — populates a fresh TrackerEvent slab of size (kMaxChannels * 64 * 100).
    /// Called on a background task; must not touch UI state.
    public let builder: @Sendable (UnsafeMutablePointer<TrackerEvent>) -> Void
    /// Optional instrument builder — synthesizes each referenced instrument's
    /// sample into `bank` (regions must point at the offsets it wrote) and
    /// returns them keyed by instrument number (1-based, no gaps — MADWriter
    /// serializes 1…maxKey in order). `nil` / empty result falls back to the
    /// generic "Default" tone so no template can ship a silent instrument.
    public var instrumentBuilder: (@Sendable (UnifiedSampleBank) -> [Int: Instrument])? = nil
}

public enum TemplateManager {

    /// Public application-support directory for user templates + auto-extracted built-ins.
    public static func templateDirectory() -> URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                     in: .userDomainMask).first else { return nil }
        let dir = support.appendingPathComponent("ToooT/templates", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Built-in starter templates.
    public static let builtIns: [TemplateManifest] = [
        .blank,
        .drumStarter,
        .ambientPad,
        .technoBasic
    ]

    /// Filename version for the built-in templates. Bumped whenever built-in
    /// content changes in a way files materialized by an older build can't
    /// pick up: `materializeBuiltInsIfMissing` skips files that already exist,
    /// so installs that materialized a template under a broken writer (the old
    /// one wrote instruments with zero-length sample regions — a SILENT
    /// template) would keep that broken file forever. The version suffix makes
    /// the replacement a different filename (`<slug>-v<N>.mad`), so the fresh
    /// write always happens and the stale legacy file is retired.
    /// v4: templates written before the writer embedded the manifest's
    /// bpm/ticksPerRow load at default tempo (no transport key in the TOOO
    /// trailer) — the suffix re-materializes them with transport metadata.
    private static let builtInFileVersion = 4

    /// On-disk filename for a built-in template, version-tagged.
    public static func builtInFilename(for slug: String) -> String {
        "\(slug)-v\(builtInFileVersion).mad"
    }

    /// Writes every built-in to disk if its versioned .mad file is missing.
    /// Safe to call on every launch. User-saved templates (any filename that
    /// isn't a built-in's) are never written or removed here.
    public static func materializeBuiltInsIfMissing() {
        guard let dir = templateDirectory() else { return }
        for t in builtIns {
            let url = dir.appendingPathComponent(builtInFilename(for: t.slug))
            if FileManager.default.fileExists(atPath: url.path) { continue }
            write(t, to: url)
        }
        retireLegacyBuiltInFiles(in: dir)
    }

    /// Removes materialized built-ins written by older filename versions — the
    /// unsuffixed `<slug>.mad` from before the version suffix existed, and any
    /// `<slug>-v<N>.mad` with N below the current version. They were produced
    /// by older writers (zero-length silent instruments pre-v3, no transport
    /// metadata pre-v4); the current content lives at
    /// `<slug>-v<builtInFileVersion>.mad` (written above). ONLY built-in slugs
    /// carrying older version tags are removed — anything else in the directory
    /// is a user-saved template and untouched. A stale file is only removed
    /// once the current version exists on disk, so a failed write can never
    /// leave the user with neither.
    private static func retireLegacyBuiltInFiles(in dir: URL) {
        for t in builtIns {
            let versioned = dir.appendingPathComponent(builtInFilename(for: t.slug))
            guard FileManager.default.fileExists(atPath: versioned.path) else { continue }
            let legacy = dir.appendingPathComponent("\(t.slug).mad")
            try? FileManager.default.removeItem(at: legacy)
            for v in 3..<builtInFileVersion {
                try? FileManager.default.removeItem(
                    at: dir.appendingPathComponent("\(t.slug)-v\(v).mad"))
            }
        }
    }

    /// Writes a template out as a MAD file, synthesizing its instruments'
    /// sample data into a scratch bank first. A template whose regions have
    /// zero length is a SILENT template — SynthVoice.trigger sets
    /// `active = length > 0` — so every referenced instrument must carry real,
    /// non-zero sample data (see TemplateSynth for the engine playback model).
    public static func write(_ t: TemplateManifest, to url: URL) {
        let slabCount = kMaxChannels * 64 * 100
        let slab = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: slabCount)
        slab.initialize(repeating: .empty, count: slabCount)
        defer { slab.deallocate() }

        t.builder(slab)

        // Scratch bank for the built-in synth content. The built-ins need a few
        // thousand frames; 64K floats (256 KB) keeps the write cheap and the
        // bank is released as soon as the file is serialized. MADWriter reads
        // the PCM straight out of this bank at each region's offset, so every
        // offset+length the builders return must land inside `capacity`.
        let bank = UnifiedSampleBank(capacity: 1 << 16)
        var instruments = t.instrumentBuilder?(bank) ?? [:]
        if instruments.isEmpty {
            // Seed instrument 1 with a usable default so a fresh template isn't
            // silent the moment the user enters a note.
            instruments = TemplateSynth.defaultTone(bank)
        }

        try? MADWriter().write(
            events: slab, eventCount: slabCount,
            instruments: instruments,
            orderList: [0],
            songLength: 1,
            sampleBank: bank,
            songTitle: t.title,
            pluginStates: [:],
            bpm: Double(t.bpm),
            ticksPerRow: t.ticksPerRow,
            to: url
        )
    }

    /// Lists every template in the directory (both built-ins and user-saved).
    public static func listAll() -> [URL] {
        guard let dir = templateDirectory(),
              let files = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.nameKey])
        else { return [] }
        return files.filter { $0.pathExtension.lowercased() == "mad" }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

// MARK: - Built-in instrument synthesis

/// Sample synthesis for the built-in templates.
///
/// Engine playback model (SynthVoice.process, pinned by AudioEngineTests):
/// `step = event.frequency / sampleRate` — the stored sample is consumed at
/// `value1` stored-samples per second, so a stored waveform whose period is
/// `P` stored samples sounds at `value1 / P` Hz. All builders therefore store
/// PERIOD-2 waveforms (alternating ±sign): every template instrument plays
/// exactly one octave below its notated pitch — uniformly across instruments,
/// so intervals and chords stay in tune. `P = 1` (perfect tuning) is not
/// representable as PCM, and any larger period would detune differently per
/// instrument; period 2 is the closest valid choice.
///
/// Stored length → audible duration is `length / value1` seconds, so each
/// builder sizes its regions against the frequencies its events use.
///
/// These regions deliberately carry NO `SampleRegion.naturalRateHz` (V4-4
/// reconciliation): the period-2 tuning above is defined entirely by the
/// legacy raw-step read (`step = value1 / sampleRate`), so wiring a content
/// rate would route dispatch through the note/rootNote transpose and
/// re-pitch every template instrument. Only true-rate PCM — file imports,
/// generated tones/harmonics, recordings, freezes — carries the field.
public enum TemplateSynth {

    /// Generic sustained tone for the blank template (and any manifest without
    /// an instrument builder). ~4.7 s at the piano-roll default C4 (440 Hz).
    public static func defaultTone(_ bank: UnifiedSampleBank) -> [Int: Instrument] {
        [1: makeInstrument("Default", bank: bank, offset: 0, length: 2048,
                           decayFrom: 0.75)]
    }

    /// Writes `length` frames of a period-2 waveform into `bank` at `offset`.
    /// Amplitude holds at `level` until `decayFrom` (fraction of length), then
    /// fades linearly to zero so notes end cleanly without a click.
    /// - Returns: the region covering the freshly written frames.
    @discardableResult
    public static func writeWave(bank: UnifiedSampleBank, offset: Int, length: Int,
                                 decayFrom: Float = 0.0, level: Float = 0.8) -> SampleRegion {
        var data = [Float](repeating: 0, count: length)
        let decayStart = Int(Float(length) * decayFrom)
        for i in 0..<length {
            let sign: Float = (i & 1) == 0 ? 1 : -1
            let env: Float = i < decayStart ? 1.0
                : max(0, Float(length - i) / Float(max(1, length - decayStart)))
            data[i] = sign * level * env
        }
        bank.overwriteRegion(offset: offset, data: data)
        return SampleRegion(offset: offset, length: length)
    }

    /// Writes a decaying percussive burst: a period-2 body blended with
    /// deterministic white noise (`toneMix` 0…1) and a linear decay over the
    /// last `decayFrom` fraction. Deterministic LCG keeps template output
    /// byte-stable across runs.
    @discardableResult
    public static func writeDrum(bank: UnifiedSampleBank, offset: Int, length: Int,
                                 toneMix: Float, level: Float = 0.85) -> SampleRegion {
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        var data = [Float](repeating: 0, count: length)
        let decayStart = length / 4
        for i in 0..<length {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let noise = Float(Double(seed >> 11) / Double(UInt64(1) << 53)) * 2.0 - 1.0
            let tone: Float = (i & 1) == 0 ? 1 : -1
            let env: Float = i < decayStart ? 1.0
                : max(0, Float(length - i) / Float(length - decayStart))
            data[i] = (tone * toneMix + noise * (1.0 - toneMix)) * level * env
        }
        bank.overwriteRegion(offset: offset, data: data)
        return SampleRegion(offset: offset, length: length)
    }

    /// Convenience: named instrument with a single region covering the frames
    /// just written at `offset`.
    public static func makeInstrument(_ name: String, bank: UnifiedSampleBank,
                                      offset: Int, length: Int,
                                      decayFrom: Float = 0.0, level: Float = 0.8) -> Instrument {
        var inst = Instrument()
        inst.setName(name)
        inst.addRegion(writeWave(bank: bank, offset: offset, length: length,
                                 decayFrom: decayFrom, level: level))
        return inst
    }
}

// MARK: - Built-in builders

public extension TemplateManifest {

    /// Empty tracker — 8 channels, 125 BPM, one blank pattern.
    static let blank = TemplateManifest(
        slug:        "blank",
        title:       "Blank Project",
        description: "Empty 8-channel pattern — start from scratch.",
        bpm:         125,
        ticksPerRow: 6,
        numChannels: 8
    ) { _ in /* nothing to do */ }

    /// Four-on-the-floor kick, Euclidean hi-hat, offbeat snare.
    static let drumStarter = TemplateManifest(
        slug:        "drum-starter",
        title:       "Drum Starter",
        description: "Euclidean kit — 4×4 kick, offset hi-hat, snare on 2 & 4. 128 BPM.",
        bpm:         128,
        ticksPerRow: 6,
        numChannels: 8,
        instrumentBuilder: { bank in
            // Durations below assume the events' frequencies: kick 110 Hz →
            // 64 frames ≈ 0.6 s; hat 880 Hz → 128 frames ≈ 0.15 s; snare
            // 220 Hz → 96 frames ≈ 0.44 s.
            var insts: [Int: Instrument] = [:]
            var kick = Instrument(); kick.setName("Kick")
            kick.addRegion(TemplateSynth.writeWave(bank: bank, offset: 0, length: 64, decayFrom: 0.25, level: 0.9))
            var hat = Instrument(); hat.setName("Hi-Hat")
            hat.addRegion(TemplateSynth.writeDrum(bank: bank, offset: 64, length: 128, toneMix: 0.15))
            var snare = Instrument(); snare.setName("Snare")
            snare.addRegion(TemplateSynth.writeDrum(bank: bank, offset: 192, length: 96, toneMix: 0.5))
            insts[1] = kick; insts[2] = hat; insts[3] = snare
            return insts
        }
    ) { events in
        // Channel 0 = kick on rows 0, 16, 32, 48 (four on the floor).
        for row in stride(from: 0, to: 64, by: 16) {
            events[row * kMaxChannels + 0] = TrackerEvent(
                type: .noteOn, channel: 0, instrument: 1,
                value1: 110.0, value2: 0.9)
        }
        // Channel 1 = hi-hat, Euclidean (7 pulses / 16 steps) repeated.
        let hatPattern = EuclideanGenerator.generate(pulses: 7, steps: 16)
        for row in 0..<64 where hatPattern[row % 16] {
            events[row * kMaxChannels + 1] = TrackerEvent(
                type: .noteOn, channel: 1, instrument: 2,
                value1: 880.0, value2: 0.5)
        }
        // Channel 2 = snare on rows 16 and 48 (beats 2 and 4).
        for row in [16, 48] {
            events[row * kMaxChannels + 2] = TrackerEvent(
                type: .noteOn, channel: 2, instrument: 3,
                value1: 220.0, value2: 0.85)
        }
    }

    /// Two-note ambient pad — long sustain, slow tempo.
    static let ambientPad = TemplateManifest(
        slug:        "ambient-pad",
        title:       "Ambient Pad",
        description: "C–F drone, slow tempo, note holds across the whole pattern.",
        bpm:         78,
        ticksPerRow: 12,
        numChannels: 4,
        instrumentBuilder: { bank in
            // The pad sustains for the whole pattern and beyond: the region
            // loops over its full length, so the single row-0 note drones
            // indefinitely (the loop keeps the voice active forever; the
            // notated C3/F3 sound one octave lower — see TemplateSynth).
            var insts: [Int: Instrument] = [:]
            var pad = TemplateSynth.makeInstrument("Pad", bank: bank, offset: 0,
                                                   length: 2048, decayFrom: 1.0,
                                                   level: 0.7)
            pad.regions.0.loopType = .classic
            pad.regions.0.loopStart = 0
            pad.regions.0.loopLength = 2048
            insts[1] = pad
            return insts
        }
    ) { events in
        // Channel 0 = C3 (130.81 Hz) sustained.
        events[0 * kMaxChannels + 0] = TrackerEvent(
            type: .noteOn, channel: 0, instrument: 1,
            value1: 130.81, value2: 0.7)
        // Channel 1 = F3 (174.61 Hz) sustained.
        events[0 * kMaxChannels + 1] = TrackerEvent(
            type: .noteOn, channel: 1, instrument: 1,
            value1: 174.61, value2: 0.5)
    }

    /// Minimal techno — kick + open hat + bass.
    static let technoBasic = TemplateManifest(
        slug:        "techno-basic",
        title:       "Techno Basic",
        description: "Kick, off-beat open hat, bassline skeleton. 125 BPM.",
        bpm:         125,
        ticksPerRow: 6,
        numChannels: 8,
        instrumentBuilder: { bank in
            // Durations assume the events' frequencies: kick 65.41 Hz →
            // 128 frames ≈ 2.0 s; open hat 1760 Hz → 512 frames ≈ 0.29 s;
            // bass 49–131 Hz → 256 frames ≈ 2–5 s (retriggered every 4 rows).
            var insts: [Int: Instrument] = [:]
            var kick = Instrument(); kick.setName("Kick")
            kick.addRegion(TemplateSynth.writeWave(bank: bank, offset: 0, length: 128, decayFrom: 0.25, level: 0.9))
            var hat = Instrument(); hat.setName("Open Hat")
            hat.addRegion(TemplateSynth.writeDrum(bank: bank, offset: 128, length: 512, toneMix: 0.1))
            var bass = Instrument(); bass.setName("Bass")
            bass.addRegion(TemplateSynth.writeWave(bank: bank, offset: 640, length: 256, decayFrom: 0.5, level: 0.8))
            insts[1] = kick; insts[2] = hat; insts[3] = bass
            return insts
        }
    ) { events in
        for row in stride(from: 0, to: 64, by: 16) {
            // Kick
            events[row * kMaxChannels + 0] = TrackerEvent(
                type: .noteOn, channel: 0, instrument: 1,
                value1: 65.41, value2: 1.0) // C2
            // Offbeat open hat (+ 8 rows)
            events[(row + 8) * kMaxChannels + 1] = TrackerEvent(
                type: .noteOn, channel: 1, instrument: 2,
                value1: 1760.0, value2: 0.55)
        }
        // Bassline: C2 on rows 0, 4, C2 oct-up on 8, G1 on 12.
        let bassPattern: [(row: Int, freq: Float)] = [
            (0, 65.41), (4, 65.41), (8, 130.81), (12, 49.0),
            (16, 65.41), (20, 65.41), (24, 130.81), (28, 49.0),
            (32, 65.41), (36, 65.41), (40, 130.81), (44, 49.0),
            (48, 65.41), (52, 65.41), (56, 130.81), (60, 49.0)
        ]
        for item in bassPattern {
            events[item.row * kMaxChannels + 2] = TrackerEvent(
                type: .noteOn, channel: 2, instrument: 3,
                value1: item.freq, value2: 0.8)
        }
    }
}
