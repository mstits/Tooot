/*
 *  PROJECT ToooT (ToooT_IO)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *  Native MAD + ProTracker MOD Format Parser.
 */

import Foundation
import ToooT_Core
import Accelerate

/// Everything a full document load needs: the events slab, instruments,
/// plugin states, plus the arrangement (order list + transport) that older
/// `parse` tuple callers could not see. Returned by `parseDocument`.
public struct MADDocument {
    /// Heap slab of `kMaxChannels * 64 * kMaxStoredPatterns` events — the
    /// caller owns it and must free (or adopt) it exactly as with `parse`.
    public let events: UnsafeMutablePointer<TrackerEvent>
    public let instruments: [Int: Instrument]
    public let pluginStates: [String: Data]
    /// Playback order: pattern indices, one per order position. Every entry is
    /// clamped to 0..<100 at parse time — the engine publishes the dispatched
    /// pattern into `EngineSharedState.currentPattern` and the UI indexes the
    /// 100-pattern event slab with it, so out-of-range values must never
    /// survive the parse.
    public let orderList: [Int]
    /// Number of playable order positions (= `orderList.count` for MAD; the
    /// byte-950 length clamped to the parsed 128-entry order table for MOD).
    public let songLength: Int
    /// Transport metadata from the TOOO trailer — nil on legacy files, in
    /// which case the loader should leave the current tempo untouched.
    public let bpm: Double?
    public let ticksPerRow: Int?

    public init(events: UnsafeMutablePointer<TrackerEvent>,
                instruments: [Int: Instrument],
                pluginStates: [String: Data],
                orderList: [Int],
                songLength: Int,
                bpm: Double?,
                ticksPerRow: Int?) {
        self.events = events
        self.instruments = instruments
        self.pluginStates = pluginStates
        self.orderList = orderList
        self.songLength = songLength
        self.bpm = bpm
        self.ticksPerRow = ticksPerRow
    }
}

public struct MADParser {
    public let sourceURL: URL
    public init(sourceURL: URL) { self.sourceURL = sourceURL }

    /// Row-map capacity mirroring `AudioRenderNode`'s hardcoded capacity (kept
    /// in sync by convention — ToooT_Core cannot see an internal ToooT_IO
    /// symbol), shared with `MADWriter` and `parseMODDocument` —
    /// the engine world is 100 patterns × 64 rows × `kMaxChannels`. The writer
    /// clamps its pattern count to this; files declaring more patterns are parsed
    /// with rows beyond this capacity skipped, never overflowed.
    /// Internal (not private) so `MADWriter` in this module clamps to the same value.
    static let kMaxStoredPatterns = 100

    /// Shared volume-command decode (V14-0): the Cxx param and the MAD vol
    /// column are 0..64 — a corrupt or hand-edited file can carry any byte,
    /// so clamp before the /64.0 and no loader can produce a velocity above
    /// 1. `FormatTranspiler`'s MOD/XM decoders share this instead of keeping
    /// their own copies.
    public static func clampedVolumeLevel(_ raw: Int) -> Float {
        Float(min(64, max(0, raw))) / 64.0
    }

    /// Dedicated fine-pitch effect command (D-76, version 3 files): a note
    /// cell whose parameter byte holds signed cents carries this command so
    /// the encoding can never collide with command 0x00 — the engine plays a
    /// nonzero param under command 0x00 as an arpeggio, and a real arpeggio
    /// param on an imported cell is indistinguishable from a cents byte.
    /// 0xF0 sits outside the 0x00–0x0F command space the engine implements:
    /// `SynthVoice.processTickEffects` falls through on it (default case) and
    /// no row-dispatch branch matches it, so a cents-carrying note plays at
    /// its exact frequency. Shared with `MADWriter`, which writes the marker.
    static let kFinePitchCommand: UInt8 = 0xF0

    /// ProTracker finetune byte decode (D-69): the signed -8…+7 finetune
    /// lives in the HIGH nibble of sample-header byte 24 — the low nibble is
    /// padding, so a `& 0x0F` read parses every real file as 0. Sign-extends
    /// here so the MOD readers (parser and transpiler) agree on one
    /// convention. MAD headers do not use this byte: offset 24 there is
    /// inside the 32-byte name field, and MAD carries its finetune at
    /// offset 44 instead.
    public static func proTrackerFinetune(_ byte: UInt8) -> Int8 {
        let raw = (Int(byte) >> 4) & 0x0F
        return Int8(raw > 7 ? raw - 16 : raw)
    }

    /// Descriptive failure for a *recognised* MAD file that is malformed. An
    /// unrecognised signature still returns `nil` from `parse` (caller shows
    /// "not a MAD/MOD file"); a recognised file that is truncated or inconsistent
    /// throws this so the UI can surface the reason instead of a silent nil.
    public enum MADParseError: Error, LocalizedError {
        case malformed(String)
        /// Signature does not match any supported format. `parse` maps this
        /// back to `nil` (its historical "not a MAD/MOD file" signal);
        /// `parseDocument` surfaces it as an error.
        case unrecognisedSignature
        public var errorDescription: String? {
            switch self {
            case .malformed(let reason): return "Malformed MAD file: \(reason)"
            case .unrecognisedSignature: return "Not a recognised MAD or MOD file"
            }
        }
    }

