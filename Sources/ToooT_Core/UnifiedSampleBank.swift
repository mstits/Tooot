/*
 *  PROJECT ToooT (ToooT_Core)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 */

import Foundation
import Accelerate
import AVFoundation

/// Result of `UnifiedSampleBank.load(from:)` — everything the caller needs to
/// build a matching `SampleRegion` without re-reading the file. `frames` is
/// the CANONICAL frame count (after channel/srate conversion), i.e. the value
/// `SampleRegion.length` must carry; `offset` is the first Float slot written.
public struct SampleImport: Sendable {
    public let offset: Int
    public let frames: Int
    public let isStereo: Bool
    /// V4-4: the rate the canonical PCM was stored at — the project rate
    /// whenever a conversion happened, else the file's native rate. Feed it
    /// into `SampleRegion.naturalRateHz` so dispatch triggers through the
    /// content-rate basis instead of the legacy musical-Hz fallback.
    public let naturalRateHz: Float

    public init(offset: Int, frames: Int, isStereo: Bool, naturalRateHz: Float = 0) {
        self.offset = offset
        self.frames = frames
        self.isStereo = isStereo
        self.naturalRateHz = naturalRateHz
    }
}

public enum UnifiedSampleBankError: Error, LocalizedError {
    case emptyFile
    case bankExhausted
    case conversionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyFile:            "Sample file decoded to zero frames."
        case .bankExhausted:        "Sample bank exhausted — sample does not fit."
        case .conversionFailed(let why): "Sample rate/channel conversion failed: \(why)"
        }
    }
}

/// Defines a massive scale sample library bank mapped directly into Unified Memory Architecture (UMA).
/// Supports Stereo Interleaved samples for 2026 Professional Workflows.
public final class UnifiedSampleBank: @unchecked Sendable {

    /// Unsafe contiguous mutable pointer backing the 128MB UMA limit
    public let samplePointer: UnsafeMutablePointer<Float>
    public let totalSamples: Int

    /// Highest Float offset (exclusive) a parser may write via explicit offsets.
    /// The slab's upper half is reserved for `reserve(count:)` dynamic allocations
    /// (track freeze, recording, live synthesis); parsers loading project files
    /// must clamp against this limit so round-tripped samples are never
    /// overwritten by runtime traffic — or overflowed past the slab itself.
    public var parserCapacity: Int { totalSamples / 2 }

    /// Bump pointer for dynamic allocations (track freeze, recording, live sample synthesis).
    /// Parsers use explicit offsets so they never collide with `reserve(count:)`
    /// — but anything writing new content at runtime should go through this API.
    private var dynamicBase: Int = 0
    private let dynamicBaseLock = NSLock()

    public init(capacity: Int = 32_000_000) {
        self.totalSamples = capacity

        // Allocate contiguous float slab.
        self.samplePointer = .allocate(capacity: capacity)
        self.samplePointer.initialize(repeating: 0.0, count: capacity)
        // Parsers typically occupy the low half; reserve the upper half for dynamic writes
        // to keep round-trip-loaded samples stable across freeze/unfreeze cycles.
        self.dynamicBase = capacity / 2
    }

    deinit {
        samplePointer.deallocate()
    }

    public func overwriteRegion(offset: Int, data: [Float]) {
        guard offset + data.count <= totalSamples else { return }
        data.withUnsafeBufferPointer { buffer in
            if let base = buffer.baseAddress {
                vDSP_mmov(base, samplePointer.advanced(by: offset), vDSP_Length(data.count), 1, vDSP_Length(data.count), vDSP_Length(data.count))
            }
        }
    }

    /// Reserves `count` contiguous Float slots in the dynamic half of the bank.
    /// Returns the base offset, or `nil` if the bank is exhausted.
    public func reserve(count: Int) -> Int? {
        guard count > 0 else { return nil }
        dynamicBaseLock.lock()
        defer { dynamicBaseLock.unlock() }
        let start = dynamicBase
        let end   = start + count
        guard end <= totalSamples else { return nil }
        dynamicBase = end
        return start
    }
    
