/*
 *  PROJECT ToooT (ToooT_Plugins)
 *  Mastering utilities for WAV export: TPDF dither, bit-depth quantization,
 *  loudness normalization.
 *
 *  These functions run offline (not on the render thread) — they trade allocation
 *  freedom for mastering-grade quality: TPDF dither for bit-depth reduction,
 *  two-pass LUFS normalization (measure → compute gain → apply + true-peak
 *  touch-up soft clip), and final quantization to the target PCM bit depth.
 */

import Foundation
import Accelerate
import ToooT_Core

public enum MasteringExport {

    // MARK: - Dither

    public enum DitherMode: Sendable {
        case none
        /// Rectangular dither: uniform noise in ±½ LSB. Simplest, slight audible noise.
        case rectangular
        /// Triangular PDF (convolution of two rectangular): ±1 LSB total span.
        /// Industry-standard default for 24→16-bit reduction.
        case tpdf
    }

    /// Applies dither to a pair of Float buffers in preparation for bit-depth reduction.
    /// `bits` is the target PCM bit depth (16 or 24). 1 LSB at N bits (bipolar,
    /// full scale = 1.0) is 1 / 2^(N-1).
    ///
    /// Amplitudes follow the standard definitions:
    ///   • rectangular: uniform in ±½ LSB.
    ///   • TPDF: the SUM of two independent ±½ LSB rectangular noises — a
    ///     triangular distribution spanning ±1 LSB total, zero mean. That 2-LSB
    ///     peak-to-peak width is what fully decorrelates the quantization error
    ///     (a ±½ LSB TPDF, as shipped previously, does not).
    ///
    /// This is a destructive in-place op; caller owns the buffers.
    public static func applyDither(bufferL: UnsafeMutablePointer<Float>,
                                   bufferR: UnsafeMutablePointer<Float>,
                                   frames: Int,
                                   bits: Int,
                                   mode: DitherMode) {
        guard mode != .none, bits > 0, bits < 32 else { return }
        let lsb = 1.0 / powf(2.0, Float(bits - 1))   // 1 LSB in normalized float
        let halfLSB = lsb * 0.5
        switch mode {
        case .none: break
        case .rectangular:
            for i in 0..<frames {
                bufferL[i] += Float.random(in: -halfLSB...halfLSB)
                bufferR[i] += Float.random(in: -halfLSB...halfLSB)
            }
        case .tpdf:
            // TPDF = sum of two independent rectangular noises, each ±½ LSB.
            // Yields a triangular distribution across ±1 LSB, zero mean.
            for i in 0..<frames {
                let n1 = Float.random(in: -halfLSB...halfLSB)
                let n2 = Float.random(in: -halfLSB...halfLSB)
                bufferL[i] += n1 + n2
                let m1 = Float.random(in: -halfLSB...halfLSB)
                let m2 = Float.random(in: -halfLSB...halfLSB)
                bufferR[i] += m1 + m2
            }
        }
    }

    // MARK: - Bit-depth quantization