    // MARK: - Public Entry Point

    /// Returns events, instruments, and optionally parsed AUv3 plugin states.
    /// Supports MAD (MADK/MADG/Tooo) and classic ProTracker/FastTracker MOD.
    /// Thin wrapper over `parseDocument` kept for the existing tuple callers
    /// (UATRunner / StressRunner / FuzzRunner); nil means unrecognised.
    public func parse(sampleBank: UnifiedSampleBank? = nil) throws -> (UnsafeMutablePointer<TrackerEvent>, [Int: Instrument], [String: Data])? {
        do {
            let doc = try parseDocument(sampleBank: sampleBank)
            return (doc.events, doc.instruments, doc.pluginStates)
        } catch MADParser.MADParseError.unrecognisedSignature {
            return nil  // unrecognised — caller should show error to user
        }
    }

    /// Full-document parse: like `parse` but also returns the order list,
    /// song length, and (version-2 files) transport metadata. Throws
    /// `MADParseError.unrecognisedSignature` for a non-MAD/MOD file and
    /// `.malformed` for a recognised-but-broken one.
    public func parseDocument(sampleBank: UnifiedSampleBank? = nil) throws -> MADDocument {
        let data = try Data(contentsOf: sourceURL)
        guard data.count > 4 else { throw MADParseError.unrecognisedSignature }

        // --- MAD format: 4-byte signature at byte 0 ---
        let sig4 = String(data: data[0..<4], encoding: .ascii) ?? ""
        if sig4 == "MADK" || sig4 == "MADG" || sig4 == "Tooo" {
            return try parseMADDocument(data: data, sampleBank: sampleBank)
        }

        // --- ProTracker / FastTracker MOD: marker at offset 1080 ---
        if data.count >= 1084 {
            let marker = String(data: data[1080..<1084], encoding: .ascii) ?? ""
            if Self.isKnownMODMarker(marker) {
                return try parseMODDocument(data: data, marker: marker, sampleBank: sampleBank)
            }
        }

        throw MADParseError.unrecognisedSignature
    }

    // MARK: - MAD Format Parser

