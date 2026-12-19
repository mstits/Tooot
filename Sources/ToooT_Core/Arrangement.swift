/*
 *  PROJECT ToooT (ToooT_Core)
 *  Linear arrangement model — the "horizontal timeline of clips on tracks" paradigm.
 *
 *  This is the model layer for roadmap item #2. The tracker pattern grid ships
 *  today and remains the primary composition surface; the arrangement view lets
 *  users lay out pattern-blocks, audio clips, and MIDI regions along a linear
 *  timeline (Pro Tools / Logic / Reaper paradigm).
 *
 *  This file is deliberately model-only — no UI, no render integration yet.
 *  Those come in follow-up pushes. What ships here:
 *    • Arrangement + Track + Clip data structures
 *    • Codable serialization (for .mad TOOO chunk)
 *    • Time math helpers (beats ↔ samples ↔ bars/beats/ticks)
 *    • `clipsActive(atBeat:)` query so a future render path can pull active clips
 */

import Foundation

// MARK: - Time

/// One beat at a given BPM. Used everywhere in the arrangement as the canonical time unit.
public struct Beats: Codable, Sendable, Hashable {
    public var value: Double
    public init(_ v: Double) { self.value = v }
    public static let zero = Beats(0)

    public func asSamples(bpm: Int, sampleRate: Double) -> Int {
        Int(value * 60.0 / Double(max(1, bpm)) * sampleRate)
    }
    public static func fromSamples(_ n: Int, bpm: Int, sampleRate: Double) -> Beats {
        Beats(Double(n) / sampleRate * Double(max(1, bpm)) / 60.0)
    }

    public static func + (a: Beats, b: Beats) -> Beats { Beats(a.value + b.value) }
    public static func - (a: Beats, b: Beats) -> Beats { Beats(a.value - b.value) }
    public static func < (a: Beats, b: Beats) -> Bool { a.value < b.value }
    public static func > (a: Beats, b: Beats) -> Bool { a.value > b.value }
}

// MARK: - Clip

public enum ClipKind: String, Codable, Sendable {
    case pattern    // references a tracker pattern
    case audio      // PCM region in the UnifiedSampleBank
    case midi       // raw MIDI sequence
}

/// A single MIDI event embedded in a `.midi` clip. Beat offset is relative to the
/// clip's `start` — that way clips remain self-contained and survive moves on the
/// timeline without renumbering. The event's `note` is a standard MIDI note number
/// (60 = middle C) and `instrument` indexes into the song's instrument table, the
/// same way a pattern event's `instrument` byte does.
public struct ClipMIDIEvent: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case noteOn
        case noteOff
    }
    public var beatOffset: Double
    public var kind: Kind
    public var note: Int       // MIDI note number 0…127
    public var velocity: Int   // 0…127
    public var instrument: Int // bank index, 1…255

    public init(beatOffset: Double, kind: Kind, note: Int, velocity: Int, instrument: Int) {
        self.beatOffset = beatOffset
        self.kind = kind
        self.note = note
        self.velocity = velocity
        self.instrument = instrument
    }
}

