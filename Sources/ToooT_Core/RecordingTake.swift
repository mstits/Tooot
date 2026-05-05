/*
 *  PROJECT ToooT (ToooT_Core)
 *  RecordingTake — a single recorded pass on a channel.
 *
 *  Pro DAWs let users record many takes into stacked lanes per channel,
 *  then comp the best bits across takes into a single composite. This
 *  type is the data layer for that workflow:
 *
 *    • Replace mode: each `start` clears the channel's takes and records
 *      a single take.
 *    • Overdub mode: each pass appends a new take to the channel stack.
 *    • Loop mode: punch-in/punch-out at a region; takes 1..N captured
 *      in successive loops.
 *
 *  Engine playback of layered takes is not yet wired (the audio thread
 *  currently plays the active take only). Take comping UI lives on top
 *  of this storage.
 */

import Foundation

public enum RecordingMode: String, Codable, Sendable, CaseIterable {
    /// Each new pass clears the channel's takes and records one new one.
    case replace
    /// Each pass appends a new take to the channel stack; existing takes
    /// continue to play during the new recording.
    case overdub
    /// Punch-in/punch-out at a predefined region; takes captured in a
    /// loop until the user stops.
    case loop
}

public struct RecordingTake: Codable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var channelIndex: Int
    public var sampleRate: Double
    public var samplesL: [Float]
    public var samplesR: [Float]
    /// Project beat at which this take was triggered. Used by the engine
    /// to align playback against the song timeline.
    public var startBeat: Double
    /// Beat at which recording stopped (or `nil` if still active).
    public var endBeat: Double?
    /// Whether this take is selected as the audible one in the comp lane.
    /// Comping = pick the active region from each take.
    public var isActive: Bool
    /// Cached `UnifiedSampleBank` offset once the take's PCM has been copied
    /// in. Filled by `TakeLane.cacheInBank(_:)`. The render path uses
    /// `voice.trigger(offset: bankOffset, length: bankLength, ...)` to play
    /// the take, so this cache must be populated before playback.
    public var bankOffset: Int?
    public var bankLength: Int

    public init(name: String, channelIndex: Int, sampleRate: Double,
                startBeat: Double = 0) {
        self.id = UUID()
        self.name = name
        self.channelIndex = channelIndex
        self.sampleRate = sampleRate
        self.samplesL = []
        self.samplesR = []
        self.startBeat = startBeat
        self.endBeat = nil
        self.isActive = true
        self.bankOffset = nil
        self.bankLength = 0
    }

    public var durationSamples: Int { min(samplesL.count, samplesR.count) }
    public var durationSeconds: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(durationSamples) / sampleRate
    }

    enum CodingKeys: String, CodingKey {
        case id, name, channelIndex, sampleRate, samplesL, samplesR
        case startBeat, endBeat, isActive
        case bankOffset, bankLength
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id            = try c.decode(UUID.self,    forKey: .id)
        self.name          = try c.decode(String.self,  forKey: .name)
        self.channelIndex  = try c.decode(Int.self,     forKey: .channelIndex)
        self.sampleRate    = try c.decode(Double.self,  forKey: .sampleRate)
        self.samplesL      = try c.decode([Float].self, forKey: .samplesL)
        self.samplesR      = try c.decode([Float].self, forKey: .samplesR)
        self.startBeat     = try c.decode(Double.self,  forKey: .startBeat)
        self.endBeat       = try c.decodeIfPresent(Double.self, forKey: .endBeat)
        self.isActive      = try c.decode(Bool.self,    forKey: .isActive)
        // bankOffset is runtime-only — never persist a stale offset.
        self.bankOffset    = nil
        self.bankLength    = try c.decodeIfPresent(Int.self, forKey: .bankLength) ?? 0
    }
}

/// One painted comp region — selects which take plays for a slice of
/// project beat-time. Drag-paint UI populates this list; engine reads
/// it at row resolution.
public struct CompRegion: Codable, Sendable, Hashable {
    public var startBeat: Double
    public var endBeat: Double
    public var takeID: UUID
    public init(startBeat: Double, endBeat: Double, takeID: UUID) {
        self.startBeat = startBeat; self.endBeat = endBeat; self.takeID = takeID
    }
    public func contains(beat: Double) -> Bool {
        beat >= startBeat && beat < endBeat
    }
}

