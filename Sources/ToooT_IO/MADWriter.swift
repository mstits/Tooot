/*
 *  PROJECT ToooT (ToooT_IO)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *  Native MAD Format Writer.
 */

import Foundation
import ToooT_Core
import Accelerate

/// Transport metadata serialized inside the TOOO JSON trailer under the
/// reserved "transport" key (written when format version 2 writers are given
/// a bpm and/or ticksPerRow). The value stored in the trailer is this struct
/// JSON-encoded *as a string*, because the trailer's container is a flat
/// `[String: String]` (plugin ID → base64 blob); `MADParser` extracts the key
/// before the base64 plugin-state mapping. Both fields are optional so a
/// partial transport still round-trips.
public struct MADTransport: Codable, Sendable {
    public var bpm: Double?
    public var ticksPerRow: Int?
    public init(bpm: Double?, ticksPerRow: Int?) {
        self.bpm = bpm
        self.ticksPerRow = ticksPerRow
    }
}

public struct MADWriter {
    public init() {}

    /// Serializes song data back to disk in the MAD format.
    ///
    /// `bpm` / `ticksPerRow` (defaulted, so every pre-v2 call site stays
    /// source-compatible) are optional transport metadata: when either is
    /// non-nil they are embedded in the TOOO trailer under the reserved
    /// "transport" key and restored by `MADParser.parseDocument`. Legacy files
    /// (no transport key) leave the reader's transport state untouched.
    public func write(events: UnsafeMutablePointer<TrackerEvent>,
                      eventCount: Int,
                      instruments: [Int: Instrument],
                      orderList: [Int],
                      songLength: Int,
                      sampleBank: UnifiedSampleBank?,
                      songTitle: String = "Untitled Song",
                      pluginStates: [String: Data] = [:],
                      bpm: Double? = nil,
                      ticksPerRow: Int? = nil,
                      to destinationURL: URL) throws {

        var data = Data(repeating: 0, count: 1296)

        // 1. Signature
        data.replaceSubrange(0..<4, with: "MADK".data(using: .ascii)!)

        // 2. Title — UTF-8 (D-72): the `.ascii` encode returned nil for any
        // non-ASCII title and blanked the whole field, so international
        // titles corrupted on save. Version ≥ 2 readers decode UTF-8 (ASCII
        // is valid UTF-8, so legacy titles read unchanged). Truncate on a
        // Character boundary so no multi-byte sequence is split at the
        // 32-byte edge.
        var titleData = Data()
        for ch in songTitle {
            guard let enc = String(ch).data(using: .utf8),
                  titleData.count + enc.count <= 32 else { break }
            titleData.append(enc)
        }
        data.replaceSubrange(4..<4+min(titleData.count, 32), with: titleData)
        
        // 3. Metadata
        let totalRows = eventCount / kMaxChannels
        // The engine (AudioRenderNode) and MADParser both store at most
        // kMaxStoredPatterns (100) patterns, so a longer song cannot round-trip.
        // Clamp here — not just in the header byte — so the declared count and
        // the pattern-data block stay self-consistent, and no file is written
        // whose tail the load path cannot address. Rows beyond the clamp are
        // dropped on save. (The parser additionally skips over-capacity rows
        // defensively, since it must treat numPat as untrusted input.)
        let numPat = min((totalRows + 63) / 64, MADParser.kMaxStoredPatterns)
        let sortedKeys = instruments.keys.sorted()
        let numInstru = sortedKeys.last ?? 0
        
        // Determine actual channel count by scanning for non-empty events
        var maxChannel = 7  // minimum 8 channels
        for idx in 0..<eventCount {
            let ev = events[idx]
            if ev.type != .empty || ev.effectCommand > 0 {
                let ch = idx % kMaxChannels
                maxChannel = max(maxChannel, ch)
            }
        }
        let writeChannels = min(maxChannel + 1, kMaxChannels)
        
        data[292] = UInt8(clamping: numPat)
        // Channel count (D-68): kMaxChannels (256) does not fit one byte and
        // the old UInt8 clamp saturated at 255, silently dropping the
        // channel-256 column on save. Version 3 stores the count as a 16-bit
        // LE value across byte 293 (low) and byte 291 (high — a reserved
        // header byte, zero in every pre-v3 writer; MADParser reads it only
        // for version ≥ 3 files).
        data[293] = UInt8(clamping: writeChannels & 0xFF)
        data[291] = UInt8(clamping: writeChannels >> 8)
        data[295] = UInt8(clamping: numInstru)
        // Format version (byte 294 — reserved-and-zero in every earlier writer,
        // so legacy files are byte-identical to version 0). 4 = current:
        // version 2 added the order-list count at byte 296 and the "transport"
        // key in the TOOO trailer; version 3 adds the 16-bit channel count
        // (above) and the fine-pitch cent encoding in note cells (below);
        // version 4 adds the first region's natural sample rate in the
        // instrument header's spare bytes 48..51 (below). The rest of the byte
        // layout is untouched; MADParser reads and tolerates any value.
        data[294] = 4
        // Order-list count (bytes 296 + 290 — both unused in every pre-v2
        // writer, so those files read as count 0 = legacy). MADParser derives
        // the live count for legacy files as last-nonzero-entry + 1
        // (minimum 1). A single byte cannot express the full 999-position
        // order list (256..999 would clamp to 255 and silently truncate on
        // the next load), so the low 8 bits live at 296 and the high bits at
        // byte 290, one of the reserved header bytes (36..291): count =
        // 296 | (290 << 8), range 0..65535, well over the 999 cap. A legacy
        // file always has 290 == 0 (pre-v2 writers zero the header), so the
        // combined read never misfires on old files.
        let orderCount = min(orderList.count, 999)
        data[296] = UInt8(clamping: orderCount & 0xFF)
        data[290] = UInt8(clamping: orderCount >> 8)

        // 4. Order List
        for i in 0..<min(orderList.count, 999) {
            data[297 + i] = UInt8(clamping: orderList[i])
        }
        
        // 5. Pattern Data (5 bytes per cell)
        for p in 0..<numPat {
            for row in 0..<64 {
                for ch in 0..<writeChannels {
                    let index = (p * 64 + row) * kMaxChannels + ch
                    if index < eventCount {
                        let event = events[index]
                        var note: UInt8 = 0
                        var cmd = event.effectCommand
                        var param = event.effectParam
                        if event.type == .noteOn && event.value1 > 0 {
                            // Semitone + cents split (D-76): the note byte
                            // holds the nearest A440 semitone and the
                            // dedicated fine-pitch command (0xF0) marks the
                            // param byte as signed cents (Int8 two's
                            // complement), so odd-rate and microtonal
                            // frequencies survive save/load instead of being
                            // quantized onto the semitone grid. The marker
                            // must never ride command 0x00 — the engine plays
                            // a nonzero param there as an arpeggio. The slot
                            // is free when the cell carries no effect (cmd 0,
                            // param 0) or already carries the fine-pitch
                            // marker from a previous load (recomputed, so a
                            // UI pitch edit can't leave a stale cent value).
                            // A note that also carries a real effect (or a
                            // leftover param) has no free slot and quantizes
                            // to the semitone (documented loss). Frequencies
                            // outside note bytes 1..127 cannot be encoded at
                            // all and clamp, losing the note — the marker is
                            // dropped then too so a clamped note never
                            // reloads with a stale offset.
                            let semitone = 12.0 * log2(Double(event.value1) / 440.0) + 69.0
                            let noteNum = Int(semitone.rounded())
                            note = UInt8(clamping: noteNum)
                            if cmd == MADParser.kFinePitchCommand && !(1...0x7F).contains(noteNum) {
                                cmd = 0
                                param = 0
                            } else if (cmd == 0 && param == 0) || cmd == MADParser.kFinePitchCommand,
                                      (1...0x7F).contains(noteNum) {
                                let cents = ((semitone - Double(noteNum)) * 100.0).rounded()
                                if cents != 0 {
                                    cmd = MADParser.kFinePitchCommand
                                    param = UInt8(bitPattern: Int8(clamping: Int(cents)))
                                } else if cmd == MADParser.kFinePitchCommand {
                                    cmd = 0
                                    param = 0
                                }
                            }
                        } else if event.type == .noteOff { note = 0xFE }
                        
                        // .setVolume carries its level in value1 (AudioRenderNode
                        // reads .setVolume velocity from value1), but the vol column
                        // only round-trips value2 — serialize the level as a Cxx
                        // volume command, with the vol byte 0xFF so MADParser's
                        // 0x0C decode takes the effect-param path. Without this the
                        // cell saves empty and reloads silent, erasing volume fades.
                        // cmd/param serialize verbatim — for 0x0D that means the
                        // on-disk info byte is BCD (importers store the unconverted
                        // file byte and the engine's 0x0D fallback BCD-decodes it);
                        // MADParser decodes the same way on load. (cmd/param may
                        // already carry the fine-pitch marker/cents above.)
                        var vol: UInt8 = event.value2 >= 0 ? UInt8(clamping: Int(event.value2 * 64.0)) : 0xFF
                        if event.type == .setVolume {
                            cmd = 0x0C
                            param = UInt8(clamping: Int(round(event.value1 * 64.0)))
                            vol = 0xFF
                        }
                        data.append(contentsOf: [note, event.instrument, vol, cmd, param])
                    } else {
                        data.append(contentsOf: [0, 0, 0xFF, 0, 0])
                    }
                }
            }
        }
        
        // 6. Instrument Metadata & Sample Data
        var sampleData = Data()
        // No early return for numInstru == 0: the TOOO trailer below must be
        // written even for an instrument-less project, or its transport
        // metadata (bpm/ticksPerRow) and plugin states would be silently
        // dropped on save. `1...max(1, numInstru)` + the guard inside keeps
        // the empty range from trapping while writing zero headers.
        for i in 1...max(1, numInstru) {
            guard i <= numInstru else { break }
            var instHeader = Data(repeating: 0, count: 232)
            if let inst = instruments[i] {
                // Name (32 bytes)
                withUnsafePointer(to: inst.name) { ptr in
                    let nameData = Data(bytes: ptr, count: 32)
                    instHeader.replaceSubrange(0..<32, with: nameData)
                }
                
                if inst.regionCount > 0 {
                    let reg = inst.regions.0
                    let sLen = reg.length
                    // Sample Length (4 bytes at offset 32)
                    instHeader[32] = UInt8(sLen & 0xFF)
                    instHeader[33] = UInt8((sLen >> 8) & 0xFF)
                    instHeader[34] = UInt8((sLen >> 16) & 0xFF)
                    instHeader[35] = UInt8((sLen >> 24) & 0xFF)
                    
                    // Loop info (offsets 36-43)
                    instHeader[36] = UInt8(reg.loopStart & 0xFF)
                    instHeader[37] = UInt8((reg.loopStart >> 8) & 0xFF)
                    instHeader[38] = UInt8((reg.loopStart >> 16) & 0xFF)
                    instHeader[39] = UInt8((reg.loopStart >> 24) & 0xFF)
                    instHeader[40] = UInt8(reg.loopLength & 0xFF)
                    instHeader[41] = UInt8((reg.loopLength >> 8) & 0xFF)
                    instHeader[42] = UInt8((reg.loopLength >> 16) & 0xFF)
                    instHeader[43] = UInt8((reg.loopLength >> 24) & 0xFF)

                    // Finetune: offset 44 only. The signed -8…+7 value uses
                    // two's-complement nibble encoding in the LOW nibble (MAD
                    // extension). MAD has no ProTracker-compatible byte 24 —
                    // that offset sits inside the 32-byte name field written
                    // above, so the duplicate high-nibble write this writer
                    // once made truncated names ≥ 25 characters, appended a
                    // garbage character to shorter ones, and made negative
                    // finetunes (bytes 0x80..0xF0) fail the v2+ UTF-8 name
                    // decode outright. (ProTracker's own 30-byte MOD sample
                    // headers are a different layout — there byte 24 follows
                    // the 22-byte name, so the D-69 high-nibble convention
                    // still applies to MOD files.)
                    let rawFine: Int
                    if reg.finetune < 0 { rawFine = Int(reg.finetune) + 16 }   // -8→8 … -1→15
                    else                { rawFine = Int(reg.finetune) }          //  0→0 …  7→7
                    let nibble = UInt8(rawFine & 0x0F)
                    instHeader[44] = nibble
                    instHeader[46] = reg.isStereo ? 1 : 0
                    
                    var lType: UInt8 = 0
                    if reg.loopType == .classic { lType = 1 }
                    else if reg.loopType == .pingPong { lType = 2 }
                    instHeader[47] = lType

                    // Natural sample rate (version 4): the region's content
                    // rate in Hz, as a Float32 LE across the header's spare
                    // bytes 48..51. Zero (unknown) and non-finite values are
                    // written verbatim — MADParser treats both as "unknown"
                    // and keeps the legacy raw-step read. Without this field
                    // every instrument plays at the legacy speed after
                    // save/reload, and a low-engine-rate freeze unfreezes.
                    let rateBits = reg.naturalRateHz.bitPattern.littleEndian
                    withUnsafeBytes(of: rateBits) {
                        instHeader.replaceSubrange(48..<52, with: Data($0))
                    }
                    
                    // Append samples to the global sampleData block. The block
                    // occupies sampleCount * 2 bytes in every case: the header
                    // above declares sLen frames and the parser walks the sample
                    // area by those byte counts, so a missing block would
                    // desync every later offset and hide the TOOO trailer.
                    let sampleCount = reg.isStereo ? sLen * 2 : sLen
                    if let bank = sampleBank {
                        let ptr = bank.samplePointer.advanced(by: reg.offset)
                        
                        // Convert Float32 -> Int16 for MAD format
                        var pcm = [Int16](repeating: 0, count: sampleCount)
                        var scale = Float(32767.0)
                        
                        // Use a temporary buffer to avoid mutating the live bank during scaling
                        let floatBuf = UnsafeMutablePointer<Float>.allocate(capacity: sampleCount)
                        defer { floatBuf.deallocate() }
                        
                        memcpy(floatBuf, ptr, sampleCount * MemoryLayout<Float>.size)
                        vDSP_vsmul(floatBuf, 1, &scale, floatBuf, 1, vDSP_Length(sampleCount))
                        vDSP_vfix16(floatBuf, 1, &pcm, 1, vDSP_Length(sampleCount))
                        
                        pcm.withUnsafeBufferPointer { buf in
                            sampleData.append(Data(buffer: buf))
                        }
                    } else {
                        // No bank: emit the declared length as silence so the
                        // file stays self-consistent (header length == bytes present).
                        sampleData.append(contentsOf: [UInt8](repeating: 0, count: sampleCount * 2))
                    }
                }
            }
            data.append(instHeader)
        }
        
        data.append(sampleData)

        // 7. AUv3 Plugin State Trailer — optional JSON chunk tagged "TOOO".
        // Format: [4-byte tag "TOOO"] [4-byte LE length] [JSON bytes]
        // MADParser checks for this tag after the sample block and restores pluginStates.
        // The "transport" key (bpm/ticksPerRow) rides the same chunk when the
        // caller supplied transport metadata — extracted before the base64
        // mapping on the parser side, so legacy plugin keys are unaffected.
        // Reserved non-plugin keys ride the same [String: String] mapping
        // when the caller's dictionary contains them ("automation",
        // "ccLanes", "scene.<n>", "arrangement", "session", "timingMap")
        // and pass through the parser as opaque base64-decoded data for the
        // feature importers to consume.
        if !pluginStates.isEmpty || bpm != nil || ticksPerRow != nil {
            // Encode each state value as base64 so the JSON stays UTF-8 clean.
            var encodable = pluginStates.mapValues { $0.base64EncodedString() }
            // Sanitize transport: a non-finite bpm or non-positive tempo would
            // either break JSONEncoder (NaN) or desync the engine on load, so
            // it is dropped (fields are optional — a partial transport is
            // written as-is and leaves that field untouched on load).
            let cleanBPM       = bpm.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            let cleanTicks     = ticksPerRow.flatMap { $0 > 0 ? $0 : nil }
            if cleanBPM != nil || cleanTicks != nil {
                if let tjson = try? JSONEncoder().encode(MADTransport(bpm: cleanBPM, ticksPerRow: cleanTicks)),
                   let tstr = String(data: tjson, encoding: .utf8) {
                    encodable["transport"] = tstr
                }
            }
            if let jsonData = try? JSONEncoder().encode(encodable) {
                data.append(contentsOf: "TOOO".utf8)
                let len = UInt32(jsonData.count).littleEndian
                withUnsafeBytes(of: len) { data.append(contentsOf: $0) }
                data.append(jsonData)
            }
        }

        try data.write(to: destinationURL)
    }
}