/// A single clip on a track. Start is in beats, duration is in beats. Source is
/// kind-dependent — for .pattern a pattern index; for .audio a SampleRegion offset;
/// for .midi an index into an owned MIDI event array.
public struct Clip: Codable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var kind: ClipKind
    public var start: Beats
    public var duration: Beats

    /// For .pattern clips: pattern index. For .audio clips: bank offset (Float count).
    /// For .midi clips: unused (events live on `midiEvents`).
    public var sourceIndex: Int
    /// For .audio clips: length in source samples — lets us distinguish the clip's
    /// duration-in-timeline (which can be stretched / shortened via warp) from the
    /// underlying sample length.
    public var sourceLength: Int

    public var fadeInBeats:  Beats
    public var fadeOutBeats: Beats
    public var gainLinear:   Float
    /// Optional playback-rate multiplier applied to audio clips. 1.0 = no stretch.
    /// Time-stretch preserves pitch; use in conjunction with `OfflineDSP.timeStretch`
    /// when you want to bake the warp into the source.
    public var playbackRate: Double
    public var muted: Bool

    /// MIDI events for `.midi` clips. Beat offsets are relative to `start`.
    /// Empty for non-MIDI clip kinds.
    public var midiEvents: [ClipMIDIEvent]

    public init(kind: ClipKind, name: String = "",
                start: Beats, duration: Beats,
                sourceIndex: Int = 0, sourceLength: Int = 0,
                fadeInBeats: Beats = .zero, fadeOutBeats: Beats = .zero,
                gainLinear: Float = 1.0, playbackRate: Double = 1.0,
                muted: Bool = false,
                midiEvents: [ClipMIDIEvent] = []) {
        self.id = UUID()
        self.name = name; self.kind = kind
        self.start = start; self.duration = duration
        self.sourceIndex = sourceIndex; self.sourceLength = sourceLength
        self.fadeInBeats = fadeInBeats; self.fadeOutBeats = fadeOutBeats
        self.gainLinear = gainLinear; self.playbackRate = playbackRate
        self.muted = muted
        self.midiEvents = midiEvents
    }

    enum CodingKeys: String, CodingKey {
        case id, name, kind, start, duration
        case sourceIndex, sourceLength
        case fadeInBeats, fadeOutBeats, gainLinear, playbackRate, muted
        case midiEvents
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id           = try c.decode(UUID.self,    forKey: .id)
        self.name         = try c.decode(String.self,  forKey: .name)
        self.kind         = try c.decode(ClipKind.self, forKey: .kind)
        self.start        = try c.decode(Beats.self,   forKey: .start)
        self.duration     = try c.decode(Beats.self,   forKey: .duration)
        self.sourceIndex  = try c.decode(Int.self,     forKey: .sourceIndex)
        self.sourceLength = try c.decode(Int.self,     forKey: .sourceLength)
        self.fadeInBeats  = try c.decode(Beats.self,   forKey: .fadeInBeats)
        self.fadeOutBeats = try c.decode(Beats.self,   forKey: .fadeOutBeats)
        self.gainLinear   = try c.decode(Float.self,   forKey: .gainLinear)
        self.playbackRate = try c.decode(Double.self,  forKey: .playbackRate)
        self.muted        = try c.decode(Bool.self,    forKey: .muted)
        self.midiEvents   = try c.decodeIfPresent([ClipMIDIEvent].self, forKey: .midiEvents) ?? []
    }

    public var endBeat: Beats { Beats(start.value + duration.value) }

    public func contains(beat: Beats) -> Bool {
        !muted && beat.value >= start.value && beat.value < endBeat.value
    }

    /// Fade envelope at `beat` within the clip — linear in/out, 1.0 in the body.
    public func envelopeAmplitude(at beat: Beats) -> Float {
        guard contains(beat: beat) else { return 0 }
        let intoClip = beat.value - start.value
        let fromEnd  = endBeat.value - beat.value
        var gain = gainLinear
        if fadeInBeats.value > 0 && intoClip < fadeInBeats.value {
            gain *= Float(intoClip / fadeInBeats.value)
        }
        if fadeOutBeats.value > 0 && fromEnd < fadeOutBeats.value {
            gain *= Float(fromEnd / fadeOutBeats.value)
        }
        return gain
    }
}

// MARK: - Track

public struct Track: Codable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var channelIndex: Int   // maps to the existing ToooT channel grid
    public var clips: [Clip]
    public var muted: Bool
    public var soloed: Bool

    public init(name: String, channelIndex: Int) {
        self.id = UUID()
        self.name = name
        self.channelIndex = channelIndex
        self.clips = []
        self.muted = false
        self.soloed = false
    }

    public mutating func add(_ clip: Clip) {
        clips.append(clip)
        clips.sort { $0.start.value < $1.start.value }
    }

    public func clips(activeAt beat: Beats) -> [Clip] {
        guard !muted else { return [] }
        // Binary search could optimize; clips are rarely > 100 so linear is fine.
        return clips.filter { $0.contains(beat: beat) }
    }

    public var totalDuration: Beats {
        let end = clips.map { $0.endBeat.value }.max() ?? 0
        return Beats(end)
    }
}

// MARK: - Arrangement

public final class Arrangement: @unchecked Sendable, Codable {
    public var tracks: [Track]
    public var bpm: Int
    public var timeSignature: (numerator: Int, denominator: Int)
    public var loopStart: Beats?
    public var loopEnd:   Beats?