    /// Sample importer — decodes via `AVAudioFile` (handles WAV/AIFF/MP3/AAC/ALAC)
    /// into the bank's canonical PCM layout, converting sample rate when the
    /// file's native rate differs from the project rate.
    ///
    /// Bank convention (must match `SynthVoice`'s read paths):
    ///   • Mono source   → stored mono, one Float per frame; region length = frames.
    ///   • Wider sources → stored stereo-interleaved L/R, two Floats per frame;
    ///     region length = FRAMES (SynthVoice reads frame indices and scales by
    ///     two into the interleaved slots).
    /// Channel mapping uses the first two channels for multi-channel files
    /// (downmixed to stereo when a rate conversion is required); sources beyond
    /// stereo keep L = ch0, R = ch1.
    ///
    /// Allocation policy: `offset` defaults to `nil`, which routes the write
    /// through `reserve(count:)` so concurrent imports can never overlap or
    /// silently truncate each other. Pass an explicit offset only when the
    /// caller already owns that region.
    ///
    /// Returns a `SampleImport` whose `frames` is the canonical frame count —
    /// use it, NOT `AVAudioFile.length` (which is at the file's NATIVE rate),
    /// to build the region — and whose `naturalRateHz` is the rate that
    /// canonical PCM is stored at (V4-4).
    @discardableResult
    public func load(from url: URL,
                     offset: Int? = nil,
                     projectSampleRate: Double? = nil) async throws -> SampleImport {
        let file = try AVAudioFile(forReading: url)
        let srcFormat = file.processingFormat   // Float32, deinterleaved, native rate
        let srcFrames = AVAudioFrameCount(file.length)
        guard srcFrames > 0 else { throw UnifiedSampleBankError.emptyFile }

        let stereo     = srcFormat.channelCount > 1
        let srcRate    = srcFormat.sampleRate
        let targetRate = projectSampleRate ?? srcRate

        // Refuse absurdly large files BEFORE allocating the decode buffer.
        guard Int(srcFrames) * (stereo ? 2 : 1) <= totalSamples else {
            throw UnifiedSampleBankError.bankExhausted
        }

        guard let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: srcFrames) else {
            throw UnifiedSampleBankError.conversionFailed("cannot allocate decode buffer")
        }
        try file.read(into: srcBuffer)

        var outFrames: Int
        var lPtr: UnsafePointer<Float>
        var rPtr: UnsafePointer<Float>

        if targetRate == srcRate {
            // No rate conversion — the decoded buffer IS the canonical PCM.
            guard srcBuffer.frameLength > 0, let ch = srcBuffer.floatChannelData else {
                throw UnifiedSampleBankError.emptyFile
            }
            outFrames = Int(srcBuffer.frameLength)
            lPtr = UnsafePointer(ch[0])
            rPtr = UnsafePointer(stereo ? ch[1] : ch[0])
        } else {
            // Rate conversion via AVAudioConverter (one-shot: whole file in,
            // whole file out). Output channel count matches the bank
            // convention; multi-channel sources downmix in the converter.
            let dstChannels: AVAudioChannelCount = stereo ? 2 : 1
            guard let dstFormat = AVAudioFormat(standardFormatWithSampleRate: targetRate,
                                                channels: dstChannels),
                  let conv = AVAudioConverter(from: srcFormat, to: dstFormat) else {
                throw UnifiedSampleBankError.conversionFailed(
                    "no converter \(srcRate) Hz / \(srcFormat.channelCount)ch → \(targetRate) Hz")
            }
            let dstCapacity = AVAudioFrameCount((Double(srcFrames) * targetRate / srcRate).rounded(.up)) + 1024
            guard let dstBuffer = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: dstCapacity) else {
                throw UnifiedSampleBankError.conversionFailed("cannot allocate conversion buffer")
            }
            var delivered = false
            var convError: NSError?
            let status = conv.convert(to: dstBuffer, error: &convError) { _, outStatus in
                if delivered { outStatus.pointee = .endOfStream; return nil }
                delivered = true
                outStatus.pointee = .haveData
                return srcBuffer
            }
            if let convError {
                throw UnifiedSampleBankError.conversionFailed(convError.localizedDescription)
            }
            guard status != .error, dstBuffer.frameLength > 0, let ch = dstBuffer.floatChannelData else {
                throw UnifiedSampleBankError.conversionFailed("converter produced no audio (status \(status.rawValue))")
            }
            outFrames = Int(dstBuffer.frameLength)
            lPtr = UnsafePointer(ch[0])
            rPtr = UnsafePointer(stereo ? ch[1] : ch[0])
        }

        let floatsPerFrame = stereo ? 2 : 1
        let totalFloats = outFrames * floatsPerFrame

        let dstOffset: Int
        if let offset {
            guard offset >= 0, offset + totalFloats <= totalSamples else {
                throw UnifiedSampleBankError.bankExhausted
            }
            dstOffset = offset
        } else {
            guard let reserved = reserve(count: totalFloats) else {
                throw UnifiedSampleBankError.bankExhausted
            }
            dstOffset = reserved
        }

        let dst = samplePointer.advanced(by: dstOffset)
        if stereo {
            for i in 0..<outFrames {
                dst[i * 2]     = lPtr[i]
                dst[i * 2 + 1] = rPtr[i]
            }
        } else {
            memcpy(dst, lPtr, outFrames * MemoryLayout<Float>.size)
        }

        // V4-4: the PCM above is canonical at `targetRate` — the project rate
        // when a conversion ran, else the file's own rate — so that is the
        // content rate the matching region must carry.
        return SampleImport(offset: dstOffset, frames: outFrames, isStereo: stereo,
                            naturalRateHz: Float(targetRate))
    }
}