    private func parseMADDocument(data: Data, sampleBank: UnifiedSampleBank?) throws -> MADDocument {
        // The linear layout runs sig(4) + title(32) + reserved(256) + header(5)
        // + order list(999) = 1296 bytes before the first pattern
        // cell — header fields numPat[292] / numChn[293] / version[294] /
        // numInst[295] / orderCount[296], order list 297..1295. Every indexed
        // read below assumes that base, so a shorter file is malformed (e.g. a
        // 5-byte "MADK" stub must fail here, not trap on data[292]).
        guard data.count >= 1296 else {
            throw MADParseError.malformed("truncated header — need 1296 bytes before pattern data, file has \(data.count)")
        }

        var offset = 4 + 32 + 256  // = 292, the numPat header byte
        let numPat    = Int(data[offset])
        let numInstru = Int(data[offset + 3])
        // Format version (byte 294): every pre-versioning writer left this byte
        // zero, so 0/1 = legacy, 2 = the order-list count + transport-trailer
        // revision, 3 = the 16-bit channel count + fine-pitch cent encoding,
        // and 4 = current (MADWriter stamps it — version 4 adds the first
        // region's natural sample rate in the instrument header's spare bytes
        // 48..51, below). Read-and-tolerate: any value — including unknown
        // future versions — parses with the current layout rather than
        // rejecting the file.
        let formatVersion = Int(data[offset + 2])
        // Channel count (D-68): the engine world holds kMaxChannels (256)
        // channels, which does not fit the header's single numChn byte — a
        // UInt8 clamp saturates at 255 and silently drops the channel-256
        // column on every save. Version 3 stores the count as a 16-bit LE
        // value across byte 293 (low) and byte 291 (high, a reserved header
        // byte that is zero in every pre-v3 writer, like byte 290's
        // order-count high bits); pre-v3 files read byte 293 alone. The
        // count is validated BEFORE the row-map allocation below so a
        // corrupt file throws instead of allocating against it.
        let numChn: Int
        if formatVersion >= 3 {
            numChn = Int(data[offset + 1]) | (Int(data[offset - 1]) << 8)
        } else {
            numChn = Int(data[offset + 1])
        }
        guard numChn >= 1, numChn <= kMaxChannels else {
            throw MADParseError.malformed("header declares \(numChn) channels — the format holds 1…\(kMaxChannels)")
        }

        let rowMap: UnsafeMutablePointer<TrackerEvent> = .allocate(capacity: kMaxChannels * 64 * MADParser.kMaxStoredPatterns)
        rowMap.initialize(repeating: .empty, count: kMaxChannels * 64 * MADParser.kMaxStoredPatterns)
        var instMap: [Int: Instrument] = [:]
        // Throwing paths below (the strict section-length contract) must not
        // leak the slab: any early exit undoes the allocation, while success
        // hands ownership to the caller via MADDocument.events.
        var parseSucceeded = false
        defer { if !parseSucceeded { rowMap.deallocate() } }

        // Order list (bytes 297..1295, UInt8 pattern indices). The live count
        // is a 16-bit value split across byte 296 (low 8 bits) and byte 290
        // (high bits, one of the reserved header bytes) — a single byte cannot
        // express counts in 256..999, and clamping those to 255 would silently
        // truncate long order lists on the next save/load. Byte 290 is zero in
        // every pre-v2 file (the reserved header region was always zero), so
        // combined == 0 identifies legacy files, whose count is derived the
        // way every pre-v2 reader effectively played them:
        // last-nonzero-entry + 1, minimum 1 — an all-zero list is a one-entry
        // order [0]. Entries are clamped to 0..<100: the event slab (and the
        // rowMap below) store only kMaxStoredPatterns patterns, and an
        // unclamped byte would flow through the engine into
        // EngineSharedState.currentPattern and out-of-bounds UI slab indices.
        let orderCountLow  = Int(data[offset + 4])
        let orderCountHigh = Int(data[offset - 2])  // byte 290
        let orderCount     = orderCountLow | (orderCountHigh << 8)
        var orderLength: Int
        if orderCount > 0 {
            orderLength = min(orderCount, 999)
        } else {
            var lastNonZero = -1
            for i in 0..<999 where Int(data[offset + 5 + i]) != 0 { lastNonZero = i }
            orderLength = max(1, lastNonZero + 1)
        }
        var orderList = [Int]()
        orderList.reserveCapacity(orderLength)
        for i in 0..<orderLength { orderList.append(Int(data[offset + 5 + i]).clamped(to: 0...99)) }
        // In the MAD format the order list IS the transport length.
        let songLength = orderLength
        offset += 5 + 999

        // 1. Pattern Data — strict length contract (D-70): a structural
        // section cut short by EOF is a corrupt file, not a partial song, so
        // it throws (the UI surfaces the reason) instead of the old `break`
        // loading a quiet truncated song with no signal. Sample PCM and the
        // optional trailer stay tolerant: PCM clamps to EOF, and a missing
        // trailer only means no plugin states.
        for p in 0..<numPat {
            let patternBytes = 64 * numChn * 5
            guard offset + patternBytes <= data.count else {
                throw MADParseError.malformed("pattern data truncated — pattern \(p) needs \(patternBytes) bytes at offset \(offset), file holds \(data.count)")
            }
            for row in 0..<64 {
                let absRow = (p * 64) + row
                // rowMap is fixed at kMaxStoredPatterns patterns (MOD parity with
                // parseMOD): numPat is an unvalidated header byte up to 255, so
                // rows beyond the allocated capacity are skipped here while the
                // per-pattern offset arithmetic below still advances — the
                // instrument/sample sections that follow stay byte-aligned and
                // the heap write can never exceed the allocation.
                guard absRow < 64 * MADParser.kMaxStoredPatterns else { continue }
                for ch in 0..<numChn {
                    let cOff = offset + (row * numChn * 5) + (ch * 5)
                    let note = data[cOff], ins = data[cOff + 1], vol = data[cOff + 2]
                    let cmd  = data[cOff + 3], info = data[cOff + 4]
                    if note > 0 || ins > 0 || vol < 0xFF || cmd > 0 {
                        var type: TrackerEventType = .empty
                        var v1: Float = 0
                        // The volume column is the row's velocity: a real value
                        // (0..64) rides value2, anything else decodes as "no
                        // level" (-1).
                        var v2: Float = vol <= 64 ? MADParser.clampedVolumeLevel(Int(vol)) : -1.0
                        // Note gate (V20-1): the format defines note bytes
                        // 1…127 (0xFE = note off). Bytes 0x80…0xFD come from
                        // corrupt/hand-edited files and used to decode into
                        // garbage frequencies — no note is decoded for them,
                        // while the volume/effect columns still apply.
                        if note >= 1 && note <= 0x7F {
                            type = .noteOn
                            v1 = 440.0 * pow(2.0, (Float(note) - 69.0) / 12.0)
                            // Fine pitch (D-76, version 3): a note cell whose
                            // command byte is the dedicated fine-pitch marker
                            // stores the sub-semitone remainder in the param
                            // byte as signed cents (Int8 two's complement), so
                            // odd-rate and microtonal frequencies survive
                            // save/load instead of being re-quantized onto the
                            // A440 semitone grid. Command 0x00 with a nonzero
                            // param stays a real arpeggio — encoding cents
                            // there made the engine's arpeggio case play every
                            // fine-pitched note as a chord, and left imported
                            // arpeggios indistinguishable from cents. The
                            // marker stays on the loaded event: the engine
                            // ignores 0xF0 and a re-save recomputes the cents
                            // from the frequency. Pre-v3 files never carry the
                            // marker, so their cells are never reinterpreted.
                            if formatVersion >= 3 && cmd == MADParser.kFinePitchCommand && info != 0 {
                                v1 *= Float(pow(2.0, Double(Int8(bitPattern: info)) / 1200.0))
                            }
                        } else if note == 0xFE { type = .noteOff }
                        // The effect switch also runs on note-off rows now
                        // (V14-1): a note-off carrying a Cxx volume command
                        // keeps its level in the velocity slot (value2)
                        // instead of silently dropping it.
                        if type == .empty || type == .noteOn || type == .noteOff {
                            switch cmd {
                            // Zero-param guard (V15-3): cmd 0 with param 0 is
                            // an empty cell that only carries a volume byte —
                            // it used to decode as .arpeggio.
                            case 0x00: if note == 0 && info > 0 { type = .arpeggio }
                            case 0x01, 0x02, 0x03: if note == 0 { type = .pitchBend }
                            case 0x0C:  // Set volume — level comes from the vol column or the Cxx param
                                if type == .noteOn {
                                    // Note + volume: keep the note trigger and pass the
                                    // level through the velocity slot (v2) — the vol
                                    // column when present, else the Cxx param.
                                    if vol > 64 { v2 = MADParser.clampedVolumeLevel(Int(info)) }
                                } else if type == .noteOff {
                                    // Note-off + Cxx (V14-1): the vol column
                                    // already rode v2 above; when it holds no
                                    // real value the Cxx param fills the
                                    // velocity slot so the level round-trips.
                                    if vol > 64 { v2 = MADParser.clampedVolumeLevel(Int(info)) }
                                } else {
                                    // Volume-only Cxx: the engine reads .setVolume as
                                    // velocity = value1 (AudioRenderNode), so the level
                                    // rides v1 — the vol column when it holds a real
                                    // value, else the Cxx param.
                                    type = .setVolume
                                    v1 = vol <= 64 ? MADParser.clampedVolumeLevel(Int(vol))
                                                   : MADParser.clampedVolumeLevel(Int(info))
                                }
                            // Jump/break never overwrite a co-located noteOn: the
                            // effect already rides effectCommand/effectParam on the
                            // stored event, and AudioRenderNode reads 0x0B/0x0D from
                            // effectCommand on note rows too.
                            case 0x0B: if type == .empty { type = .patternJump; v1 = Float(info) }
                            // Dxx carries its row BCD on disk — MADWriter passes
                            // effectParam through unconverted and the engine's 0x0D
                            // fallback BCD-decodes it (MOD parity below), so 0x12
                            // is row 12, not 18.
                            case 0x0D: if type == .empty { type = .patternBreak; v1 = Float((info >> 4) * 10 + (info & 0x0F)) }
                            default: break
                            }
                        }
                        if ch < kMaxChannels {
                            rowMap[absRow * kMaxChannels + ch] = TrackerEvent(type: type, channel: UInt8(ch), instrument: ins, value1: v1, value2: v2, effectCommand: cmd, effectParam: info)
                        }
                    }
                }
            }
            offset += (64 * numChn * 5)
        }

        // 2. Instrument Headers
        var currentSampleOffset = offset + (numInstru * 232)
        var currentBankOffset   = 0

        for i in 1...max(1, numInstru) {
            guard i <= numInstru else { break }
            // Strict length contract (D-70): a header cut short by EOF is a
            // corrupt file, not a missing instrument.
            guard offset + 232 <= data.count else {
                throw MADParseError.malformed("instrument header \(i) truncated — need 232 bytes at offset \(offset), file holds \(data.count)")
            }
            var inst = Instrument()
            // Version-aware name decode (D-72): version ≥ 2 files carry
            // UTF-8 names (Instrument.setName has always stored UTF-8 bytes,
            // so the v2 writer already emitted them) while legacy writers
            // encoded ASCII. ASCII is valid UTF-8, so the UTF-8 decode also
            // reads legacy names unchanged.
            let nameEncoding: String.Encoding = formatVersion >= 2 ? .utf8 : .ascii
            let nameStr = String(data: data[offset..<offset+32], encoding: nameEncoding)?.replacingOccurrences(of: "\0", with: "") ?? "Inst \(i)"
            inst.setName(nameStr)

            let sLen       = Int(data[offset+32]) | (Int(data[offset+33]) << 8) | (Int(data[offset+34]) << 16) | (Int(data[offset+35]) << 24)
            // Byte 44 is the MAD extension (low nibble) and the ONLY finetune
            // location in a MAD header: MAD has no ProTracker-compatible byte
            // 24 — that byte sits inside the 32-byte name field, so the
            // duplicate write the writer once made corrupted names ≥ 25
            // characters and made negative finetunes break the UTF-8 name
            // decode. (Real MOD files keep the D-69 high-nibble byte 24; the
            // MOD path below reads it there.)
            let rawFine    = offset + 44 < data.count ? Int(data[offset + 44] & 0x0F) : 0
            let finetune   = Int8(rawFine > 7 ? rawFine - 16 : rawFine)
            let isStereo   = offset + 46 < data.count ? (data[offset + 46] != 0) : false

            if sLen > 0 {
                // sLen is an unvalidated 32-bit header field (up to ~4 GiB "frames").
                // Clamp the PCM block to what the file actually holds AND to the
                // bank's parser half (the upper half is reserved for `reserve(count:)`)
                // BEFORE any vDSP write — oversized samples are truncated safely,
                // never overflowed into the slab or past EOF.
                var frames = sLen
                if let bank = sampleBank {
                    let bankSlots = max(0, bank.parserCapacity - currentBankOffset)
                    frames = min(frames, isStereo ? bankSlots / 2 : bankSlots)
                }
                frames = min(frames, max(0, data.count - currentSampleOffset) / (isStereo ? 4 : 2))
                let sampleCount = isStereo ? frames * 2 : frames

                var region = SampleRegion(offset: currentBankOffset, length: frames, isStereo: isStereo)
                region.finetune = finetune
                // Natural sample rate (version 4): spare header bytes 48..51
                // hold the first region's content rate as a Float32 LE — the
                // rate the audio was rendered, imported or resampled AT when
                // it was written into the bank. Zero, negative or non-finite
                // means "unknown" (the value legacy files always decode to):
                // dispatch then falls back to the legacy raw-step read, which
                // plays at the wrong speed across a session-rate change and
                // unfreezes a low-engine-rate freeze on reload. Only
                // version ≥ 4 files are consulted — pre-v4 writers left
                // these bytes zero, but a hand-edited file could carry
                // anything there.
                if formatVersion >= 4 {
                    let rateBits = UInt32(data[offset+48])
                                 | (UInt32(data[offset+49]) << 8)
                                 | (UInt32(data[offset+50]) << 16)
                                 | (UInt32(data[offset+51]) << 24)
                    let rateHz = Float(bitPattern: rateBits)
                    if rateHz.isFinite && rateHz > 0 { region.naturalRateHz = rateHz }
                }
                let loopStart  = Int(data[offset+36]) | (Int(data[offset+37]) << 8) | (Int(data[offset+38]) << 16) | (Int(data[offset+39]) << 24)
                let loopLen    = Int(data[offset+40]) | (Int(data[offset+41]) << 8) | (Int(data[offset+42]) << 16) | (Int(data[offset+43]) << 24)
                let loopTypeRaw = offset + 47 < data.count ? data[offset + 47] : 0
                if loopLen > 2 && frames > 0 {
                    // Loop points are also unvalidated — clamp them inside the
                    // (possibly truncated) region so no render-path read can run
                    // past the loaded sample data.
                    let ls = min(max(loopStart, 0), frames)
                    let ll = min(loopLen, frames - ls)
                    if ll > 2 {
                        region.loopStart  = ls
                        region.loopLength = ll
                        region.loopType   = loopTypeRaw == 2 ? .pingPong : .classic
                    }
                }
                inst.addRegion(region)

                let byteCount = sampleCount * 2
                // blockBytes is the full in-file PCM block (sLen frames at 2
                // or 4 bytes per frame), clamped only to EOF. The offset must
                // advance by it whether or not the bank clamp truncated the
                // copy below — an under-advance (or a full bank that copies
                // nothing) would desync every later instrument header and
                // hide the TOOO trailer. The copy stays sized by the
                // bank-clamped sampleCount so the vDSP write can never run
                // past the slab.
                let blockBytes = min(sLen * (isStereo ? 4 : 2),
                                     max(0, data.count - currentSampleOffset))
                if sampleCount > 0, currentSampleOffset + byteCount <= data.count {
                    if let bank = sampleBank {
                        let rawSamples = data.subdata(in: currentSampleOffset..<currentSampleOffset + byteCount)
                        rawSamples.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                            guard let base = bytes.baseAddress else { return }
                            let int16Ptr = base.assumingMemoryBound(to: Int16.self)
                            let floatPtr = bank.samplePointer.advanced(by: currentBankOffset)
                            var scale = Float(1.0 / 32767.0)
                            vDSP_vflt16(int16Ptr, 1, floatPtr, 1, vDSP_Length(sampleCount))
                            vDSP_vsmul(floatPtr, 1, &scale, floatPtr, 1, vDSP_Length(sampleCount))
                        }
                    }
                }
                currentSampleOffset += blockBytes
                currentBankOffset += sampleCount
            }
            instMap[i] = inst
            offset += 232
        }