    enum CodingKeys: String, CodingKey {
        case tracks, bpm, tsNum, tsDen, loopStart, loopEnd
    }

    public init(bpm: Int = 125, tracks: [Track] = [],
                timeSignature: (Int, Int) = (4, 4)) {
        self.bpm = bpm
        self.tracks = tracks
        self.timeSignature = timeSignature
        self.loopStart = nil; self.loopEnd = nil
    }

    public required init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.tracks     = try c.decode([Track].self, forKey: .tracks)
        self.bpm        = try c.decode(Int.self,      forKey: .bpm)
        let tsN         = try c.decode(Int.self,      forKey: .tsNum)
        let tsD         = try c.decode(Int.self,      forKey: .tsDen)
        self.timeSignature = (tsN, tsD)
        self.loopStart  = try c.decodeIfPresent(Beats.self, forKey: .loopStart)
        self.loopEnd    = try c.decodeIfPresent(Beats.self, forKey: .loopEnd)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(tracks, forKey: .tracks)
        try c.encode(bpm,    forKey: .bpm)
        try c.encode(timeSignature.numerator,   forKey: .tsNum)
        try c.encode(timeSignature.denominator, forKey: .tsDen)
        try c.encodeIfPresent(loopStart, forKey: .loopStart)
        try c.encodeIfPresent(loopEnd,   forKey: .loopEnd)
    }

    // MARK: - Queries

    /// All (track, clip) pairs active at a given playhead beat, honoring solo logic.
    public func activeClips(atBeat beat: Beats) -> [(Track, Clip)] {
        let anySolo = tracks.contains { $0.soloed }
        var out: [(Track, Clip)] = []
        for track in tracks {
            if anySolo && !track.soloed { continue }
            for clip in track.clips(activeAt: beat) {
                out.append((track, clip))
            }
        }
        return out
    }

    public var totalDuration: Beats {
        Beats(tracks.map { $0.totalDuration.value }.max() ?? 0)
    }

    /// Render-path helper: at the given playhead `beat`, returns the
    /// (patternIndex, rowWithinPattern) tuple for the track whose
    /// `channelIndex` matches `ch` — if a pattern clip is active there.
    /// Returns `nil` when no clip is active for that channel, in which
    /// case the engine falls back to its order-list lookup.
    ///
    /// Tracker convention: 64 rows per pattern, 4 rows per beat → 16
    /// beats per pattern. The clip's `start.value` is the project beat
    /// at which the clip begins; `(beat - clip.start) * 4` gives the
    /// row offset within the clip's source pattern, modulo 64 so loops
    /// in long clips wrap.
    public func activePatternRow(forChannel ch: Int, atBeat beat: Double) -> (pattern: Int, row: Int)? {
        let anySolo = tracks.contains { $0.soloed }
        for track in tracks where track.channelIndex == ch {
            if anySolo && !track.soloed { continue }
            if track.muted { continue }
            for clip in track.clips where clip.kind == .pattern {
                guard !clip.muted else { continue }
                if beat >= clip.start.value && beat < clip.start.value + clip.duration.value {
                    let rowOffset = Int(((beat - clip.start.value) * 4.0).rounded(.down)) % 64
                    return (pattern: clip.sourceIndex, row: rowOffset)
                }
            }
        }
        return nil
    }

    /// Render-path helper: rows-per-beat the engine quantizes against (4 = the
    /// tracker convention of 16th-note granularity in 4/4). Centralised so both
    /// the audio-clip start/end window and the MIDI-event window agree.
    public static let rowsPerBeat: Double = 4.0

    /// Returns audio clips whose `start` falls within the row window
    /// `[beat, beat + 1/rowsPerBeat)`. Used by the render path to fire a
    /// one-shot voice trigger at clip onset. Honors solo / mute.
    public func audioClipsStarting(forChannel ch: Int, atBeat beat: Double) -> [Clip] {
        let rowSpan = 1.0 / Self.rowsPerBeat
        let anySolo = tracks.contains { $0.soloed }
        var out: [Clip] = []
        for track in tracks where track.channelIndex == ch {
            if anySolo && !track.soloed { continue }
            if track.muted { continue }
            for clip in track.clips where clip.kind == .audio {
                guard !clip.muted else { continue }
                if clip.start.value >= beat && clip.start.value < beat + rowSpan {
                    out.append(clip)
                }
            }
        }
        return out
    }

    /// Returns audio clips whose `endBeat` falls within the row window
    /// `[beat, beat + 1/rowsPerBeat)`. Used by the render path to silence a
    /// channel at clip end without waiting for the underlying sample to finish.
    public func audioClipsEnding(forChannel ch: Int, atBeat beat: Double) -> [Clip] {
        let rowSpan = 1.0 / Self.rowsPerBeat
        let anySolo = tracks.contains { $0.soloed }
        var out: [Clip] = []
        for track in tracks where track.channelIndex == ch {
            if anySolo && !track.soloed { continue }
            if track.muted { continue }
            for clip in track.clips where clip.kind == .audio {
                guard !clip.muted else { continue }
                let endBeat = clip.endBeat.value
                if endBeat >= beat && endBeat < beat + rowSpan {
                    out.append(clip)
                }
            }
        }
        return out
    }

    /// Returns MIDI events whose absolute beat (`clip.start + beatOffset`) falls
    /// within the row window `[beat, beat + 1/rowsPerBeat)` for the given
    /// channel. Honors solo / mute on both the track and the clip.
    public func midiEvents(forChannel ch: Int, atBeat beat: Double) -> [ClipMIDIEvent] {
        let rowSpan = 1.0 / Self.rowsPerBeat
        let anySolo = tracks.contains { $0.soloed }
        var out: [ClipMIDIEvent] = []
        for track in tracks where track.channelIndex == ch {
            if anySolo && !track.soloed { continue }
            if track.muted { continue }
            for clip in track.clips where clip.kind == .midi {
                guard !clip.muted else { continue }
                let clipStart = clip.start.value
                let clipEnd = clip.endBeat.value
                if clipEnd <= beat || clipStart >= beat + rowSpan { continue }
                for ev in clip.midiEvents {
                    let absBeat = clipStart + ev.beatOffset
                    if absBeat >= beat && absBeat < beat + rowSpan {
                        out.append(ev)
                    }
                }
            }
        }
        return out
    }

    // MARK: - Serialization helpers (for .mad TOOO chunk alongside scenes + plugin states)

    public func exportAsPluginStateData() -> [String: Data] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        return ["arrangement": data]
    }

    public static func importFromPluginStateData(_ states: [String: Data]) -> Arrangement? {
        guard let data = states["arrangement"] else { return nil }
        return try? JSONDecoder().decode(Arrangement.self, from: data)
    }
}

