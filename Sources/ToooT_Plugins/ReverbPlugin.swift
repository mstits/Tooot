/*
 *  PROJECT ToooT (ToooT_Plugins)
 *  Freeverb-style stereo reverb (Schroeder-Moorer topology).
 *
 *  Replaces the old single 300 ms delay with 0.1 recirculation — a slapback
 *  echo, not a reverb. This is the classic Freeverb network:
 *
 *      input → 8 parallel comb filters (feedback + one-pole damp)
 *            → 4 series allpass filters (g = 0.5)
 *            → wet gain  ─┐
 *      input ─────────────┴→ out
 *
 *  Per channel; the right channel uses the same comb/allpass tunings offset by
 *  Freeverb's stereospread (+23 samples @ 44.1 kHz) for decorrelated stereo.
 *
 *  Standard Freeverb tuning (at 44.1 kHz):
 *      combs     1116 1188 1277 1356 1422 1491 1557 1617
 *      allpasses  556  441  341  225
 *  Delay lengths scale with the sample rate (scaled = base · sr / 44100, min 1)
 *  and are recomputed — with buffers cleared — if `renderSampleRate` changes.
 *  Buffers are sized for up to 192 kHz at init, so no reallocation is ever
 *  needed at runtime; rebuildDelays clamps the scaled lengths to that
 *  capacity, so an out-of-contract rate (> 192 kHz) degrades to shorter
 *  delay lines instead of writing past the allocation.
 *
 *  Controls map to the Freeverb formulas:
 *      roomSize ∈ [0,1] → comb feedback = 0.7 + 0.28·roomSize  (always < 1: stable)
 *      damp     ∈ [0,1] → one-pole damp   = 0.4·damp
 *      mix      ∈ [0,1] → wet = 0.3·mix (Freeverb's scaleWet), dry = 1 − wet
 *
 *  All buffers and per-unit state are pre-allocated in init; the render path
 *  is allocation-free and lock-free. Host contract: set `renderSampleRate`
 *  from the engine rate after install (see LinearPhaseEQ header).
 */

import Foundation
import AVFoundation
import Accelerate
import ToooT_Core

public class ReverbPlugin: ToooTBaseEffect {