/// Per-channel stack of recorded takes. Decoupled from the live
/// recording buffer (PlaybackState.recordedSamplesL/R) — those hold the
/// in-progress capture; this class accumulates finished takes for
/// later comping/playback.
public final class TakeLane: @unchecked Sendable, Codable {
    public var channelIndex: Int
    public private(set) var takes: [RecordingTake]
    /// Comp regions painted across the timeline. When non-empty, the
    /// active take at a given beat is the one referenced by the region
    /// covering that beat. When empty, falls back to `activeTake`
    /// (lane-wide selection).
    public var regions: [CompRegion]

    public init(channelIndex: Int) {
        self.channelIndex = channelIndex
        self.takes = []
        self.regions = []
    }

    public var activeTake: RecordingTake? {
        takes.first { $0.isActive }
    }

    public func addTake(_ take: RecordingTake) {
        // Mark prior takes inactive so the latest is what plays. Comp UI
        // can flip activity per region later.
        for i in 0..<takes.count { takes[i].isActive = false }
        var t = take
        t.isActive = true
        takes.append(t)
    }

    /// Replace mode: drop everything, add the single new take.
    public func replaceWith(_ take: RecordingTake) {
        takes.removeAll()
        var t = take
        t.isActive = true
        takes.append(t)
    }

    /// Marks a take active (and others inactive). Comping can pick a
    /// different take per beat-range later; this is the simple "use this
    /// whole take" toggle.
    public func setActive(takeID: UUID) {
        for i in 0..<takes.count {
            takes[i].isActive = (takes[i].id == takeID)
        }
    }

    public func remove(takeID: UUID) {
        takes.removeAll { $0.id == takeID }
        regions.removeAll { $0.takeID == takeID }
        // Re-activate the most recent if we removed the active one.
        if !takes.contains(where: \.isActive), let last = takes.last {
            setActive(takeID: last.id)
        }
    }

    // MARK: - Comping queries

    /// Take ID active at `beat` — checks regions first, falls back to
    /// the lane-wide `activeTake`. Returns `nil` if nothing should play.
    public func takeID(at beat: Double) -> UUID? {
        for r in regions where r.contains(beat: beat) { return r.takeID }
        return activeTake?.id
    }

    /// Adds a region. Overlapping existing regions are clipped or removed
    /// so the painted region wins (last-write-wins on overlap).
    public func paintRegion(_ region: CompRegion) {
        var out: [CompRegion] = []
        for r in regions {
            if r.endBeat <= region.startBeat || r.startBeat >= region.endBeat {
                out.append(r) // no overlap
            } else {
                if r.startBeat < region.startBeat {
                    out.append(CompRegion(startBeat: r.startBeat,
                                          endBeat: region.startBeat,
                                          takeID: r.takeID))
                }
                if r.endBeat > region.endBeat {
                    out.append(CompRegion(startBeat: region.endBeat,
                                          endBeat: r.endBeat,
                                          takeID: r.takeID))
                }
            }
        }
        out.append(region)
        out.sort { $0.startBeat < $1.startBeat }
        regions = out
    }

    /// Allocates and copies each take's PCM into the unified sample bank
    /// so the render path can trigger voices against bank offsets. Idempotent —
    /// already-cached takes are skipped. Call after recording finishes
    /// (or after loading a project).
    public func cacheInBank(_ bank: UnifiedSampleBank) {
        for i in 0..<takes.count {
            if takes[i].bankOffset != nil { continue }
            let len = takes[i].durationSamples
            guard len > 0 else { continue }
            // Stereo interleaved L/R for the bank (matches existing samples).
            let totalFloats = len * 2
            guard let off = bank.reserve(count: totalFloats) else { continue }
            // Interleave samplesL/R into the bank.
            let dest = bank.samplePointer.advanced(by: off)
            takes[i].samplesL.withUnsafeBufferPointer { lp in
                takes[i].samplesR.withUnsafeBufferPointer { rp in
                    guard let lb = lp.baseAddress, let rb = rp.baseAddress else { return }
                    for s in 0..<len {
                        dest[s * 2]     = lb[s]
                        dest[s * 2 + 1] = rb[s]
                    }
                }
            }
            takes[i].bankOffset = off
            takes[i].bankLength = len
        }
    }
}
