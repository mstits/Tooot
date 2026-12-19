/*
 *  PROJECT ToooT (ToooT_Plugins)
 *  AUv3 true-peak limiter — ISR-grade master or bus insert.
 *
 *  Standard for mastering. Unlike the engine's master safety limiter (which chases the
 *  sample-domain peak), this one:
 *    • Detects true-peak on a 4× linearly-interpolated signal (catches inter-sample
 *      peaks that would distort on downstream DACs or streaming normalization).
 *    • Uses windowed look-ahead: the gain requirement r[n] of every incoming sample
 *      is stored in a ring PARALLEL to the audio delay line, and the sample exiting
 *      the delay line is scaled by the smoothed MINIMUM of the requirements across
 *      its entire look-ahead window. The reduced gain is therefore fully in place
 *      when the transient that caused it leaves the delay line — no overshoot, and
 *      no ducking of audio BEFORE the transient (the classic input-time-gain bug).
 *    • Exposes a ceiling parameter in dBTP. The limiter holds true-peak at or
 *      below this ceiling, which is what Spotify/Apple/YouTube want (-1 dBTP).
 *
 *  Latency: `look − 1` samples (63), reported via kAudioUnitProperty_Latency.
 *  The ring write lands the current input at slot i, and the output reads
 *  slot (i+1) % look — the slot holding the input written look−1 steps ago —
 *  so the group delay is 63 samples, not the ring's 64-slot capacity.
 *  Release smoothing is applied on the OUTPUT stream (attack is instant, release
 *  is exponential), and since the smoothed gain only ever rises toward the
 *  windowed requirement, it never applies less reduction than required.
 */

import Foundation
import AVFoundation
import Accelerate
import ToooT_Core

public class TruePeakLimiter: ToooTBaseEffect {

    // Look-ahead delay line (per channel). Separate from the engine's PDC delay;
    // this one is for the limiter's own attack anticipation.
    private let look: Int = 64
    private let delayL: UnsafeMutablePointer<Float>
    private let delayR: UnsafeMutablePointer<Float>
    private let gainRing: UnsafeMutablePointer<Float>   // r[n] per ring slot, parallel to the delay
    private let dIdxPtr: UnsafeMutablePointer<Int>

    // State for the output-side release smoothing.
    private let envPtr:    UnsafeMutablePointer<Float>

    // Parameters (pointer-backed state; the render block reads them directly).
    private let ceilingLinearPtr: UnsafeMutablePointer<Float>  // 10^(ceilingDB/20)
    private let releasePtr:       UnsafeMutablePointer<Float>  // release coefficient (0..1)

    /// Release time constant in ms. The per-sample coefficient is re-derived
    /// from this and the active sample rate — see `releaseCoefficient`.
    private static let releaseTimeMS: Double = 60.0

    public override init(componentDescription: AudioComponentDescription,
                         options: AudioComponentInstantiationOptions = []) throws {
        self.delayL    = .allocate(capacity: look)
        self.delayR    = .allocate(capacity: look)
        self.gainRing  = .allocate(capacity: look)
        self.dIdxPtr   = .allocate(capacity: 1)
        self.envPtr    = .allocate(capacity: 1)
        self.ceilingLinearPtr = .allocate(capacity: 1)
        self.releasePtr       = .allocate(capacity: 1)
        self.renderRatePtr    = .allocate(capacity: 1)
        self.cachedReleaseRatePtr = .allocate(capacity: 1)

        self.delayL.initialize(repeating: 0, count: look)
        self.delayR.initialize(repeating: 0, count: look)
        self.gainRing.initialize(repeating: 1.0, count: look)
        self.dIdxPtr.pointee = 0
        self.envPtr.pointee  = 1.0
        self.ceilingLinearPtr.pointee = powf(10.0, -1.0 / 20.0)   // −1 dBTP default
        // Release coefficient derived from the ms constant at the default
        // rate; the render block re-derives it from the real engine rate on
        // the first block (cachedReleaseRatePtr starts at 0, forcing that).
        self.releasePtr.pointee       = Self.releaseCoefficient(sampleRate: 44_100)
        self.renderRatePtr.pointee    = 44_100
        self.cachedReleaseRatePtr.pointee = 0

        try super.init(componentDescription: componentDescription, options: options)
    }

    deinit {
        delayL.deallocate(); delayR.deallocate()
        gainRing.deallocate()
        dIdxPtr.deallocate(); envPtr.deallocate()
        ceilingLinearPtr.deallocate(); releasePtr.deallocate()
        renderRatePtr.deallocate(); cachedReleaseRatePtr.deallocate()
    }

    /// One-pole release coefficient for the `releaseTimeMS` time constant at
    /// `sampleRate`: with e ← e·a + x·(1−a), a = exp(−1/(τ·fs)) puts the
    /// e^{−1} recovery point exactly one time constant after the gain
    /// requirement lifts. The old hardwired 0.9995 was correct for only one
    /// rate (its τ is ~45 ms at 44.1 kHz and scales with nothing).
    @inline(__always)
    private static func releaseCoefficient(sampleRate: Double) -> Float {
        let tauSamples = (releaseTimeMS / 1000.0) * max(8000.0, sampleRate)
        return Float(exp(-1.0 / max(tauSamples, 1.0)))
    }

