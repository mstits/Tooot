/*
 *  PROJECT ToooT (ToooT_Plugins)
 *  MaskingAnalyzer — offline frequency-masking analysis using vDSP.
 *
 *  Workflow:
 *    1. Caller freezes each channel to PCM (existing `AudioHost.freezeChannel`).
 *    2. Calls `analyze(channels:)` with the frozen PCM list.
 *    3. Receives a ranked `[MaskingSuggestion]` list — each describes a
 *       channel that's masking another in a specific frequency band, with
 *       a recommended dB cut applied via `LinearPhaseEQ`.
 *
 *  Algorithm (per band, per pair (a, b) where a covers b):
 *    • Compute the mean energy in band over the full track for both A and B.
 *    • If A's energy exceeds B's by ≥ `maskingThresholdDB` AND B is above
 *      the noise floor, A is masking B in that band.
 *    • Recommended cut on A is min((A-B)/2, maxCutDB) — half the masking
 *      ratio, capped so we never propose more than 6 dB of attenuation.
 *
 *  This is deterministic frequency analysis, not "AI" — but it ships a real
 *  pre-mix sanity check that pro engineers do by ear in five minutes per song.
 *
 *  RT safety: this entire module runs offline on a background `Task` /
 *  `actor`. Never call into it from the audio render thread.
 */

import Foundation
import Accelerate
import ToooT_Core

public struct MaskingSuggestion: Sendable, Hashable {
    /// Channel index to apply the EQ cut to.
    public let maskedChannel: Int
    /// Channel that's doing the masking — surfaced for the UI so the user
    /// understands which track is the trouble source.
    public let maskingChannel: Int
    /// Centre frequency of the band (matches `LinearPhaseEQ` bands).
    public let bandCenterHz: Float
    /// Band index in the analyzer's band table — same indexing as
    /// `LinearPhaseEQ.setMasterEQBand(_:dB:)`.
    public let bandIndex: Int
    /// Recommended attenuation in dB. Negative = cut.
    public let suggestedDB: Float
    /// 0…1 confidence, weighted by how much of the track exhibits the mask.
    public let confidence: Float
}