// MARK: - ArrangementSnapshot

/// Value snapshot of an `Arrangement` for the render path. `SongSnapshot`
/// used to hold the live `Arrangement` class reference, so a MainActor
/// mutation (`tracks.append`) raced the audio thread's per-row iteration over
/// the same Array — an append that reallocates frees the buffer the render
/// thread is walking (use-after-free). Publishing now copies the track array
/// (Track/Clip/ClipMIDIEvent are all value types, so this is a deep value
/// copy) and the render thread iterates the copy; later in-place mutations
/// of the source arrangement copy-on-write into a fresh buffer instead of
/// touching the published one.
///
/// D-57: the render path no longer walks `tracks` at tick time. The old
/// snapshot queries (`audioClipsStarting` / `audioClipsEnding` / `midiEvents`)
/// filtered a fresh `[Clip]` / `[ClipMIDIEvent]` array per channel at every
/// row tick — heap allocation on the audio thread at row rate. Construction
/// flattens the arrangement into per-channel, pre-sorted clip tables
/// (`ChannelClips`) on the publishing thread; the render-side queries below
/// are binary searches over those tables that return index RANGES, read back
/// through the indexed accessors — a row tick allocates nothing. Solo/mute
/// filtering happens once here; the snapshot was always built at publish
/// time, so staleness of mute/solo state is unchanged.
public struct ArrangementSnapshot: Sendable {

    /// Precomputed clip tables for one tracker channel (`track.channelIndex`).
    /// Every array is built once at publish time and never mutated after.
    public struct ChannelClips: Sendable {
        /// `.pattern` clips in track order (deliberately NOT re-sorted): the
        /// old `activePatternRow` scanned `track.clips` in array order and
        /// the first containing clip won, so overlapping pattern clips keep
        /// exactly that precedence. Per-channel pattern counts are tiny and
        /// the lookup allocates nothing either way.
        var patternStart:  [Double] = []
        var patternSpan:   [Double] = []
        var patternSource: [Int32]  = []