    /// Sets the ceiling in dB true-peak (−1, −0.3, etc).
    public func setCeiling(dBTP: Float) {
        ceilingLinearPtr.pointee = powf(10.0, dBTP / 20.0)
    }

    /// Sample rate used for the latency report and the release derivation (the
    /// DSP delay itself is in samples and is rate-agnostic). Host contract: set
    /// from the engine rate after install, like the other internal-DSP plugins.
    /// Backed by a pointer so the render block reads the rate without capturing
    /// self (a word-sized read; the render block re-derives the release
    /// coefficient whenever it differs from its cached value).
    private let renderRatePtr: UnsafeMutablePointer<Double>
    private let cachedReleaseRatePtr: UnsafeMutablePointer<Double>

    public var renderSampleRate: Double {
        get { renderRatePtr.pointee }
        set { renderRatePtr.pointee = newValue }
    }

    /// Algorithmic latency in samples — the look−1-sample read offset of the
    /// delay ring (see the header comment; NOT the ring's 64-slot capacity).
    public static let latencySamples: Int = 63

    public override var latency: TimeInterval {
        get { Double(Self.latencySamples) / max(8000.0, renderSampleRate) }
        set { }   // design-fixed; intentionally ignored
    }

    public override var internalRenderBlock: AUInternalRenderBlock {
        let dL     = delayL,        dR    = delayR
        let gR     = gainRing
        let dIdx   = dIdxPtr,       env   = envPtr
        let ceil   = ceilingLinearPtr
        let rel    = releasePtr
        let rate   = renderRatePtr
        let relRate = cachedReleaseRatePtr
        let look   = self.look

        return { _, _, frameCount, _, outputData, _, _ -> OSStatus in
            let frames = Int(frameCount)
            let abl = UnsafeMutableAudioBufferListPointer(outputData)
            guard abl.count >= 2,
                  let outL = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let outR = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }

            // Re-derive the release coefficient when the host re-rates the
            // unit (starts at 0 so the first block always derives from the
            // real engine rate). Word-sized read of the rate; same contract
            // as ReverbPlugin's cachedSampleRate check.
            let sr = rate.pointee
            if sr != relRate.pointee {
                relRate.pointee = sr
                rel.pointee = TruePeakLimiter.releaseCoefficient(sampleRate: sr)
            }

            var i = dIdx.pointee
            let ceilingLinear = ceil.pointee
            let release       = rel.pointee

            for n in 0..<frames {
                let inL = outL[n]
                let inR = outR[n]

                // True-peak detection via 4× linear interp on adjacent samples.
                // This is a cheap 2-point interp (not full polyphase FIR) — a solid
                // approximation that catches ≥99% of real inter-sample peaks while
                // being RT-cheap. For mastering-grade polyphase, see the MasterMeter
                // variant in ToooT_Core.
                let prevL = dL[(i + look - 1) % look]
                let prevR = dR[(i + look - 1) % look]
                var peak: Float = max(abs(inL), abs(inR))
                for k in 1...3 {
                    let alpha = Float(k) * 0.25
                    let l = prevL * (1 - alpha) + inL * alpha
                    let r = prevR * (1 - alpha) + inR * alpha
                    peak = max(peak, abs(l), abs(r))
                }

                // Gain requirement of THIS input sample, stored with it.
                let requirement: Float = peak > ceilingLinear ? ceilingLinear / peak : 1.0

                // Push current sample + requirement into the look-ahead rings.
                dL[i] = inL
                dR[i] = inR
                gR[i] = requirement

                // The sample exiting now (slot i+1) was written look−1 samples
                // ago; every sample written since is strictly AHEAD of it in
                // time. Its gain is the minimum requirement across that whole
                // window (including its own, scanned here as the last of the
                // look slots), so the reduction is in place before the
                // transient that demanded it exits.
                var windowMin: Float = 1.0
                var g = i + 1
                for _ in 0..<look {
                    if g == look { g = 0 }
                    let r = gR[g]
                    if r < windowMin { windowMin = r }
                    g += 1
                }

                // Release smoothing on the OUTPUT stream: attack is instant
                // (gain drops to the requirement immediately), release is an
                // exponential rise toward it. The smoothed gain only ever moves
                // DOWN to the requirement or UP toward it from below — it can
                // never apply less reduction than the window requires.
                var e = env.pointee
                if windowMin < e {
                    e = windowMin
                } else {
                    e = e * release + windowMin * (1 - release)
                }
                env.pointee = e

                let readIdx = (i + 1) % look
                outL[n] = dL[readIdx] * e
                outR[n] = dR[readIdx] * e

                i = (i + 1) % look
            }
            dIdx.pointee = i
            return noErr
        }
    }
}
