/*
 *  PROJECT ToooT (ToooT_IO)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *  Classic tracker format transpiler — MOD / XM / IT detection and loaders.
 */

import Foundation
import Accelerate
import ToooT_Core

public enum TrackerFormat {
    case mod, xm, it, unknown
}

/// Load failures for the transpiler's public API (V16-3): an unsupported
/// format is a thrown error, never a silent fall-through into the wrong
/// decoder.
public enum TranspilerError: Error, LocalizedError {
    case unsupportedFormat(String)
    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let what):
            return "No \(what) pattern decoder — supported imports are .mad, .mod and .xm"
        }
    }
}

/// Advanced Multi-Format Transpiler for 2026.
public struct FormatTranspiler {
    public let sourceURL: URL?
    public init(sourceURL: URL? = nil) { self.sourceURL = sourceURL }
    
    public func detectFormat(data: Data) -> TrackerFormat {
        guard data.count > 1084 else { return .unknown }
        if data.count > 17 && String(data: data[0..<17], encoding: .ascii) == "Extended Module: " { return .xm }
        if data.count > 4 && String(data: data[0..<4], encoding: .ascii) == "IMPM" { return .it }
        let magic = String(data: data[1080..<1084], encoding: .ascii) ?? ""
        let modMagic = ["M.K.", "M!K!", "FLT4", "4CHN", "6CHN", "8CHN"]
        if modMagic.contains(magic) { return .mod }
        return .unknown
    }

    public func parseInstruments(from url: URL) -> [Int: Instrument] {
        guard let fileData = try? Data(contentsOf: url) else { return [:] }
        let format = detectFormat(data: fileData)
        switch format {
        case .xm: return parseXMInstruments(data: fileData)
        case .it: return parseITInstruments(data: fileData)
        default: return parseMODInstruments(data: fileData)
        }
    }
    
    private func parseMODInstruments(data: Data) -> [Int: Instrument] {
        var instrumentMap = [Int: Instrument]()
        var currentBankOffset = 0
        for i in 0..<31 {
            let offset = 20 + (i * 30)
            guard offset + 30 <= data.count else { break }
            let nameData = data[offset..<(offset + 22)]
            let parsedName = String(data: nameData, encoding: .ascii)?.replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lengthInBytes = Int(UInt16(data[offset + 22]) << 8 | UInt16(data[offset + 23])) * 2
            // offset+24: ProTracker stores the signed finetune in the HIGH
            // nibble (D-69) — the old low-nibble read parsed every real file
            // as 0 and lost all detune. Values -8…+7, sign-extended.
            let finetune = MADParser.proTrackerFinetune(data[offset + 24])
            let defaultVol = Float(data[offset + 25]) / 64.0
            let loopStart = Int(UInt16(data[offset + 26]) << 8 | UInt16(data[offset + 27])) * 2
            let loopLen = Int(UInt16(data[offset + 28]) << 8 | UInt16(data[offset + 29])) * 2

            var inst = Instrument()
            inst.setName(parsedName.isEmpty ? "Instrument \(i+1)" : parsedName)
            inst.defaultVolume = defaultVol

            var region = SampleRegion(offset: currentBankOffset, length: lengthInBytes)
            region.finetune = finetune
            if loopLen > 2 {
                region.loopType = .classic; region.loopStart = loopStart; region.loopLength = loopLen
                if loopStart + loopLen > region.length {
                    region.length = loopStart + loopLen
                }
            }
            inst.addRegion(region)
            instrumentMap[i + 1] = inst
            currentBankOffset += lengthInBytes
        }
        return instrumentMap
    }
    
    // MARK: XM shared header decode
    //
    // One decode owns the XM header offsets for every loader. parseXMInstruments
    // used to read the instrument count from the PATTERN field (offset 70) and
    // the pattern count from the CHANNEL field (68) while parseXMPatterns and
    // loadXMSamples read them correctly — three private copies of the layout is
    // how those fields drifted apart.

    /// XM file-header fields at their spec offsets.
    private struct XMHeader {
        /// Bytes at offset 60 (4-byte LE): header length counting the 60-byte
        /// fixed part itself — the order table follows the fields below, and
        /// patterns start at 60 + headerSize.
        let headerSize: Int
        let channels: Int      // u16 at 68 (0x44)
        let patterns: Int      // u16 at 70 (0x46)
        let instruments: Int   // u16 at 72 (0x48)
    }