    private static let combTuning: [Int]   = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617]
    private static let allpassTuning: [Int] = [556, 441, 341, 225]
    private static let stereoSpread: Int = 23
    private static let maxSampleRate: Double = 192_000
    /// Fixed DC offset injected into the comb one-pole store every sample to
    /// hold the loop state out of denormal range (see combProcess).
    private static let denormalDither: Float = 1e-15

    // Per-unit delay-line state, mutated through pointers on the render thread.
    private struct DelayUnit {
        var buf: UnsafeMutablePointer<Float>
        var size: Int
        var idx: Int
        var filterStore: Float   // comb one-pole state (unused by allpasses)
    }

    private let combsL:    UnsafeMutablePointer<DelayUnit>   // 8
    private let combsR:    UnsafeMutablePointer<DelayUnit>   // 8
    private let allpassesL: UnsafeMutablePointer<DelayUnit>  // 4
    private let allpassesR: UnsafeMutablePointer<DelayUnit>  // 4

    // Parameters (main-actor writable, read per block on the render thread).
    // External writers reach them through the AUv3 parameter tree below —
    // implementValue maps parameter writes onto these vars.
    public var roomSize: Float = 0.5       // 0..1 → comb feedback 0.70..0.98
    public var damp: Float = 0.5           // 0..1 → high-frequency damping
    public var mix: Float = 0.4            // 0..1 wet mix (wet = 0.3·mix)

    // ── AUv3 parameters ───────────────────────────────────────────────────────
    // Addresses are part of the document contract: fullStateForDocument
    // persists parameter values keyed by address, so these must never be
    // renumbered across versions.
    private enum ParamAddress {
        static let roomSize: AUParameterAddress = 0
        static let damp:     AUParameterAddress = 1
        static let mix:      AUParameterAddress = 2
    }

    /// Sample rate the delay lengths were scaled for. Settable from the main
    /// actor; host contract: `rv.renderSampleRate = au.sampleRate` after install.
    public var renderSampleRate: Double = 44100

    private var cachedSampleRate: Double = 0

    public override init(componentDescription: AudioComponentDescription,
                         options: AudioComponentInstantiationOptions = []) throws {
        // Capacity for the largest supported rate; lengths are scaled at render
        // time, so a rate change never reallocates.
        let ratioMax = Float(Self.maxSampleRate / 44_100.0)
        func allocUnits(_ tunings: [Int], spread: Int) -> UnsafeMutablePointer<DelayUnit> {
            let p = UnsafeMutablePointer<DelayUnit>.allocate(capacity: tunings.count)
            for (i, base) in tunings.enumerated() {
                let cap = Int((Float(base + spread) * ratioMax).rounded()) + 2
                let buf = UnsafeMutablePointer<Float>.allocate(capacity: cap)
                buf.initialize(repeating: 0, count: cap)
                p[i] = DelayUnit(buf: buf, size: 1, idx: 0, filterStore: 0)
            }
            return p
        }
        combsL     = allocUnits(Self.combTuning, spread: 0)
        combsR     = allocUnits(Self.combTuning, spread: Self.stereoSpread)
        allpassesL = allocUnits(Self.allpassTuning, spread: 0)
        allpassesR = allocUnits(Self.allpassTuning, spread: Self.stereoSpread)

        try super.init(componentDescription: componentDescription, options: options)

        // Parameter tree (D-86): real, automatable parameters instead of the
        // base class's dead "Wet/Dry Mix" placeholder. The tree's value
        // observer maps every external write — host automation, the AUv3
        // parameter view, a `fullStateForDocument` restore — onto the same
        // vars the render block reads, and the provider answers reads from
        // them, so tree state and DSP state are one and the document
        // round-trip now carries real reverb settings. Observer/provider set
        // on the root node; every child parameter inherits them.
        let roomSizeParam = AUParameterTree.createParameter(
            withIdentifier: "roomSize", name: "Room Size",
            address: ParamAddress.roomSize, min: 0, max: 1, unit: .generic,
            unitName: nil, flags: [.flag_IsReadable, .flag_IsWritable],
            valueStrings: nil, dependentParameters: nil)
        let dampParam = AUParameterTree.createParameter(
            withIdentifier: "damp", name: "Damping",
            address: ParamAddress.damp, min: 0, max: 1, unit: .generic,
            unitName: nil, flags: [.flag_IsReadable, .flag_IsWritable],
            valueStrings: nil, dependentParameters: nil)
        let mixParam = AUParameterTree.createParameter(
            withIdentifier: "mix", name: "Wet/Dry Mix",
            address: ParamAddress.mix, min: 0, max: 1, unit: .generic,
            unitName: nil, flags: [.flag_IsReadable, .flag_IsWritable],
            valueStrings: nil, dependentParameters: nil)
        let tree = AUParameterTree.createTree(
            withChildren: [roomSizeParam, dampParam, mixParam])
        tree.implementorValueObserver = { [weak self] param, value in
            switch param.address {
            case ParamAddress.roomSize: self?.roomSize = value
            case ParamAddress.damp:     self?.damp = value
            case ParamAddress.mix:      self?.mix = value
            default: break
            }
        }
        tree.implementorValueProvider = { [weak self] param -> AUValue in
            switch param.address {
            case ParamAddress.roomSize: return self?.roomSize ?? 0.5
            case ParamAddress.damp:     return self?.damp ?? 0.5
            case ParamAddress.mix:      return self?.mix ?? 0.4
            default:                    return param.value
            }
        }
        parameterTree = tree
    }

    deinit {
        for i in 0..<Self.combTuning.count {
            combsL[i].buf.deallocate()
            combsR[i].buf.deallocate()
        }
        for i in 0..<Self.allpassTuning.count {
            allpassesL[i].buf.deallocate()
            allpassesR[i].buf.deallocate()
        }
        combsL.deallocate(); combsR.deallocate()
        allpassesL.deallocate(); allpassesR.deallocate()
    }

    /// Scales the Freeverb tunings to the current sample rate and clears all
    /// delay lines (one audible glitch on a mid-stream rate change — acceptable
    /// and standard). Called from the render thread on the first block and on
    /// rate changes; no allocations.
    ///
    /// Bound: buffers were pre-sized in init for `Self.maxSampleRate`
    /// (192 kHz) as `cap = round((base+spread) · 192000/44100) + 2`. For any
    /// rate ≤ maxSampleRate the scaled size is ≤ cap by construction — the
    /// Float multiply is monotonic in the multiplier and both sides round the
    /// same product, so `size ≤ round((base+spread)·ratioMax) < cap` (the +2
    /// margin absorbs the rounding equality at ratio == ratioMax). The `min`
    /// below is therefore dead code at every in-contract rate; it only guards
    /// an out-of-contract host rate (> 192 kHz), where the alternative is
    /// writing past the allocation. The audible effect of the clamp is just a
    /// shorter delay line.
    private func rebuildDelays(sampleRate: Double) {
        let ratio = sampleRate / 44_100.0
        let ratioMax = Float(Self.maxSampleRate / 44_100.0)
        func scale(_ base: Int, _ spread: Int) -> Int {
            let cap = Int((Float(base + spread) * ratioMax).rounded()) + 2
            return min(cap, max(1, Int((Float(base + spread) * Float(ratio)).rounded())))
        }
        for i in 0..<Self.combTuning.count {
            let unit = combsL + i
            unit.pointee.size = scale(Self.combTuning[i], 0)
            unit.pointee.idx = 0
            unit.pointee.filterStore = 0
            unit.pointee.buf.update(repeating: 0, count: unit.pointee.size)
            let unitR = combsR + i
            unitR.pointee.size = scale(Self.combTuning[i], Self.stereoSpread)
            unitR.pointee.idx = 0
            unitR.pointee.filterStore = 0
            unitR.pointee.buf.update(repeating: 0, count: unitR.pointee.size)
        }
        for i in 0..<Self.allpassTuning.count {
            let unit = allpassesL + i
            unit.pointee.size = scale(Self.allpassTuning[i], 0)
            unit.pointee.idx = 0
            unit.pointee.filterStore = 0
            unit.pointee.buf.update(repeating: 0, count: unit.pointee.size)
            let unitR = allpassesR + i
            unitR.pointee.size = scale(Self.allpassTuning[i], Self.stereoSpread)
            unitR.pointee.idx = 0
            unitR.pointee.filterStore = 0
            unitR.pointee.buf.update(repeating: 0, count: unitR.pointee.size)
        }
        cachedSampleRate = sampleRate
    }

    // Freeverb comb: feedback with one-pole damping in the loop.
    @inline(__always)
    private func combProcess(_ unit: UnsafeMutablePointer<DelayUnit>,
                             _ input: Float,
                             feedback: Float,
                             damp1: Float) -> Float {
        let u = unit
        let output = u.pointee.buf[u.pointee.idx]
        // One-pole lowpass in the feedback path — Freeverb reference form:
        //     filterStore = output·damp2 + filterStore·damp1,  damp2 = 1 − damp1
        // damp1 = 0.4·damp weights the OLD store, so higher damp = more HF
        // damping and damp = 0 gives filterStore = output (the plain undamped
        // comb). The inverted form (output·damp1) froze the loop state at zero
        // when damp = 0 — killing the feedback entirely — and let HF through
        // untouched at damp = 1.
        u.pointee.filterStore = output * (1.0 - damp1) + u.pointee.filterStore * damp1
        // DC dither: on sustained-quiet input the store decays toward zero and
        // crosses into denormal range, where the FPU takes microcoded slow
        // paths and the comb loop spikes the audio thread's CPU. A fixed
        // ~−300 dBFS offset keeps the state in normal range: the one-pole's
        // DC gain is 1, so the store settles at dither/(1−damp1) and the
        // recirculating buffer content it feeds at
        // dither/(1 − feedback·(1−damp1)) — both bounded (≈ 6e-14 worst case
        // at feedback 0.98), deterministic, and far below audibility.
        u.pointee.filterStore += Self.denormalDither
        u.pointee.buf[u.pointee.idx] = input + u.pointee.filterStore * feedback
        u.pointee.idx += 1
        if u.pointee.idx == u.pointee.size { u.pointee.idx = 0 }
        return output
    }

    // Freeverb allpass: g = 0.5 fixed.
    @inline(__always)
    private func allpassProcess(_ unit: UnsafeMutablePointer<DelayUnit>, _ input: Float) -> Float {
        let u = unit
        let bufout = u.pointee.buf[u.pointee.idx]
        let output = bufout - input
        u.pointee.buf[u.pointee.idx] = input + bufout * 0.5
        u.pointee.idx += 1
        if u.pointee.idx == u.pointee.size { u.pointee.idx = 0 }
        return output
    }

    public override var internalRenderBlock: AUInternalRenderBlock {
        let cL = combsL, cR = combsR
        let aL = allpassesL, aR = allpassesR
        let nCombs = Self.combTuning.count
        let nAllpasses = Self.allpassTuning.count

        // Capture self STRONGLY, once at block construction. Lifetime is
        // guaranteed by the owner: the host (AudioHost) pins this AU in
        // `reverbAU` for the wrapper's lifetime, and the only holder of the
        // block — RenderBlockWrapper — holds it alongside that pin, so the
        // block can never outlive the plugin and there is no cycle (the
        // plugin does not own the wrapper). Capturing weakly instead would
        // buy nothing and cost per-block ARC traffic on the render thread:
        // every block would pay a weak load + retain + release of the
        // context object just to immediately promote it.
        return { [self] _, _, frameCount, _, outputData, _, _ in
            let frames = Int(frameCount)
            let bufferList = UnsafeMutableAudioBufferListPointer(outputData)
            guard bufferList.count >= 2,
                  let destL = bufferList[0].mData?.assumingMemoryBound(to: Float.self),
                  let destR = bufferList[1].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }

            if self.cachedSampleRate != self.renderSampleRate {
                self.rebuildDelays(sampleRate: self.renderSampleRate)
            }

            // Freeverb gain formulas.
            let feedback: Float = 0.7 + 0.28 * max(0, min(1, self.roomSize))
            let damp1: Float = 0.4 * max(0, min(1, self.damp))
            let wet: Float = 0.3 * max(0, min(1, self.mix))
            let dry: Float = 1.0 - wet

            // Wet-path gain compensation. Each comb's sustained-input gain is
            // 1/(1 − feedback) (DC loop gain), so the 8-comb sum reaches
            // 8/(1 − feedback) — ≈ 400× at the maximum roomSize feedback of
            // 0.98, far past full scale. Scaling the summed comb output by
            // (1 − feedback)/8 cancels that bound exactly, pinning the wet
            // path's worst-case gain to the wet mix itself (0.3·mix); the four
            // series allpasses have unity magnitude and do not change it.
            let combGain: Float = (1.0 - feedback) / Float(nCombs)

            for i in 0..<frames {
                let inL = destL[i]
                let inR = destR[i]

                // 8 parallel combs per channel, outputs summed.
                var outL: Float = 0
                var outR: Float = 0
                for c in 0..<nCombs {
                    outL += self.combProcess(cL + c, inL, feedback: feedback, damp1: damp1)
                    outR += self.combProcess(cR + c, inR, feedback: feedback, damp1: damp1)
                }
                // Compensate the summed comb bank before the allpass cascade.
                outL *= combGain
                outR *= combGain
                // 4 series allpasses per channel.
                for a in 0..<nAllpasses {
                    outL = self.allpassProcess(aL + a, outL)
                    outR = self.allpassProcess(aR + a, outR)
                }

                destL[i] = inL * dry + outL * wet
                destR[i] = inR * dry + outR * wet
            }
            return noErr
        }
    }
}