    /// Quantizes stereo Float buffers to signed little-endian PCM at `bits`
    /// (16 or 24) and returns interleaved PCM bytes (L, R, L, R, …) plus the
    /// bytes per interleaved frame, ready for a WAV writer.
    ///
    /// Call AFTER `applyDither(bits:)` — dither decorrelates the quantization
    /// error this step introduces. Values are hard-clipped to the target range:
    /// 16-bit → [−32768, 32767], 24-bit → [−8388608, 8388607].
    ///
    /// HOST CONTRACT (AudioHost.exportAudio — file lives outside dsp's package):
    /// WIRED IN. When `ExportOptions.ditherBits` is 16 or 24, the export path
    /// dithers first (applyDither) and then calls this and writes the returned
    /// interleaved little-endian PCM behind a canonical 44-byte WAVE header —
    /// dither THEN quantize, so the dither noise is rounded away with the
    /// target word length instead of being preserved bit-exact in a float
    /// file. Any other `ditherBits` (including 32) keeps the 32-bit float
    /// writer, where applyDither is intentionally inert (its guard rejects
    /// bits ≥ 32).
    public static func quantize(bufferL: UnsafePointer<Float>,
                                bufferR: UnsafePointer<Float>,
                                frames: Int,
                                bits: Int) -> (pcm: [UInt8], bytesPerFrame: Int) {
        precondition(bits == 16 || bits == 24, "quantize supports 16- or 24-bit PCM")
        let bytesPerSample = bits / 8
        let bytesPerFrame = bytesPerSample * 2
        var pcm = [UInt8](repeating: 0, count: frames * bytesPerFrame)

        func write(_ value: Float, _ dst: UnsafeMutableRawPointer) {
            if bits == 16 {
                var s = Int32((value * 32768.0).rounded())
                s = max(-32768, min(32767, s))
                dst.storeBytes(of: UInt16(truncatingIfNeeded: s), as: UInt16.self)
            } else {
                var s = Int32((value * 8388608.0).rounded())
                s = max(-8388608, min(8388607, s))
                // 24-bit little-endian: low byte first.
                let u = UInt32(bitPattern: s)
                dst.storeBytes(of: UInt8(truncatingIfNeeded: u), as: UInt8.self)
                (dst + 1).storeBytes(of: UInt8(truncatingIfNeeded: u >> 8), as: UInt8.self)
                (dst + 2).storeBytes(of: UInt8(truncatingIfNeeded: u >> 16), as: UInt8.self)
            }
        }

        pcm.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            for i in 0..<frames {
                write(bufferL[i], base.advanced(by: i * bytesPerFrame))
                write(bufferR[i], base.advanced(by: i * bytesPerFrame + bytesPerSample))
            }
        }
        return (pcm, bytesPerFrame)
    }

    // MARK: - Loudness normalization

    public struct LoudnessTarget: Sendable {
        public let name:           String
        public let integratedLUFS: Float
        public let truePeakCeiling: Float   // dBTP; e.g. -1.0 for streaming

        public static let spotify      = LoudnessTarget(name: "Spotify",      integratedLUFS: -14, truePeakCeiling: -1.0)
        public static let appleMusic   = LoudnessTarget(name: "Apple Music",  integratedLUFS: -16, truePeakCeiling: -1.0)
        public static let youtube      = LoudnessTarget(name: "YouTube",      integratedLUFS: -14, truePeakCeiling: -1.0)
        public static let ebuR128      = LoudnessTarget(name: "EBU R128",     integratedLUFS: -23, truePeakCeiling: -1.0)
        public static let amazonMusic  = LoudnessTarget(name: "Amazon Music", integratedLUFS: -14, truePeakCeiling: -2.0)
    }

    public struct LoudnessReport: Sendable {
        public let measuredLUFS: Float
        public let measuredTruePeak: Float
        public let gainApplied:   Float        // linear multiplier
        public let clippedSamples: Int         // > 0 means limiter engaged
    }

    /// Two-pass loudness normalization:
    ///   1. Measure integrated LUFS + true-peak over the full buffer via MasterMeter.
    ///   2. Skip everything below (gain budget): material at or below the
    ///      −70 LUFS silence floor gets unity gain — see the check inline.
    ///   3. Compute gain so measured LUFS → `target.integratedLUFS`.
    ///   4. Reduce gain if it would push true-peak above `target.truePeakCeiling`.
    ///   5. Apply gain (vDSP_vsmul) + soft-clip any remaining overs at the ceiling.
    ///
    /// Returns a report so the caller can show the user what happened.
    public static func normalizeLoudness(bufferL: UnsafeMutablePointer<Float>,
                                         bufferR: UnsafeMutablePointer<Float>,
                                         frames: Int,
                                         sampleRate: Double,
                                         target: LoudnessTarget) -> LoudnessReport {
        // Pass 1: measure.
        let meter = MasterMeter()
        meter.reset()
        meter.process(stereoL: bufferL, stereoR: bufferR, frames: frames, sampleRate: sampleRate)

        let measuredLUFS = meter.integratedLUFS
        let measuredTP   = meter.truePeak

        // Gain budget — the silence-floor check. At or below MasterMeter's
        // −70 LUFS floor the measurement is not loudness: the BS.1770-4
        // absolute gate admits nothing quieter, so the value is silence (or
        // noise below the gate). Normalizing from the floor would compute
        // target − measured ≥ +56 dB at the −14 LUFS targets and amplify the
        // noise floor instead of the program. Skip the gain entirely — unity
        // gain, nothing to soft-clip — and report the measurement so the
        // caller can surface "too quiet to normalize".
        if measuredLUFS <= MasterMeter.silenceFloorLUFS {
            return LoudnessReport(
                measuredLUFS:     measuredLUFS,
                measuredTruePeak: measuredTP,
                gainApplied:      1.0,
                clippedSamples:   0
            )
        }

        // Compute the gain required to hit the integrated-LUFS target.
        //   gainDB = target.integratedLUFS - measuredLUFS
        //   lufsGain = 10^(gainDB / 20)
        var gainDB = target.integratedLUFS - measuredLUFS

        // Apply the true-peak ceiling. If measured true-peak × lufsGain > ceilingLinear,
        // reduce gain so the output tops out at the ceiling.
        let ceilingLinear = powf(10.0, target.truePeakCeiling / 20.0)
        let lufsGainLinear = powf(10.0, gainDB / 20.0)
        if measuredTP * lufsGainLinear > ceilingLinear {
            // Prefer ceiling over hitting LUFS target exactly — you can go quieter than
            // your target but you can't go louder than the ceiling without distortion.
            let maxGainLinear = ceilingLinear / max(measuredTP, 1e-6)
            gainDB = 20.0 * log10f(maxGainLinear)
        }

        var gain = powf(10.0, gainDB / 20.0)
        vDSP_vsmul(bufferL, 1, &gain, bufferL, 1, vDSP_Length(frames))
        vDSP_vsmul(bufferR, 1, &gain, bufferR, 1, vDSP_Length(frames))

        // Touch-up: soft-knee compression into a hard clamp at the ceiling.
        // The previous curve, y = c + c·tanh((|x| − c)/c), was C¹ at the knee
        // but asymptoted at 2c (+6 dB) — it broke the ceiling guarantee. A
        // curve that enters at (c, c) with slope 1 and stays ≤ c cannot exist,
        // so the knee starts BELOW the ceiling: for |x| in [k, c] with
        // k = 0.9·c the output rides a cubic Hermite segment
        //     y = c − (c − k)·(2v² − v³),   v = (c − |x|)/(c − k)
        // with f(v) = 2v² − v³ giving f(1) = 1, f'(1) = 1 (slope-1 join with
        // the untouched region at the knee) and f(0) = 0, f'(0) = 0 (slope-0
        // join with the hard clamp at the ceiling) — C¹ at BOTH boundaries,
        // monotone (f' = v(4 − 3v) > 0 on (0,1]) and bounded in [k, c].
        // Anything still above the ceiling hard-clamps to ±c. Clicks come
        // from discontinuities, not kinks — this curve has neither.
        let kneeStart = ceilingLinear * 0.9
        let kneeWidth = ceilingLinear - kneeStart
        func softClip(_ x: Float) -> (Float, Bool) {
            let ax = abs(x)
            guard ax > kneeStart else { return (x, false) }
            if ax >= ceilingLinear { return (copysignf(ceilingLinear, x), true) }
            let v = (ceilingLinear - ax) / kneeWidth        // 1 at knee, 0 at ceiling
            let f = 2 * v * v - v * v * v
            return (copysignf(ceilingLinear - kneeWidth * f, x), true)
        }
        var clipped = 0
        for i in 0..<frames {
            let (yl, hit) = softClip(bufferL[i])
            if hit { bufferL[i] = yl; clipped += 1 }
            let (yr, hitR) = softClip(bufferR[i])
            if hitR { bufferR[i] = yr; clipped += 1 }
        }

        return LoudnessReport(
            measuredLUFS:     measuredLUFS,
            measuredTruePeak: measuredTP,
            gainApplied:      gain,
            clippedSamples:   clipped
        )
    }
}