        /// `.audio` clips sorted by start beat.
        var audioByStart: [Clip] = []
        /// Start beats, parallel to `audioByStart` (the binary-search keys).
        var audioStartBeats: [Double] = []
        /// End beats of the channel's `.audio` clips, sorted ascending — the
        /// end-window test is existence-only, so no clip payload rides along.
        var audioEndBeats: [Double] = []

        /// `.midi` events flattened across the channel's `.midi` clips,
        /// sorted by absolute beat (`clip.start + beatOffset`).
        var midiEventsByBeat: [ClipMIDIEvent] = []
        /// Absolute beats, parallel to `midiEventsByBeat` (the search keys).
        var midiBeats: [Double] = []
    }

    /// Per-channel tables indexed by `track.channelIndex`. Tracks outside
    /// 0..<kMaxChannels are dropped — the render loop only ever queries that
    /// range — and solo/mute-filtered tracks contribute nothing.
    let channels: [ChannelClips]

    /// Publish-time builder for one channel's tables. Entries carry their
    /// gather order so the sorts below can be made stable by hand (Swift's
    /// `sort` is not).
    private struct ChannelBuilder {
        var patterns: [(start: Double, span: Double, source: Int)] = []
        var audio: [(start: Double, order: Int, clip: Clip)] = []
        var midi: [(beat: Double, order: Int, event: ClipMIDIEvent)] = []
    }

    public init(_ arrangement: Arrangement) {
        self.init(tracks: arrangement.tracks)
    }

    public init(tracks: [Track]) {
        let anySolo = tracks.contains { $0.soloed }
        var builders: [ChannelBuilder] = []
        // Running sequence number across ALL channels: equal-beat MIDI events
        // from different clips keep the exact relative order the old gather
        // produced (tracks in order, clips in order, events in order).
        var midiSeq = 0
        for track in tracks {
            if anySolo && !track.soloed { continue }
            if track.muted { continue }
            let ch = track.channelIndex
            guard ch >= 0 && ch < kMaxChannels else { continue }
            while builders.count <= ch { builders.append(ChannelBuilder()) }
            for clip in track.clips where !clip.muted {
                switch clip.kind {
                case .pattern:
                    builders[ch].patterns.append(
                        (start: clip.start.value, span: clip.duration.value,
                         source: max(0, clip.sourceIndex)))
                case .audio:
                    builders[ch].audio.append(
                        (start: clip.start.value, order: builders[ch].audio.count, clip: clip))
                case .midi:
                    let clipStart = clip.start.value
                    for ev in clip.midiEvents {
                        builders[ch].midi.append(
                            (beat: clipStart + ev.beatOffset, order: midiSeq, event: ev))
                        midiSeq += 1
                    }
                }
            }
        }
        var channels: [ChannelClips] = []
        channels.reserveCapacity(builders.count)
        for b in builders {
            var c = ChannelClips()
            for p in b.patterns {
                c.patternStart.append(p.start)
                c.patternSpan.append(p.span)
                c.patternSource.append(Int32(clamping: p.source))
            }
            // Equal-start audio clips keep trigger order — the old gather
            // appended them in track order and the last trigger into the
            // channel's single voice won, so that precedence is preserved.
            let audio = b.audio.sorted {
                $0.start != $1.start ? $0.start < $1.start : $0.order < $1.order
            }
            c.audioByStart    = audio.map { $0.clip }
            c.audioStartBeats = audio.map { $0.start }
            c.audioEndBeats   = audio.map { $0.clip.endBeat.value }.sorted()
            let midi = b.midi.sorted {
                $0.beat != $1.beat ? $0.beat < $1.beat : $0.order < $1.order
            }
            c.midiEventsByBeat = midi.map { $0.event }
            c.midiBeats        = midi.map { $0.beat }
            channels.append(c)
        }
        self.channels = channels
    }

    // MARK: Render-path queries (allocation-free, D-57)