public actor MaskingAnalyzer {

    /// Frozen PCM for one channel handed to the analyzer.
    public struct ChannelPCM: Sendable {
        public let channel: Int
        public let samples: [Float]   // mono mix of L+R
        public let sampleRate: Double
        public init(channel: Int, samples: [Float], sampleRate: Double) {
            self.channel = channel; self.samples = samples; self.sampleRate = sampleRate
        }
    }

    public struct Config: Sendable {
        public var windowSize: Int       = 4096
        public var hopSize: Int          = 2048
        public var maskingThresholdDB: Float = 6.0
        public var noiseFloorDB: Float   = -50.0
        public var maxCutDB: Float       = 6.0
        public var bandCentersHz: [Float] = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
        public init() {}
    }

    private let config: Config
    private var fftSetup: vDSP.FFT<DSPSplitComplex>?
    private let log2n: vDSP_Length

    public init(config: Config = Config()) {
        self.config = config
        let n = config.windowSize
        precondition(n > 0 && (n & (n - 1)) == 0, "window size must be power of 2")
        self.log2n = vDSP_Length(log2(Double(n)))
        self.fftSetup = vDSP.FFT(log2n: log2n, radix: .radix2, ofType: DSPSplitComplex.self)
    }

    public func analyze(channels: [ChannelPCM]) -> [MaskingSuggestion] {
        guard channels.count >= 2 else { return [] }
        let n = config.windowSize
        let hop = config.hopSize
        guard let fft = fftSetup else { return [] }

        // Per channel, per band, accumulate energy across windows then average.
        let bands = config.bandCentersHz.count
        var meanEnergyDB: [[Float]] = Array(
            repeating: Array(repeating: -120, count: bands),
            count: channels.count
        )

        // Hann window — pre-compute once.
        var hann = [Float](repeating: 0, count: n)
        vDSP_hann_window(&hann, vDSP_Length(n), Int32(vDSP_HANN_DENORM))

        // Per-channel FFT: produce a [windowCount, bandCount] grid of band energies.
        for (chIdx, ch) in channels.enumerated() {
            let s = ch.samples
            guard s.count >= n else { continue }
            let windows = max(1, (s.count - n) / hop + 1)
            var bandSum = Array(repeating: Float(0), count: bands)
            var bandCount = 0

            // Scratch buffers for FFT
            var realIn = [Float](repeating: 0, count: n)
            var realOut = [Float](repeating: 0, count: n / 2)
            var imagOut = [Float](repeating: 0, count: n / 2)

            for w in 0..<windows {
                let off = w * hop
                guard off + n <= s.count else { break }
                // Copy windowed slice into realIn.
                s.withUnsafeBufferPointer { sp in
                    vDSP_vmul(sp.baseAddress!.advanced(by: off), 1,
                              hann, 1, &realIn, 1, vDSP_Length(n))
                }
                // Real → split-complex via vDSP_ctoz (interleaved trick).
                realIn.withUnsafeBufferPointer { rp in
                    rp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { cp in
                        realOut.withUnsafeMutableBufferPointer { ro in
                            imagOut.withUnsafeMutableBufferPointer { io in
                                var split = DSPSplitComplex(realp: ro.baseAddress!,
                                                            imagp: io.baseAddress!)
                                vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(n / 2))
                                fft.forward(input: split, output: &split)
                                // Magnitude squared — vDSP_zvmags writes to a real buffer.
                                var mags = [Float](repeating: 0, count: n / 2)
                                vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(n / 2))
                                // Bin the bands.
                                for (bi, fc) in config.bandCentersHz.enumerated() {
                                    let (lo, hi) = bandEdges(centerHz: fc, sampleRate: ch.sampleRate, n: n)
                                    var sum: Float = 0
                                    let lower = max(0, lo)
                                    let upper = min(n / 2 - 1, hi)
                                    if upper >= lower {
                                        for k in lower...upper { sum += mags[k] }
                                        let avg = sum / Float(max(1, upper - lower + 1))
                                        bandSum[bi] += avg
                                    }
                                }
                                bandCount += 1
                            }
                        }
                    }
                }
            }
            for b in 0..<bands {
                let avg = bandCount > 0 ? bandSum[b] / Float(bandCount) : 0
                meanEnergyDB[chIdx][b] = avg > 1e-12 ? 10 * log10(avg) : -120
            }
        }

        // Pair-wise masking detection.
        var suggestions: [MaskingSuggestion] = []
        for ai in 0..<channels.count {
            for bi in 0..<channels.count where ai != bi {
                for band in 0..<bands {
                    let aDB = meanEnergyDB[ai][band]
                    let bDB = meanEnergyDB[bi][band]
                    if bDB < config.noiseFloorDB { continue }
                    let diff = aDB - bDB
                    if diff < config.maskingThresholdDB { continue }
                    let cut = -min(diff / 2, config.maxCutDB)
                    let confidence = min(1.0, (diff - config.maskingThresholdDB) / 18.0)
                    suggestions.append(MaskingSuggestion(
                        maskedChannel: channels[bi].channel,
                        maskingChannel: channels[ai].channel,
                        bandCenterHz: config.bandCentersHz[band],
                        bandIndex: band,
                        suggestedDB: cut,
                        confidence: max(0.05, confidence)
                    ))
                }
            }
        }
        // Strongest masking first.
        suggestions.sort { $0.confidence > $1.confidence }
        return suggestions
    }

    /// Inclusive bin range covering one octave around `centerHz`.
    private func bandEdges(centerHz: Float, sampleRate: Double, n: Int) -> (Int, Int) {
        let lo = centerHz / sqrt(2)
        let hi = centerHz * sqrt(2)
        let binHz = Float(sampleRate) / Float(n)
        return (Int((lo / binHz).rounded(.down)),
                Int((hi / binHz).rounded(.up)))
    }
}