        // 3. AUv3 Plugin State Trailer ("TOOO" chunk)
        var pluginStates: [String: Data] = [:]
        var bpm: Double? = nil
        var ticksPerRow: Int? = nil
        if currentSampleOffset + 8 <= data.count {
            let tag = String(data: data[currentSampleOffset..<currentSampleOffset + 4], encoding: .ascii)
            if tag == "TOOO" {
                let chunkLen = Int(data[currentSampleOffset+4])
                             | (Int(data[currentSampleOffset+5]) << 8)
                             | (Int(data[currentSampleOffset+6]) << 16)
                             | (Int(data[currentSampleOffset+7]) << 24)
                let jsonStart = currentSampleOffset + 8
                if jsonStart + chunkLen <= data.count,
                   let obj = try? JSONSerialization.jsonObject(with: data[jsonStart..<jsonStart + chunkLen]),
                   let entries = obj as? [String: Any] {
                    // Per-key recovery (D-71): one malformed value used to
                    // discard the WHOLE trailer — plugin states and transport
                    // were lost together on any type mismatch. Decode the
                    // object shape and keep only the keys whose value is a
                    // usable string, so a corrupt (non-string) entry is
                    // dropped individually while the rest of the trailer
                    // loads.
                    var decoded = [String: String]()
                    for (key, value) in entries {
                        if let s = value as? String { decoded[key] = s }
                    }
                    // Transport metadata (version-2 writers): the reserved
                    // "transport" key holds a JSON-encoded MADTransport string.
                    // It must be pulled out BEFORE the base64 plugin-state
                    // mapping — a JSON string is never valid base64, so it
                    // would otherwise be silently dropped by compactMapValues
                    // (and must never surface as a plugin state). Legacy files
                    // have no such key; bpm/ticksPerRow stay nil and the
                    // loader leaves the current tempo untouched.
                    if let transportJSON = decoded["transport"],
                       let tdata = transportJSON.data(using: .utf8),
                       let t = try? JSONDecoder().decode(MADTransport.self, from: tdata) {
                        // Ignore nonsense values the writer would never have
                        // emitted (defense in depth against hand-edited files).
                        // bpm is also capped below the Double→Int trap range —
                        // 999 covers every tempo the UI can express.
                        if let b = t.bpm, b.isFinite, b > 0, b <= 999 { bpm = b }
                        if let t2 = t.ticksPerRow, t2 > 0, t2 <= 256 { ticksPerRow = t2 }
                    }
                    pluginStates = decoded.filter { $0.key != "transport" }.compactMapValues { Data(base64Encoded: $0) }
                }
            }
        }
        parseSucceeded = true
        return MADDocument(events: rowMap, instruments: instMap, pluginStates: pluginStates,
                           orderList: orderList, songLength: songLength,
                           bpm: bpm, ticksPerRow: ticksPerRow)
    }

    // MARK: - ProTracker / FastTracker MOD Parser

    /// Convert a ProTracker period to the Amiga PAL hardware playback rate (samples/second).
    ///
    /// SynthVoice.step = amigaRate / outputSampleRate.  This produces the correct pitch because:
    ///   step × outputRate = amigaRate source-samples/sec
    ///   pitch = amigaRate / samplesPerCycle
    ///
    /// Storing the Amiga rate (not musical Hz) also keeps portamento math correct:
    ///   period = palClock / amigaRate   →   pitch slides via period increments work exactly.
    ///
    /// PAL Amiga color clock = 7,093,789 / 2 = 3,546,894.6 Hz. Paula
    /// decrements AUDxPER once per color clock, so the playback rate is
    /// this constant divided by the period — one division; halving again
    /// plays every note an octave low. Pinned against reference players —
    /// pt2-clone's Paula emulator and OpenMPT's finetune path both compute
    /// PAL clock / period, and libxmp's mixer pairs period 428 with the
    /// 8,363 Hz C4 rate (the same one-division convention on the NTSC
    /// clock): period 214, the ProTracker table's C-3, lands at 16,574 Hz.
    private static let palClock: Double = 3_546_895.0

    /// Module-canonical ProTracker period → playback-rate conversion (see
    /// `palClock`). Public so `FormatTranspiler`'s inline copy of the same
    /// math can adopt it when that file is next touched.
    public static func periodToAmigaRate(_ period: Int) -> Float {
        guard period > 0 else { return 0 }
        return Float(MADParser.palClock / Double(period))
    }

    /// The known-marker MOD validation (D-74): shared with `MADThumbnail` so
    /// a corrupt MAD file can never be thumbnailed as MOD, and with
    /// `parseDocument`'s own dispatch. Static/public for the same reason as
    /// `periodToAmigaRate` above.
    public static func isKnownMODMarker(_ m: String) -> Bool {
        let known4 = ["M.K.", "M!K!", "FLT4", "FLT8", "8CHN", "6CHN", "4CHN", "2CHN"]
        if known4.contains(m) { return true }
        // "xxCH" and "xxCN" patterns (e.g. "10CH", "16CN")
        let s = m.unicodeScalars.map { $0.value }
        if s.count == 4 && (m.hasSuffix("CH") || m.hasSuffix("CN")) {
            return Int(m.prefix(2)) != nil || Int(m.prefix(1)) != nil
        }
        return false
    }

    /// Channel count for a MOD marker — shared with `MADThumbnail`'s density
    /// grid so the marker table lives in exactly one place.
    public static func modChannelCount(_ marker: String) -> Int {
        switch marker {
        case "M.K.", "M!K!", "FLT4", "4CHN": return 4
        case "6CHN": return 6
        case "FLT8", "8CHN": return 8
        case "2CHN": return 2
        default:
            if let n = Int(marker.prefix(2)), n > 0 { return n }
            if let n = Int(marker.prefix(1)), n > 0 { return n }
            return 4
        }
    }

    private func parseMODDocument(data: Data, marker: String, sampleBank: UnifiedSampleBank?) throws -> MADDocument {
        // Defensive re-check (parseDocument already gates on this): every
        // subscript below — order table at 950/952, marker at 1080, patterns at
        // 1084 — assumes at least 1084 bytes.
        guard data.count >= 1084 else {
            throw MADParseError.malformed("truncated MOD — need 1084 bytes for header + order table, file has \(data.count)")
        }
        let numChannels   = Self.modChannelCount(marker)
        let numInstruments = 31   // ProTracker always has 31 instrument slots
        let songLength    = Int(data[950])  // number of positions in order table
        // A zero-length MOD carries no playable song — surfaced as
        // unrecognisedSignature so the `parse` wrapper keeps returning nil for
        // it, exactly as this path did before the document API existed.
        guard songLength > 0 else { throw MADParseError.unrecognisedSignature }

        // Order table: byte 950 counts the first `songLength` of the 128 slots
        // at 952..1079. Classic MOD has no transport metadata, so bpm and
        // ticksPerRow stay nil (the loader leaves its tempo untouched).
        // Entries clamp to 0..<100 — the rowMap below stores only
        // kMaxStoredPatterns patterns, and an unclamped byte would reach
        // EngineSharedState.currentPattern and drive UI slab indices OOB.
        var orderList = [Int]()
        orderList.reserveCapacity(min(songLength, 128))
        for i in 0..<min(songLength, 128) { orderList.append(Int(data[952 + i]).clamped(to: 0...99)) }

        // Find highest pattern index referenced by the PLAYED order positions
        // → numUniquePat. Entries beyond `songLength` are junk in real files
        // and must not inflate the pattern count — the old 128-slot scan made
        // the pattern walk run off the end of the data on such files.
        var maxPatIdx = 0
        for i in 0..<min(songLength, 128) { maxPatIdx = max(maxPatIdx, Int(data[952 + i])) }
        let numUniquePat = maxPatIdx + 1

        // Allocate event map
        let rowMap: UnsafeMutablePointer<TrackerEvent> = .allocate(capacity: kMaxChannels * 64 * MADParser.kMaxStoredPatterns)
        rowMap.initialize(repeating: .empty, count: kMaxChannels * 64 * MADParser.kMaxStoredPatterns)
        // Throwing paths below (the strict section-length contract) must not
        // leak the slab: any early exit undoes the allocation, while success
        // hands ownership to the caller via MADDocument.events.
        var parseSucceeded = false
        defer { if !parseSucceeded { rowMap.deallocate() } }

        // Parse pattern data (starts at byte 1084) — strict length contract
        // (D-70, MOD parity): a pattern cut short by EOF is a corrupt file,
        // not a partial song, so it throws instead of the old silent `break`.
        var patOffset = 1084
        for p in 0..<numUniquePat {
            let bytesPerPat = 64 * numChannels * 4
            guard patOffset + bytesPerPat <= data.count else {
                throw MADParseError.malformed("MOD pattern data truncated — pattern \(p) needs \(bytesPerPat) bytes at offset \(patOffset), file holds \(data.count)")
            }
            for row in 0..<64 {
                for ch in 0..<min(numChannels, kMaxChannels) {
                    let off = patOffset + (row * numChannels + ch) * 4
                    guard off + 3 < data.count else { continue }
                    let b0 = Int(data[off]), b1 = Int(data[off+1])
                    let b2 = Int(data[off+2]), b3 = Int(data[off+3])
                    let period     = (b0 & 0x0F) << 8 | b1
                    let instrument = ((b0 & 0xF0) >> 0) | ((b2 & 0xF0) >> 4)  // nibble merge
                    let effect     = UInt8(b2 & 0x0F)
                    let effectParam = UInt8(b3)

                    guard period > 0 || instrument > 0 || effect > 0 else { continue }

                    var type: TrackerEventType = .empty
                    var v1: Float = 0
                    var v2: Float = -1.0

                    if period > 0 {
                        type = .noteOn
                        v1 = MADParser.periodToAmigaRate(period)
                    }
                    // Map common MOD effects
                    switch effect {
                    case 0x0C:  // Set volume
                        if type == .empty {
                            // Volume-only Cxx: the engine reads .setVolume as
                            // velocity = value1 (AudioRenderNode), so the level
                            // rides v1 — v2 stays -1 like every effect-only row.
                            type = .setVolume
                            v1 = MADParser.clampedVolumeLevel(Int(effectParam))
                        } else {
                            // Note + volume column: keep the note trigger and
                            // pass the level through the velocity slot (v2).
                            v2 = MADParser.clampedVolumeLevel(Int(effectParam))
                        }
                    // Jump/break never overwrite a co-located noteOn: the effect
                    // already rides effectCommand/effectParam on the stored event,
                    // and AudioRenderNode reads 0x0B/0x0D from effectCommand on
                    // note rows too. Effect-only rows carry the target in value1 —
                    // the typed .patternJump/.patternBreak cases read it from
                    // there, and didJump then skips the effectParam fallback:
                    // Bxx takes the raw order byte, Dxx its BCD row number.
                    case 0x0B:  // Pattern jump
                        if type == .empty { type = .patternJump; v1 = Float(effectParam) }
                    case 0x0D:  // Pattern break
                        if type == .empty { type = .patternBreak; v1 = Float((effectParam >> 4) * 10 + (effectParam & 0x0F)) }
                    default: break
                    }

                    let absRow = p * 64 + row
                    guard absRow < 64 * MADParser.kMaxStoredPatterns else { continue }
                    rowMap[absRow * kMaxChannels + ch] = TrackerEvent(
                        type: type, channel: UInt8(ch),
                        instrument: UInt8(clamping: instrument),
                        value1: v1, value2: v2,
                        effectCommand: effect, effectParam: effectParam)
                }
            }
            patOffset += bytesPerPat
        }

        // Parse 31 instrument headers (offset 20, 30 bytes each)
        var instMap: [Int: Instrument] = [:]
        var sampleDataOffset = patOffset  // sample data follows all patterns
        var currentBankOffset = 0

        for i in 1...numInstruments {
            let hOff = 20 + (i - 1) * 30
            guard hOff + 30 <= data.count else { break }

            // Big-endian word length (in words; multiply by 2 for byte count)
            let wordLen = (Int(data[hOff + 22]) << 8) | Int(data[hOff + 23])
            let sLen    = wordLen * 2
            guard sLen > 0 else { continue }

            let name = String(data: data[hOff..<hOff+22], encoding: .ascii)?
                .replacingOccurrences(of: "\0", with: "")
                .trimmingCharacters(in: .whitespaces) ?? "Inst \(i)"

            // ProTracker stores the signed finetune in the HIGH nibble of
            // byte 24 (D-69) — the old low-nibble read parsed every real
            // file as 0 and lost all detune.
            let finetune = MADParser.proTrackerFinetune(data[hOff + 24])
            // let volume   = Int(data[hOff + 25])  // 0-64, ignored for now

            // Loop info (big-endian word offsets)
            let loopStartW = (Int(data[hOff + 26]) << 8) | Int(data[hOff + 27])
            let loopLenW   = (Int(data[hOff + 28]) << 8) | Int(data[hOff + 29])
            let loopStart  = loopStartW * 2
            let loopLen    = loopLenW * 2

            // Clamp the 8-bit block to the file size AND the bank's parser half
            // (the upper half is reserved for `reserve(count:)`) BEFORE any write —
            // oversized samples are truncated safely, never overflowed.
            var sLenLoaded = sLen
            if let bank = sampleBank {
                sLenLoaded = min(sLenLoaded, max(0, bank.parserCapacity - currentBankOffset))
            }
            sLenLoaded = min(sLenLoaded, max(0, data.count - sampleDataOffset))

            var inst = Instrument()
            inst.setName(name)
            var region = SampleRegion(offset: currentBankOffset, length: sLenLoaded, isStereo: false)
            region.finetune = finetune
            if loopLen > 2 && sLenLoaded > 0 {
                // Loop points are also unvalidated — clamp them inside the
                // (possibly truncated) region.
                let ls = min(max(loopStart, 0), sLenLoaded)
                let ll = min(loopLen, sLenLoaded - ls)
                if ll > 2 {
                    region.loopStart  = ls
                    region.loopLength = ll
                    region.loopType   = .classic
                }
            }
            inst.addRegion(region)

            // blockAdvance is the full in-file PCM block (sLen bytes), clamped
            // only to EOF. sampleDataOffset must advance by it every
            // iteration, whether or not a bank is present or its capacity
            // clamp truncated the copy below — an under-advance would make
            // every later instrument's EOF clamp and 8-bit copy read from
            // inside the previous instrument's block. The copy stays sized by
            // the bank/EOF-clamped sLenLoaded so the write can never run past
            // the slab.
            let blockAdvance = min(sLen, max(0, data.count - sampleDataOffset))

            // Convert 8-bit signed PCM → float
            if let bank = sampleBank, sLenLoaded > 0 {
                let ptr = bank.samplePointer.advanced(by: currentBankOffset)
                for j in 0..<sLenLoaded {
                    ptr[j] = Float(Int8(bitPattern: data[sampleDataOffset + j])) / 128.0
                }
            }
            sampleDataOffset += blockAdvance
            currentBankOffset += sLenLoaded
            instMap[i] = inst
        }

        // songLength is clamped to the parsed order list: byte 950 can read up
        // to 255 while the MOD order table only defines 128 slots, and orders
        // past the table would play the engine's fallback pattern 0 instead of
        // anything the file actually declares.
        parseSucceeded = true
        return MADDocument(events: rowMap, instruments: instMap, pluginStates: [:],
                           orderList: orderList, songLength: min(songLength, orderList.count),
                           bpm: nil, ticksPerRow: nil)
    }
}