    /// First index in `values` whose value is >= `bound`.
    @inline(__always)
    private static func lowerBound(_ values: [Double], _ bound: Double) -> Int {
        var lo = 0
        var hi = values.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if values[mid] < bound { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// Render-path helper: at the given playhead `beat`, returns the
    /// (patternIndex, rowWithinPattern) tuple for the channel's active
    /// pattern clip — or nil when no clip is active, in which case the engine
    /// falls back to its order-list lookup. Same semantics as
    /// `Arrangement.activePatternRow`: the scan walks the channel's pattern
    /// table in track order, so the first containing clip still wins.
    public func activePatternRow(forChannel ch: Int, atBeat beat: Double) -> (pattern: Int, row: Int)? {
        guard ch >= 0 && ch < channels.count else { return nil }
        let starts  = channels[ch].patternStart
        let spans   = channels[ch].patternSpan
        let sources = channels[ch].patternSource
        for i in 0..<starts.count {
            if beat >= starts[i] && beat < starts[i] + spans[i] {
                let rowOffset = Int(((beat - starts[i]) * 4.0).rounded(.down)) % 64
                return (pattern: Int(sources[i]), row: rowOffset)
            }
        }
        return nil
    }

    /// Index range of the channel's `.audio` clips whose START beat falls in
    /// the row window `[beat, beat + 1/rowsPerBeat)` — the one-shot voice
    /// trigger window. Read the clips back with `audioClip(channel:at:)`.
    /// Same window rule as `Arrangement.audioClipsStarting`.
    public func audioClipStartRange(forChannel ch: Int, atBeat beat: Double) -> Range<Int> {
        guard ch >= 0 && ch < channels.count else { return 0..<0 }
        let rowSpan = 1.0 / Arrangement.rowsPerBeat
        let starts = channels[ch].audioStartBeats
        let lo = Self.lowerBound(starts, beat)
        // `lowerBound` (first start >= bound) excludes the window's right edge,
        // so a clip start exactly on a row boundary fires only in that row's
        // window, not in the previous row's — matching `audioClipsStarting`.
        let hi = Self.lowerBound(starts, beat + rowSpan)
        return lo..<hi
    }

    /// The channel's `.audio` clip at `index` — an index inside a range
    /// returned by `audioClipStartRange` (or any index into the channel's
    /// start-sorted table).
    public func audioClip(channel ch: Int, at index: Int) -> Clip {
        channels[ch].audioByStart[index]
    }

    /// True when any of the channel's `.audio` clips ENDS inside the row
    /// window `[beat, beat + 1/rowsPerBeat)` — the render path uses this to
    /// silence the channel at clip end. Same window rule as
    /// `Arrangement.audioClipsEnding`; existence-only over the sorted end
    /// beats, so it never touches the clip payloads.
    public func hasAudioClipEnding(forChannel ch: Int, atBeat beat: Double) -> Bool {
        guard ch >= 0 && ch < channels.count else { return false }
        let rowSpan = 1.0 / Arrangement.rowsPerBeat
        let ends = channels[ch].audioEndBeats
        let lo = Self.lowerBound(ends, beat)
        return lo < ends.count && ends[lo] < beat + rowSpan
    }

    /// Index range of the channel's flattened `.midi` events whose absolute
    /// beat (`clip.start + beatOffset`) falls in the row window
    /// `[beat, beat + 1/rowsPerBeat)`. Read the events back with
    /// `midiEvent(channel:at:)` in ascending beat order. Same window rule as
    /// `Arrangement.midiEvents` (the clip-level span skip there was only a
    /// gather optimization — the absolute-beat window is the actual filter).
    public func midiEventRange(forChannel ch: Int, atBeat beat: Double) -> Range<Int> {
        guard ch >= 0 && ch < channels.count else { return 0..<0 }
        let rowSpan = 1.0 / Arrangement.rowsPerBeat
        let beats = channels[ch].midiBeats
        let lo = Self.lowerBound(beats, beat)
        // `lowerBound` (first event beat >= bound) excludes the window's right
        // edge, so an event exactly on a row boundary fires only in that row's
        // window, not in the previous row's — matching `midiEvents`.
        let hi = Self.lowerBound(beats, beat + rowSpan)
        return lo..<hi
    }

    /// The channel's flattened `.midi` event at `index` — an index inside a
    /// range returned by `midiEventRange`.
    public func midiEvent(channel ch: Int, at index: Int) -> ClipMIDIEvent {
        channels[ch].midiEventsByBeat[index]
    }
}
