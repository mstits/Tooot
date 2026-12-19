/*
 *  PROJECT ToooT (ToooT_Plugins)
 *  3-band Linkwitz-Riley multiband compressor.
 *
 *  Classic mastering tool. Audio is split into low/mid/high bands by TRUE
 *  Linkwitz-Riley 4th-order crossovers: each LR-4 branch is two cascaded
 *  Butterworth (Q = 1/√2) biquads — LP4 = LP∘LP, HP4 = HP∘HP. LR-4 branches
 *  are in-phase complementary, so summing the bands reconstructs the input
 *  exactly in magnitude:
 *      |LP4|² + |HP4|²  →  |(1+s⁴)/(s²+√2s+1)²| = 1 for all s = jω.
 *  (A single Q=0.7071 LP+HP pair summed in phase has exact nulls at the
 *  crossover — that defect is gone; the header no longer lies about LR-4.)
 *
 *  Topology per channel:
 *      low  = LP4(xover1)
 *      mid  = HP4(xover1) → LP4(xover2)
 *      high = HP4(xover1) → HP4(xover2)
 *  i.e. 8 biquad stages per channel, 4 coefficient sets shared by both
 *  cascaded stages of each branch.
 *
 *  Each band has its own soft-knee compressor with independent
 *  threshold/ratio/attack/release. Coefficients are recomputed whenever the
 *  sample rate (`renderSampleRate`, set by AudioHost from the engine rate) or
 *  either crossover frequency changes. Zero heap allocation on the render
 *  thread.
 */

import Foundation
import AVFoundation
import Accelerate
import ToooT_Core

public class MultibandCompressor: ToooTBaseEffect {

    // MARK: State

    // Biquad state, stage 1 of each branch (one pair LP + HP per crossover,
    // per channel). State is [x1, x2, y1, y2] per biquad.
    private let stateLowLP_L:  UnsafeMutablePointer<Float>  // LP4(x1) stage 1
    private let stateLowHP_L:  UnsafeMutablePointer<Float>  // HP4(x1) stage 1
    private let stateMidLP_L:  UnsafeMutablePointer<Float>  // LP4(x2) stage 1
    private let stateMidHP_L:  UnsafeMutablePointer<Float>  // HP4(x2) stage 1
    private let stateLowLP_R:  UnsafeMutablePointer<Float>
    private let stateLowHP_R:  UnsafeMutablePointer<Float>
    private let stateMidLP_R:  UnsafeMutablePointer<Float>
    private let stateMidHP_R:  UnsafeMutablePointer<Float>

    // Biquad state, stage 2 of each branch (the second Butterworth section of
    // each LR-4 pair — same coefficients as stage 1).
    private let stateLowLP2_L: UnsafeMutablePointer<Float>
    private let stateLowHP2_L: UnsafeMutablePointer<Float>
    private let stateMidLP2_L: UnsafeMutablePointer<Float>
    private let stateMidHP2_L: UnsafeMutablePointer<Float>
    private let stateLowLP2_R: UnsafeMutablePointer<Float>
    private let stateLowHP2_R: UnsafeMutablePointer<Float>
    private let stateMidLP2_R: UnsafeMutablePointer<Float>
    private let stateMidHP2_R: UnsafeMutablePointer<Float>

    // Filter coefficients for the two crossover points.
    private let coeffLow:  UnsafeMutablePointer<Float>   // [b0, b1, b2, a1, a2] LP at xover1
    private let coeffLowH: UnsafeMutablePointer<Float>   // ... HP at xover1
    private let coeffMid:  UnsafeMutablePointer<Float>   // LP at xover2
    private let coeffMidH: UnsafeMutablePointer<Float>   // HP at xover2

    // Per-band compressor state: envelope (gain computer reads it directly).
    private let envLow:  UnsafeMutablePointer<Float>
    private let envMid:  UnsafeMutablePointer<Float>
    private let envHigh: UnsafeMutablePointer<Float>