    /// Single decode of the XM file header shared by the pattern, instrument
    /// and sample loaders. Returns nil when the file is too short to hold the
    /// fields through offset 73.
    private func xmHeader(in data: Data) -> XMHeader? {
        guard data.count >= 0x4A else { return nil }
        func u16(_ o: Int) -> Int { Int(data[o]) | (Int(data[o + 1]) << 8) }
        let headerSize = Int(data[60]) | (Int(data[61]) << 8) | (Int(data[62]) << 16) | (Int(data[63]) << 24)
        return XMHeader(headerSize: headerSize,
                        channels: u16(68), patterns: u16(70), instruments: u16(72))
    }

    /// Little-endian u32 read — XM sizes and lengths are 4-byte fields.
    private func xmUInt32(_ data: Data, _ offset: Int) -> Int {
        guard offset + 4 <= data.count else { return 0 }
        return Int(data[offset]) | (Int(data[offset+1]) << 8) | (Int(data[offset+2]) << 16) | (Int(data[offset+3]) << 24)
    }

    /// File offset of the first instrument header: the header end
    /// (60 + headerSize) plus every pattern's 9-byte header and packed rows.
    private func xmFirstInstrumentOffset(_ data: Data, header: XMHeader) -> Int {
        var offset = 60 + header.headerSize
        for _ in 0..<header.patterns {
            guard offset + 9 <= data.count else { break }
            let patHeaderLen = Int(data[offset]) | (Int(data[offset+1]) << 8) | (Int(data[offset+2]) << 16) | (Int(data[offset+3]) << 24)
            let packedSize = Int(data[offset + 7]) | (Int(data[offset + 8]) << 8)
            offset += patHeaderLen + packedSize
        }
        return offset
    }

    private func parseXMInstruments(data: Data) -> [Int: Instrument] {
        var instrumentMap = [Int: Instrument]()
        guard let header = xmHeader(in: data), header.instruments > 0 else { return instrumentMap }
        var offset = xmFirstInstrumentOffset(data, header: header)
        var currentBankOffset = 0
        for i in 1...header.instruments {
            // Instrument block: 4-byte size, 22-byte name, type byte, 2-byte
            // sample count, 4-byte sample-header size — 33 bytes before the
            // envelope body.
            guard offset + 33 <= data.count else { break }
            let instSize = xmUInt32(data, offset)
            guard instSize >= 29 else { break }
            let nameData = data[offset+4..<offset+26]
            let name = String(data: nameData, encoding: .ascii)?.replacingOccurrences(of: "\0", with: "") ?? "XM Inst \(i)"
            let numSamples = Int(data[offset+27]) | (Int(data[offset+28]) << 8)
            var inst = Instrument()
            inst.setName(name)
            // Sample headers follow the declared instrument header (the size
            // field covers the envelope body but NOT the sample headers) —
            // 40 bytes each; this instrument's PCM follows them. The old walk
            // read the counts swapped and never skipped the PCM, desyncing
            // every later instrument.
            var sampleDataBytes = 0
            if numSamples > 0 {
                for s in 0..<numSamples {
                    let sHeader = offset + instSize + s * 40
                    guard sHeader + 40 <= data.count else { break }
                    let sLen      = xmUInt32(data, sHeader)
                    let loopStart = xmUInt32(data, sHeader+4)
                    let loopLen   = xmUInt32(data, sHeader+8)
                    let sampleType = data[sHeader + 14]
                    let is16bit    = (sampleType & 0x10) != 0
                    let loopType   = sampleType & 0x03  // 0=none, 1=forward, 2=ping-pong
                    let lenAdded   = is16bit ? sLen / 2 : sLen
                    var region = SampleRegion(offset: currentBankOffset, length: lenAdded)
                    if loopType > 0 && loopLen > 0 {
                        region.loopType   = loopType == 2 ? .pingPong : .classic
                        region.loopStart  = is16bit ? loopStart / 2 : loopStart
                        region.loopLength = is16bit ? loopLen   / 2 : loopLen
                    }
                    inst.addRegion(region)
                    currentBankOffset += lenAdded
                    sampleDataBytes += sLen
                }
            }
            // Next instrument: past this header, its sample headers and PCM.
            offset += instSize + numSamples * 40 + sampleDataBytes
            instrumentMap[i] = inst
        }
        return instrumentMap
    }
    