    // Params (set directly from main actor; audio thread reads per block).
    public var crossoverLow:  Float = 250      // Hz
    public var crossoverHigh: Float = 2500     // Hz
    public var thresholdDB:   (low: Float, mid: Float, high: Float) = (-18, -14, -12)
    public var ratio:         (low: Float, mid: Float, high: Float) = (4.0, 3.0, 2.5)
    public var attackMs:      (low: Float, mid: Float, high: Float) = (10, 5, 2)
    public var releaseMs:     (low: Float, mid: Float, high: Float) = (200, 120, 80)
    public var makeupDB:      (low: Float, mid: Float, high: Float) = (0, 0, 0)

    /// Sample rate the coefficients were designed for. Settable from the main
    /// actor; host contract: `mbc.renderSampleRate = au.sampleRate` after
    /// install. The render thread recomputes coefficients when this or either
    /// crossover changes (no allocations).
    public var renderSampleRate: Double = 44100

    private var cachedSR: Double = 0
    private var cachedXoverLow:  Float = -1
    private var cachedXoverHigh: Float = -1

    public override init(componentDescription: AudioComponentDescription,
                         options: AudioComponentInstantiationOptions = []) throws {
        let alloc: (Int) -> UnsafeMutablePointer<Float> = { count in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: count)
            p.initialize(repeating: 0, count: count)
            return p
        }
        stateLowLP_L = alloc(4); stateLowHP_L = alloc(4)
        stateMidLP_L = alloc(4); stateMidHP_L = alloc(4)
        stateLowLP_R = alloc(4); stateLowHP_R = alloc(4)
        stateMidLP_R = alloc(4); stateMidHP_R = alloc(4)
        stateLowLP2_L = alloc(4); stateLowHP2_L = alloc(4)
        stateMidLP2_L = alloc(4); stateMidHP2_L = alloc(4)
        stateLowLP2_R = alloc(4); stateLowHP2_R = alloc(4)
        stateMidLP2_R = alloc(4); stateMidHP2_R = alloc(4)
        coeffLow  = alloc(5); coeffLowH = alloc(5)
        coeffMid  = alloc(5); coeffMidH = alloc(5)
        envLow   = alloc(1); envMid   = alloc(1); envHigh = alloc(1)

        try super.init(componentDescription: componentDescription, options: options)
    }

    deinit {
        [stateLowLP_L, stateLowHP_L, stateMidLP_L, stateMidHP_L,
         stateLowLP_R, stateLowHP_R, stateMidLP_R, stateMidHP_R,
         stateLowLP2_L, stateLowHP2_L, stateMidLP2_L, stateMidHP2_L,
         stateLowLP2_R, stateLowHP2_R, stateMidLP2_R, stateMidHP2_R,
         coeffLow, coeffLowH, coeffMid, coeffMidH,
         envLow, envMid, envHigh].forEach { $0.deallocate() }
    }

    private func recomputeCoefficients(sampleRate sr: Double) {
        // LR-4 = two cascaded Butterworth 2nd-order sections (Q = 1/√2) per
        // branch. Both stages of a branch share one coefficient set.
        setLowPass(coeffLow,  freq: Double(crossoverLow),  sr: sr)
        setHighPass(coeffLowH, freq: Double(crossoverLow),  sr: sr)
        setLowPass(coeffMid,  freq: Double(crossoverHigh), sr: sr)
        setHighPass(coeffMidH, freq: Double(crossoverHigh), sr: sr)
    }

    private func setLowPass(_ out: UnsafeMutablePointer<Float>, freq: Double, sr: Double) {
        let w0 = 2 * .pi * freq / sr
        let cw = cos(w0), sw = sin(w0)
        let q: Double = 0.7071067811865476   // 1/√2 — Butterworth
        let alpha = sw / (2 * q)
        let b0 = (1 - cw) / 2
        let b1 =  1 - cw
        let b2 = (1 - cw) / 2
        let a0 =  1 + alpha
        let a1 = -2 * cw
        let a2 =  1 - alpha
        out[0] = Float(b0/a0); out[1] = Float(b1/a0); out[2] = Float(b2/a0)
        out[3] = Float(a1/a0); out[4] = Float(a2/a0)
    }

    private func setHighPass(_ out: UnsafeMutablePointer<Float>, freq: Double, sr: Double) {
        let w0 = 2 * .pi * freq / sr
        let cw = cos(w0), sw = sin(w0)
        let q: Double = 0.7071067811865476   // 1/√2 — Butterworth
        let alpha = sw / (2 * q)
        let b0 =  (1 + cw) / 2
        let b1 = -(1 + cw)
        let b2 =  (1 + cw) / 2
        let a0 =   1 + alpha
        let a1 =  -2 * cw
        let a2 =   1 - alpha
        out[0] = Float(b0/a0); out[1] = Float(b1/a0); out[2] = Float(b2/a0)
        out[3] = Float(a1/a0); out[4] = Float(a2/a0)
    }

    @inline(__always)
    private func biquad(_ x: Float, coeff: UnsafeMutablePointer<Float>,
                        state: UnsafeMutablePointer<Float>) -> Float {
        let y = coeff[0] * x + coeff[1] * state[0] + coeff[2] * state[1]
              - coeff[3] * state[2] - coeff[4] * state[3]
        state[1] = state[0]; state[0] = x
        state[3] = state[2]; state[2] = y
        return y
    }

    /// Two cascaded biquad stages — one LR-4 branch.
    @inline(__always)
    private func biquad4(_ x: Float, coeff: UnsafeMutablePointer<Float>,
                         state1: UnsafeMutablePointer<Float>,
                         state2: UnsafeMutablePointer<Float>) -> Float {
        biquad(biquad(x, coeff: coeff, state: state1), coeff: coeff, state: state2)
    }

    // Soft-knee gain computer: returns linear gain given input magnitude + params.
    @inline(__always)
    private func compress(mag: Float, envPtr: UnsafeMutablePointer<Float>,
                          thresholdDB: Float, ratio: Float,
                          attackCoef: Float, releaseCoef: Float) -> Float {
        // Update envelope follower on magnitude.
        var e = envPtr.pointee
        let target = mag
        if target > e { e = e * attackCoef  + target * (1 - attackCoef)  }
        else          { e = e * releaseCoef + target * (1 - releaseCoef) }
        envPtr.pointee = e

        let levelDB = e > 1e-6 ? 20.0 * log10f(e) : -120.0
        let over = levelDB - thresholdDB
        if over <= 0 { return 1.0 }
        let reducedDB = over / max(1.0, ratio) - over  // negative number (gain reduction)
        return powf(10.0, reducedDB / 20.0)
    }

    public override var internalRenderBlock: AUInternalRenderBlock {
        let slLP_L = stateLowLP_L, slHP_L = stateLowHP_L, smLP_L = stateMidLP_L, smHP_L = stateMidHP_L
        let slLP_R = stateLowLP_R, slHP_R = stateLowHP_R, smLP_R = stateMidLP_R, smHP_R = stateMidHP_R
        let slLP2_L = stateLowLP2_L, slHP2_L = stateLowHP2_L
        let smLP2_L = stateMidLP2_L, smHP2_L = stateMidHP2_L
        let slLP2_R = stateLowLP2_R, slHP2_R = stateLowHP2_R
        let smLP2_R = stateMidLP2_R, smHP2_R = stateMidHP2_R
        let cLow = coeffLow, cLowH = coeffLowH, cMid = coeffMid, cMidH = coeffMidH
        let eLow = envLow,  eMid = envMid,   eHigh = envHigh

        return { [weak self] _, _, frameCount, _, outputData, _, _ in
            guard let self else { return noErr }

            // Recompute the crossover coefficients whenever the sample rate or
            // either crossover frequency changed. Pure arithmetic into the
            // pre-allocated coefficient buffers — allocation-free.
            let sr = self.renderSampleRate
            if sr != self.cachedSR
                || self.crossoverLow != self.cachedXoverLow
                || self.crossoverHigh != self.cachedXoverHigh {
                self.recomputeCoefficients(sampleRate: sr)
                self.cachedSR = sr
                self.cachedXoverLow = self.crossoverLow
                self.cachedXoverHigh = self.crossoverHigh
            }

            let frames = Int(frameCount)
            let abl = UnsafeMutableAudioBufferListPointer(outputData)
            guard abl.count >= 2,
                  let L = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let R = abl[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }

            let srr = Float(self.cachedSR)

            // Per-band compressor coefficients (precomputed per call).
            let attackL  = expf(-1.0 / (self.attackMs.low  * 0.001 * srr))
            let releaseL = expf(-1.0 / (self.releaseMs.low * 0.001 * srr))
            let attackM  = expf(-1.0 / (self.attackMs.mid  * 0.001 * srr))
            let releaseM = expf(-1.0 / (self.releaseMs.mid * 0.001 * srr))
            let attackH  = expf(-1.0 / (self.attackMs.high * 0.001 * srr))
            let releaseH = expf(-1.0 / (self.releaseMs.high * 0.001 * srr))

            let makeL = powf(10.0, self.makeupDB.low  / 20.0)
            let makeM = powf(10.0, self.makeupDB.mid  / 20.0)
            let makeH = powf(10.0, self.makeupDB.high / 20.0)

            for n in 0..<frames {
                let inL = L[n], inR = R[n]

                // 3-band split via cascaded LR-4 crossovers (all branches in phase).
                // Low band:  LP4(xover1)
                // Mid band:  HP4(xover1) → LP4(xover2)
                // High band: HP4(xover1) → HP4(xover2)
                let lowL = self.biquad4(inL, coeff: cLow,  state1: slLP_L,  state2: slLP2_L)
                let lowR = self.biquad4(inR, coeff: cLow,  state1: slLP_R,  state2: slLP2_R)
                let aboveLowL = self.biquad4(inL, coeff: cLowH, state1: slHP_L, state2: slHP2_L)
                let aboveLowR = self.biquad4(inR, coeff: cLowH, state1: slHP_R, state2: slHP2_R)
                let midL  = self.biquad4(aboveLowL, coeff: cMid,  state1: smLP_L,  state2: smLP2_L)
                let midR  = self.biquad4(aboveLowR, coeff: cMid,  state1: smLP_R,  state2: smLP2_R)
                let highL = self.biquad4(aboveLowL, coeff: cMidH, state1: smHP_L,  state2: smHP2_L)
                let highR = self.biquad4(aboveLowR, coeff: cMidH, state1: smHP_R,  state2: smHP2_R)

                // Compress each band on the max of |L| and |R| (stereo-linked).
                let gL = self.compress(mag: max(abs(lowL),  abs(lowR)),  envPtr: eLow,
                                       thresholdDB: self.thresholdDB.low,
                                       ratio: self.ratio.low,
                                       attackCoef: attackL, releaseCoef: releaseL)
                let gM = self.compress(mag: max(abs(midL),  abs(midR)),  envPtr: eMid,
                                       thresholdDB: self.thresholdDB.mid,
                                       ratio: self.ratio.mid,
                                       attackCoef: attackM, releaseCoef: releaseM)
                let gH = self.compress(mag: max(abs(highL), abs(highR)), envPtr: eHigh,
                                       thresholdDB: self.thresholdDB.high,
                                       ratio: self.ratio.high,
                                       attackCoef: attackH, releaseCoef: releaseH)

                // Recombine: in-phase sum (band × gain × makeup).
                L[n] = lowL * gL * makeL + midL * gM * makeM + highL * gH * makeH
                R[n] = lowR * gL * makeL + midR * gM * makeM + highR * gH * makeH
            }
            return noErr
        }
    }
}