    private func parseITInstruments(data: Data) -> [Int: Instrument] {
        var instrumentMap = [Int: Instrument]()
        guard data.count > 34 else { return instrumentMap }
        let numInst    = Int(data[32]) | (Int(data[33]) << 8)
        let numSamples = data.count > 36 ? (Int(data[34]) | (Int(data[35]) << 8)) : 0
        guard numInst > 0 else { return instrumentMap }

        let numOrders = Int(data[40]) | (Int(data[41]) << 8)
        var tableOffset = 192 + numOrders

        for i in 1...numInst {
            guard tableOffset + 4 <= data.count else { break }
            let paraPtr = Int(data[tableOffset]) | (Int(data[tableOffset+1]) << 8) | (Int(data[tableOffset+2]) << 16) | (Int(data[tableOffset+3]) << 24)
            tableOffset += 4
            var inst = Instrument()
            if paraPtr > 0 && paraPtr + 32 <= data.count {
                let nameRange = paraPtr + 4 ..< min(paraPtr + 4 + 26, data.count)
                let nameStr = String(data: data[nameRange], encoding: .isoLatin1)?
                    .replacingOccurrences(of: "\0", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    ?? "IT Inst \(i)"
                inst.setName(nameStr)
                inst.defaultVolume = data.count > paraPtr + 17
                    ? Float(data[paraPtr + 17]) / 64.0 : 1.0
            } else {
                inst.setName("IT Inst \(i)")
            }
            instrumentMap[i] = inst
        }

        var sampleTable: [Int] = []
        for _ in 0..<numSamples {
            guard tableOffset + 4 <= data.count else { break }
            let sp = Int(data[tableOffset]) | (Int(data[tableOffset+1]) << 8) | (Int(data[tableOffset+2]) << 16) | (Int(data[tableOffset+3]) << 24)
            sampleTable.append(sp)
            tableOffset += 4
        }

        var currentBankOffset = 0
        for (idx, sp) in sampleTable.enumerated() {
            guard sp + 80 <= data.count else { continue }
            let sLen = Int(data[sp + 16]) | (Int(data[sp+17]) << 8) |
                       (Int(data[sp+18]) << 16) | (Int(data[sp+19]) << 24)
            let flags = data[sp + 14]
            let is16Bit = (flags & 0x02) != 0
            let lenAdded = is16Bit ? sLen / 2 : sLen
            let instID = idx + 1
            if var inst = instrumentMap[instID] {
                inst.addRegion(SampleRegion(offset: currentBankOffset, length: lenAdded))
                instrumentMap[instID] = inst
            }
            currentBankOffset += lenAdded
        }
        return instrumentMap
    }

    public func parseMetadata(from url: URL) -> (orderList: [Int], songLength: Int) {
        guard let data = try? Data(contentsOf: url), data.count >= 1084 else { return ([0], 1) }
        let format = detectFormat(data: data)
        // Order entries clamp to 0..<100 — the engine's event slab stores only
        // 100 patterns, and an unclamped file byte would flow into
        // EngineSharedState.currentPattern and out-of-bounds UI slab indices.
        if format == .xm {
            let len = Int(data[64]) | (Int(data[65]) << 8)
            var orders: [Int] = []
            for i in 0..<min(256, len) { orders.append(Int(data[80 + i]).clamped(to: 0...99)) }
            // Floor the length at 1 like the MOD branch below, so an XM
            // header claiming zero orders still yields songLength ≥ 1.
            return (orders, max(1, len))
        }
        let songLength = max(1, Int(data[950]))
        var orderList: [Int] = []
        for i in 0..<128 { orderList.append(Int(data[952 + i]).clamped(to: 0...99)) }
        return (orderList, songLength)
    }

    public func createSnapshot(from url: URL) throws -> [TrackerEvent] {
        let fileData = try Data(contentsOf: url)
        let format = detectFormat(data: fileData)
        if format == .xm { return try parseXMPatterns(data: fileData) }
        // Honest rejection (V16-3): only MOD has a decoder below — an .it or
        // undetected file used to fall into the MOD row reader and yield
        // garbage events for direct API callers. The UI refuses these formats
        // before calling; the throw gives the API the same contract.
        guard format == .mod else {
            throw TranspilerError.unsupportedFormat(format == .it ? "IT" : "unrecognised-format")
        }
        var rowMap = [TrackerEvent](repeating: TrackerEvent.empty, count: kMaxChannels * 64 * 100)
        guard fileData.count >= 1084 else { return rowMap }
        
        let magic = String(data: fileData[1080..<1084], encoding: .ascii) ?? ""
        let modChannels: Int
        switch magic {
        case "6CHN": modChannels = 6
        case "8CHN": modChannels = 8
        default:     modChannels = 4
        }
        
        let patternStart = 1084
        let _ = max(1, Int(fileData[950]))  // songLength — used by parseMetadata, not needed here
        var maxPattern = 0
        for i in 0..<128 { if 952 + i < fileData.count { let pat = Int(fileData[952 + i]) & 0x7F; if pat > maxPattern { maxPattern = pat } } }
        
        let rowStride = modChannels * 4
        let patternSize = 64 * rowStride
        
        for p in 0...maxPattern {
            let patternOffset = patternStart + (p * patternSize)
            guard fileData.count >= patternOffset + patternSize else { break }
            for row in 0..<64 {
                let absRow = (p * 64) + row
                // maxPattern is an order-table byte masked to 0x7F (up to 127)
                // while rowMap holds only 100 patterns: rows past the slab are
                // skipped (XM parity) so the write below stays in bounds —
                // absRow only grows, so this breaks every later pattern's row
                // loop too.
                guard absRow < 64 * 100 else { break }
                for channel in 0..<modChannels {
                    let cellOffset = patternOffset + (row * rowStride) + (channel * 4)
                    let b1 = Int(fileData[cellOffset]), b2 = Int(fileData[cellOffset + 1]), b3 = Int(fileData[cellOffset + 2]), b4 = Int(fileData[cellOffset + 3])
                    let instrument = UInt8((b1 & 0xF0) | ((b3 & 0xF0) >> 4))
                    let period = ((b1 & 0x0F) << 8) | b2
                    let effect = UInt8(b3 & 0x0F), param = UInt8(b4)
                    var type: TrackerEventType = .empty, v1: Float = 0, v2: Float = -1.0
                    if period > 0 { v1 = Float(7093789.2 / Double(period * 2)); type = .noteOn }

                    if type == .empty && effect == 0 && param == 0 && instrument == 0 { continue }
                    // Pattern effects: store in effectCommand/effectParam only.
                    // Do NOT overwrite type if there's a note — let the render block
                    // handle both the note trigger AND the pattern effect via effectCommand.
                    if effect == 0x0B && type != .noteOn { type = .patternJump; v1 = Float(param) }
                    else if effect == 0x0D && type != .noteOn { type = .patternBreak; v1 = Float((param >> 4) * 10 + (param & 0x0F)) }
                    else if effect == 0x0C {
                        if type == .noteOn {
                            // Note + volume: keep the note, pass volume via value2
                            v2 = MADParser.clampedVolumeLevel(Int(param))
                        } else {
                            // Volume-only command
                            type = .setVolume; v1 = MADParser.clampedVolumeLevel(Int(param))
                        }
                    }

                    rowMap[absRow * kMaxChannels + channel] = TrackerEvent(type: type, channel: UInt8(channel), instrument: instrument, value1: v1, value2: v2, effectCommand: effect, effectParam: param)
                }
            }
        }
        return rowMap
    }
    
    private func parseXMPatterns(data: Data) throws -> [TrackerEvent] {
        var rowMap = [TrackerEvent](repeating: TrackerEvent.empty, count: kMaxChannels * 64 * 100)
        // Shared header decode — channel/pattern/header-size offsets live in
        // xmHeader(in:), not here.
        guard let header = xmHeader(in: data) else { return rowMap }
        var offset = 60 + header.headerSize
        let xmChannels = min(header.channels, kMaxChannels) // Clamp to our max
        for p in 0..<header.patterns {
            guard offset + 9 <= data.count else { break }
            // XM pattern header: 4-byte LE header length
            let headerLen = Int(data[offset]) | (Int(data[offset+1]) << 8) | (Int(data[offset+2]) << 16) | (Int(data[offset+3]) << 24)
            let numRows = Int(data[offset + 5]) | (Int(data[offset + 6]) << 8)
            let packedSize = Int(data[offset + 7]) | (Int(data[offset + 8]) << 8)
            offset += headerLen
            if packedSize > 0 {
                let startOffset = offset
                let actualRows = min(numRows, 64) // Clamp to 64 for our slab
                for row in 0..<actualRows {
                    let absRow = (p * 64) + row
                    // numPatterns is an unvalidated 16-bit header field while
                    // rowMap holds only 100 patterns: rows past the slab are
                    // skipped (MADParser parity) so the write below stays in
                    // bounds — absRow only grows, so this breaks every later
                    // pattern's row loop too.
                    guard absRow < 64 * 100 else { break }
                    for ch in 0..<xmChannels {
                        guard offset < startOffset + packedSize else { break }
                        guard offset < data.count else { break }
                        let b = data[offset]; offset += 1
                        var note: UInt8 = 0, inst: UInt8 = 0, vol: UInt8 = 0, cmd: UInt8 = 0, param: UInt8 = 0
                        if b & 0x80 != 0 {
                            if b & 0x01 != 0 { guard offset < data.count else { break }; note = data[offset]; offset += 1 }
                            if b & 0x02 != 0 { guard offset < data.count else { break }; inst = data[offset]; offset += 1 }
                            if b & 0x04 != 0 { guard offset < data.count else { break }; vol = data[offset]; offset += 1 }
                            if b & 0x08 != 0 { guard offset < data.count else { break }; cmd = data[offset]; offset += 1 }
                            if b & 0x10 != 0 { guard offset < data.count else { break }; param = data[offset]; offset += 1 }
                        } else {
                            guard offset + 4 <= data.count else { break }
                            note = b; inst = data[offset]; vol = data[offset+1]; cmd = data[offset+2]; param = data[offset+3]; offset += 4
                        }
                        // XM volume column (FT2 spec): 0x10-0x50 sets the channel
                        // volume to (byte - 0x10)/64; 0x00-0x0F is unused and the
                        // 0x60-0xFF command nibbles (volume/pan slides, vibrato,
                        // tone porta) are EFFECTS, not volumes — the old byte/64
                        // decode turned full volume 0x50 into velocity 1.25 and
                        // every effect byte into a bogus over-unity velocity.
                        // Anything else → -1, the engine's "no velocity" sentinel
                        // (trigger falls back to the instrument default volume).
                        let volValue: Float = (vol >= 0x10 && vol <= 0x50)
                            ? Float(vol - 0x10) / 64.0 : -1.0
                        if note >= 0x61 {
                            // Note byte 0x61 (97) is the FT2 key-off marker and
                            // FT2 treats every byte above 96 the same way, so all
                            // of 97…255 decode as .noteOff — a key-off row never
                            // reaches the .noteOn branch below, where it would
                            // re-trigger the voice at ~2217 Hz at the instrument
                            // default volume, and reserved bytes like 0xFF never
                            // get a frequency (the old `note < 0xFE` gate gave
                            // 0xFE/0xFF a zero frequency that the renderer's
                            // freqVal > 0 guard dropped before region(for:) —
                            // bytes 97…253 were the ones that got garbage
                            // frequencies).
                            // Note-off + effect-column Cxx (V14-1/V15-4 shared
                            // convention): the level rides the velocity slot —
                            // the vol column wins when it holds a real value,
                            // else the Cxx param fills in.
                            let offLevel: Float = volValue >= 0 ? volValue
                                : (cmd == 0x0C ? MADParser.clampedVolumeLevel(Int(param)) : -1.0)
                            rowMap[absRow * kMaxChannels + ch] = TrackerEvent(type: .noteOff, channel: UInt8(ch), instrument: inst, value1: 0, value2: offLevel, effectCommand: cmd, effectParam: param)
                        } else if note > 0 {
                            // Valid note bytes 1…96 only: frequency from the
                            // note number; the key-off branch above absorbs
                            // every byte ≥ 0x61.
                            // FT2 note convention (V18-2): XM note bytes are
                            // FT2 row numbers where C-0 is byte 1 — one below
                            // the MIDI note number the frequency math assumes,
                            // so every XM import played ~11 semitones flat.
                            // Apply the +11 transpose to sound in tune with
                            // MAD/MOD content. (External FT2 verification is
                            // still open; UAT 73 pins the corrected
                            // frequencies.)
                            let freq = 440.0 * pow(2.0, (Float(note) + 11.0 - 69.0) / 12.0)
                            // Effect-column Cxx on a note row (V15-4): the XM
                            // volume column is absent here, so the set-volume
                            // level used to be dropped. Carry it in the
                            // velocity slot under the same convention the
                            // MAD/MOD loaders use (the vol column wins when
                            // present); the command still rides
                            // effectCommand/effectParam verbatim.
                            let onLevel: Float = volValue >= 0 ? volValue
                                : (cmd == 0x0C ? MADParser.clampedVolumeLevel(Int(param)) : -1.0)
                            rowMap[absRow * kMaxChannels + ch] = TrackerEvent(type: .noteOn, channel: UInt8(ch), instrument: inst, value1: freq, value2: onLevel, effectCommand: cmd, effectParam: param)
                        } else if volValue >= 0 {
                            // Volume-column set with no note — the XM analogue of
                            // the MOD Cxx path: the level rides value1 and value2
                            // stays -1 (AudioRenderNode reads .setVolume from
                            // value1).
                            rowMap[absRow * kMaxChannels + ch] = TrackerEvent(type: .setVolume, channel: UInt8(ch), instrument: inst, value1: volValue, value2: -1.0, effectCommand: cmd, effectParam: param)
                        } else if cmd > 0 || param > 0 {
                            rowMap[absRow * kMaxChannels + ch] = TrackerEvent(type: .empty, channel: UInt8(ch), instrument: inst, value1: 0, value2: -1.0, effectCommand: cmd, effectParam: param)
                        }
                    }
                }
                // Ensure we advance past all packed data even if we didn't consume it all
                offset = startOffset + packedSize
            }
        }
        return rowMap
    }

    public func loadSamples(from url: URL, into engine: AudioEngine) throws {
        let fileData = try Data(contentsOf: url)
        let format = detectFormat(data: fileData)
        if format == .xm {
            try loadXMSamples(data: fileData, bank: engine.sampleBank)
            return
        }
        if format == .it {
            try loadITSamples(data: fileData, into: engine)
            return
        }
        try loadMODSamples(data: fileData, intoBank: engine.sampleBank)
    }

    /// Bank-only variant — no AudioEngine dependency; usable in tests and offline tools.
    public func loadSamples(from url: URL, intoBank bank: UnifiedSampleBank) throws {
        let fileData = try Data(contentsOf: url)
        let format = detectFormat(data: fileData)
        if format == .xm {
            try loadXMSamples(data: fileData, bank: bank)
            return
        }
        if format == .it {
            try loadITSamples(data: fileData, intoBank: bank)
            return
        }
        if format == .mod {
            try loadMODSamples(data: fileData, intoBank: bank)
        }
    }

    private func loadMODSamples(data fileData: Data, intoBank bank: UnifiedSampleBank) throws {
        guard fileData.count >= 1084 else { return }

        let magic = String(data: fileData[1080..<1084], encoding: .ascii) ?? ""
        let modChannels: Int
        switch magic {
        case "6CHN": modChannels = 6
        case "8CHN": modChannels = 8
        default:     modChannels = 4
        }

        var maxPattern = 0
        for i in 0..<128 { if 952 + i < fileData.count { let pat = Int(fileData[952 + i]) & 0x7F; if pat > maxPattern { maxPattern = pat } } }        
        let rowStride = modChannels * 4
        let patternSize = 64 * rowStride
        
        let sampleDataStart = 1084 + ((maxPattern + 1) * patternSize)
        var currentOffset = sampleDataStart
        var currentBankOffset = 0
        for i in 0..<31 {
            let headerOffset = 20 + (i * 30)
            guard headerOffset + 24 <= fileData.count else { break }
            let lengthInBytes = Int(UInt16(fileData[headerOffset + 22]) << 8 | UInt16(fileData[headerOffset + 23])) * 2
            
            if lengthInBytes > 0 && currentOffset < fileData.count {
                let actualLen = min(lengthInBytes, fileData.count - currentOffset)
                var floatData = [Float](repeating: 0.0, count: actualLen)
                fileData.withUnsafeBytes { rawBytes in
                    let src = rawBytes.baseAddress!.advanced(by: currentOffset).assumingMemoryBound(to: Int8.self)
                    vDSP_vflt8(src, 1, &floatData, 1, vDSP_Length(actualLen))
                }
                var scale: Float = 1.0 / 128.0
                floatData.withUnsafeMutableBufferPointer { buf in
                    vDSP_vsmul(buf.baseAddress!, 1, &scale, buf.baseAddress!, 1, vDSP_Length(actualLen))
                }
                bank.overwriteRegion(offset: currentBankOffset, data: floatData)
            }
            currentOffset += lengthInBytes
            currentBankOffset += lengthInBytes
        }
    }

    private func loadXMSamples(data: Data, bank: UnifiedSampleBank) throws {
        guard let header = xmHeader(in: data), header.instruments > 0 else { return }
        var offset = xmFirstInstrumentOffset(data, header: header)

        var currentBankOffset = 0
        for _ in 0..<header.instruments {
            // Same block shape parseXMInstruments walks: 4-byte size,
            // 22-byte name, type, 2-byte sample count, 4-byte sample-header
            // size (informational — real files write 40-byte headers).
            guard offset + 33 <= data.count else { break }
            let instrSize = xmUInt32(data, offset)
            guard instrSize >= 29 else { break }
            let numSamples = Int(data[offset+27]) | (Int(data[offset+28]) << 8)

            var sampleDataBytes = 0
            if numSamples > 0 {
                // Sample headers sit after the instrument header; the PCM for
                // all of this instrument's samples follows them. Loop points
                // ride the regions parseXMInstruments builds — the bank only
                // stores PCM here.
                var dataOffset = offset + instrSize + numSamples * 40
                for s in 0..<numSamples {
                    let sh = offset + instrSize + s * 40
                    guard sh + 40 <= data.count else { break }
                    let sampleLen  = xmUInt32(data, sh)
                    let sampleType = data[sh + 14]  // bit 4 = 16-bit, bits 0-1 = loop type
                    let is16bit    = (sampleType & 0x10) != 0
                    let lenAdded   = is16bit ? sampleLen / 2 : sampleLen

                    guard sampleLen > 0, dataOffset + sampleLen <= data.count else {
                        // Unreadable samples still occupy their declared bytes.
                        dataOffset += sampleLen
                        sampleDataBytes += sampleLen
                        currentBankOffset += lenAdded
                        continue
                    }

                    // XM delta decoding
                    var floatData: [Float]
                    if is16bit {
                        let count = sampleLen / 2
                        floatData = [Float](repeating: 0, count: count)
                        var acc: Int16 = 0
                        for j in 0..<count {
                            let lo = UInt16(data[dataOffset + j * 2])
                            let hi = UInt16(data[dataOffset + j * 2 + 1])
                            let raw = lo | (hi << 8)
                            let delta = Int16(bitPattern: raw)
                            acc = acc &+ delta
                            floatData[j] = Float(acc) / 32768.0
                        }
                    } else {
                        floatData = [Float](repeating: 0, count: sampleLen)
                        var acc: Int8 = 0
                        for j in 0..<sampleLen {
                            let delta = Int8(bitPattern: data[dataOffset + j])
                            acc = acc &+ delta
                            floatData[j] = Float(acc) / 128.0
                        }
                    }

                    bank.overwriteRegion(offset: currentBankOffset, data: floatData)
                    dataOffset += sampleLen
                    sampleDataBytes += sampleLen
                    currentBankOffset += lenAdded
                }
            }
            // Next instrument: past this header, its sample headers and PCM.
            offset += instrSize + numSamples * 40 + sampleDataBytes
        }
    }

    private func loadITSamples(data: Data, into engine: AudioEngine) throws {
        guard data.count > 40 else { return }
        let numInst    = data.count > 34 ? (Int(data[32]) | (Int(data[33]) << 8)) : 0
        let numSamples = data.count > 36 ? (Int(data[34]) | (Int(data[35]) << 8)) : 0
        let numOrders  = data.count > 42 ? (Int(data[40]) | (Int(data[41]) << 8)) : 0
        guard numSamples > 0 else { return }

        let sampleTableOffset = 192 + numOrders + numInst * 4
        var currentBankOffset = 0

        for s in 0..<numSamples {
            let ptrOff = sampleTableOffset + s * 4
            guard ptrOff + 4 <= data.count else { break }
            let sp = Int(data[ptrOff]) | (Int(data[ptrOff+1]) << 8) |
                     (Int(data[ptrOff+2]) << 16) | (Int(data[ptrOff+3]) << 24)
            guard sp > 0, sp + 80 <= data.count else { continue }

            let sLen     = Int(data[sp+16]) | (Int(data[sp+17]) << 8) |
                           (Int(data[sp+18]) << 16) | (Int(data[sp+19]) << 24)
            let flags    = data[sp + 14]
            let is16Bit  = (flags & 0x02) != 0
            let isSigned = (flags & 0x01) != 0
            let dataPtr  = Int(data[sp+72]) | (Int(data[sp+73]) << 8) |
                           (Int(data[sp+74]) << 16) | (Int(data[sp+75]) << 24)

            let lenAdded = is16Bit ? sLen / 2 : sLen

            guard sLen > 0, dataPtr > 0, dataPtr + sLen <= data.count else {
                currentBankOffset += lenAdded
                continue
            }

            var floatData: [Float]
            if is16Bit {
                let count = sLen / 2
                floatData = [Float](repeating: 0, count: count)
                for j in 0..<count {
                    let lo = UInt16(data[dataPtr + j * 2])
                    let hi = UInt16(data[dataPtr + j * 2 + 1])
                    let raw = lo | (hi << 8)
                    floatData[j] = isSigned
                        ? Float(Int16(bitPattern: raw)) / 32768.0
                        : Float(Int32(raw) - 32768) / 32768.0
                }
            } else {
                floatData = [Float](repeating: 0, count: sLen)
                for j in 0..<sLen {
                    let raw = data[dataPtr + j]
                    floatData[j] = isSigned
                        ? Float(Int8(bitPattern: raw)) / 128.0
                        : Float(Int16(raw) - 128) / 128.0
                }
            }

            engine.sampleBank.overwriteRegion(offset: currentBankOffset, data: floatData)
            currentBankOffset += lenAdded
        }
    }

    /// Bank-only IT loader — mirrors loadITSamples(data:into:engine:) without the AudioEngine dependency.
    private func loadITSamples(data: Data, intoBank bank: UnifiedSampleBank) throws {
        guard data.count > 40 else { return }
        let numInst    = data.count > 34 ? (Int(data[32]) | (Int(data[33]) << 8)) : 0
        let numSamples = data.count > 36 ? (Int(data[34]) | (Int(data[35]) << 8)) : 0
        let numOrders  = data.count > 42 ? (Int(data[40]) | (Int(data[41]) << 8)) : 0
        guard numSamples > 0 else { return }

        let sampleTableOffset = 192 + numOrders + numInst * 4
        var currentBankOffset = 0

        for s in 0..<numSamples {
            let ptrOff = sampleTableOffset + s * 4
            guard ptrOff + 4 <= data.count else { break }
            let sp = Int(data[ptrOff]) | (Int(data[ptrOff+1]) << 8) |
                     (Int(data[ptrOff+2]) << 16) | (Int(data[ptrOff+3]) << 24)
            guard sp > 0, sp + 80 <= data.count else { continue }

            let sLen     = Int(data[sp+16]) | (Int(data[sp+17]) << 8) |
                           (Int(data[sp+18]) << 16) | (Int(data[sp+19]) << 24)
            let flags    = data[sp + 14]
            let is16Bit  = (flags & 0x02) != 0
            let isSigned = (flags & 0x01) != 0
            let dataPtr  = Int(data[sp+72]) | (Int(data[sp+73]) << 8) |
                           (Int(data[sp+74]) << 16) | (Int(data[sp+75]) << 24)
            let lenAdded = is16Bit ? sLen / 2 : sLen

            guard sLen > 0, dataPtr > 0, dataPtr + sLen <= data.count else {
                currentBankOffset += lenAdded
                continue
            }

            var floatData: [Float]
            if is16Bit {
                let count = sLen / 2
                floatData = [Float](repeating: 0, count: count)
                for j in 0..<count {
                    let lo = UInt16(data[dataPtr + j * 2])
                    let hi = UInt16(data[dataPtr + j * 2 + 1])
                    let raw = lo | (hi << 8)
                    floatData[j] = isSigned
                        ? Float(Int16(bitPattern: raw)) / 32768.0
                        : Float(Int32(raw) - 32768) / 32768.0
                }
            } else {
                floatData = [Float](repeating: 0, count: sLen)
                for j in 0..<sLen {
                    let raw = data[dataPtr + j]
                    floatData[j] = isSigned
                        ? Float(Int8(bitPattern: raw)) / 128.0
                        : Float(Int16(raw) - 128) / 128.0
                }
            }
            bank.overwriteRegion(offset: currentBankOffset, data: floatData)
            currentBankOffset += lenAdded
        }
    }
}
