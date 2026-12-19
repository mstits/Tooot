/*
 *  PROJECT ToooT (ToooT_Core)
 *  Mastering-grade metering — ITU-R BS.1770-4 LUFS, true-peak, phase correlation.
 *
 *  All state lives in reusable pointer-backed structs that plug into the
 *  zero-allocation render path. Call `process(stereoL:stereoR:frames:sampleRate:)`
 *  from inside the render block on the pre-master or post-master bus; read the
 *  current values off the struct at the end of the block.
 *
 *  LUFS integrated is a one-shot gated mean over the whole program — both
 *  BS.1770-4 gates (absolute −70 LUFS, relative −10 LU below the ungated
 *  mean) applied over a fixed-capacity pre-allocated block ring, so the
 *  audio thread never allocates. Short-term + momentary are running
 *  windowed means, updated every block.
 *  True-peak is a genuine 4× polyphase interpolation (3 windowed-sinc
 *  fractional-delay phases + the sample itself) — see the design note at
 *  `phaseTapsReversed`. Phase correlation is Pearson r over the momentary window.
 */

import Foundation
import Accelerate

public final class MasterMeter: @unchecked Sendable {

    // ── ITU-R BS.1770-4 K-weighting ───────────────────────────────────────────
    // Two cascaded biquads: pre-filter (high-shelf) → RLB (high-pass).
    // At 48 kHz the standard's exact coefficient table is used verbatim. At any
    // other rate the coefficients are re-derived from the analog prototypes via
    // the RBJ bilinear forms — a documented approximation (the standard only
    // tabulates 48 kHz; the re-tune deviates a few percent from the 48 kHz
    // reference response away from the shelf corner).
    private struct BiquadState {
        var b0: Float = 0, b1: Float = 0, b2: Float = 0
        var a1: Float = 0, a2: Float = 0
        var x1L: Float = 0, x2L: Float = 0, y1L: Float = 0, y2L: Float = 0
        var x1R: Float = 0, x2R: Float = 0, y1R: Float = 0, y2R: Float = 0
    }
    private var preFilter: BiquadState = BiquadState()
    private var rlbFilter: BiquadState = BiquadState()

    // Sample-rate cache; we recompute coefficients when it changes.
    private var cachedSampleRate: Double = 0

    // ── Windowed MS accumulators ──────────────────────────────────────────────
    // Momentary = 400 ms, short-term = 3 s, integrated = gated program.
    private var momentaryMS: [Float] = []        // rolling ring of per-100ms block MS
    private var shortTermMS: [Float] = []        // rolling ring of per-100ms block MS
    private var momentaryBlockSize: Int = 4410   // 100 ms @ 44.1k — updated on SR change
    private var momentaryBlocksNeeded: Int = 4   // 4 × 100 ms = 400 ms
    private var shortTermBlocksNeeded: Int = 30  // 30 × 100 ms = 3 s

    // Current 100 ms accumulator
    private var blockSumL: Float = 0
    private var blockSumR: Float = 0
    private var blockSamples: Int = 0

    // Integrated: BS.1770-4 two-stage gated mean over 100 ms block MS values.
    //   Stage 1 — absolute gate at −70 LUFS: blocks below never enter the ring.
    //   Stage 2 — relative gate at −10 LU below the ungated mean, applied in
    //             the publish step below.
    // The gated MS values live in a FIXED-CAPACITY, pre-allocated ring: the
    // per-block append on the audio thread never touches the heap. Capacity
    // 32768 ≈ 54 minutes of continuously-gated program; past that the oldest
    // blocks fall off (trailing-window integrated). The absolute gate keeps
    // silent passages from consuming slots, and BS.1770 integrated is not
    // meaningfully defined for multi-hour programs anyway.
    private static let integratedRingCapacity: Int = 32768
    private let integratedRing: UnsafeMutablePointer<Float>
    private var integratedRingHead: Int = 0    // oldest entry once the ring is full
    private var integratedRingCount: Int = 0   // valid entries
    private var integratedRingSum: Float = 0   // running sum of ring contents

    // ── True-peak: 4× polyphase interpolation, per-block max ─────────────────
    //
    // Design: each phase is a 9-tap windowed-sinc fractional-delay filter with
    // delay D = 3 + α, α ∈ {¼, ½, ¾}:
    //     c[t] = sinc(D − t)·blackman(t),   t = 0 … 8,
    // where blackman(t) = 0.42 − 0.5·cos(2πt/8) + 0.08·cos(4πt/8) is the
    // standard Blackman over the full tap span — weight 1.0 at the middle tap
    // t = 4 and exactly 0 at t = 0 and t = 8. (A phase-2 build had the window
    // INVERTED — 0 at the middle, 1 at the ends — which crushed the main lobe
    // and gutted the interpolation.) Taps are normalized to unity DC gain per
    // phase. vDSP_conv applies the stored-reversed kernel as
    //     output[i] = Σ_p seg[i + p]·F[p],   F[p] = c[8 − p],
    // so for a chunk anchored at stream sample S (seg[m] = x[S − 8 + m])
    // output i reads seg[i … i+8] = the stream span x[S+i−8 … S+i] and
    // evaluates
    //     Σ_t c[t]·x[S + i − t]  =  interpolant at S + i − 3 − α
    // (the sinc peak sits at tap t = 3 + α, so a kernel c[·] applied to
    // x[·] interpolates at n − (3 + α); the end taps are zero, so
    // effectively x[S+i−7 … S+i−1]) — i.e. the interval between samples
    // S+i−4 and S+i−3; as α runs over ¼/½/¾ the three evaluated offsets are
    // the ¼/½/¾ points of that interval.
    //
    // Chunking: seg = [tail(8) | chunk] and each chunk of c samples yields
    // n = c + tpTailLen − 8 = c outputs (i = 0 … c−1), covering the intervals
    // (S−4,S−3) … (S+c−5,S+c−4). The next chunk's anchor is S' = S + c, so its
    // first output measures (S+c−4,S+c−3) — a NEW interval this chunk never
    // touched: the tiling is EXACT, adjacent chunks meet with neither overlap
    // nor gap. An 8-sample tail is what makes that tile — it is exactly the
    // history the first output's tap span x[S−8 … S] needs; with the phase-2
    // value of 7 the last inter-sample interval of every chunk went unmeasured.
    private static let tpPhases: [Float] = [0.25, 0.5, 0.75]
    private static let tpChunkCap: Int = 4096
    private static let tpTailLen: Int = 8
    private let phaseTapsReversed: UnsafeMutablePointer<Float> // 3 × 9, filled in init
    private let tpTailL: UnsafeMutablePointer<Float>   // 8 floats
    private let tpTailR: UnsafeMutablePointer<Float>
    private let tpSegL:  UnsafeMutablePointer<Float>   // chunkCap + 8
    private let tpSegR:  UnsafeMutablePointer<Float>
    private let tpOutL:  UnsafeMutablePointer<Float>   // chunkCap (per-phase output)
    private let tpOutR:  UnsafeMutablePointer<Float>

    private var truePeakMax: Float = 0

    // Phase correlation accumulators (momentary = 400 ms window)
    private var corrSumLR: Float = 0
    private var corrSumLL: Float = 0
    private var corrSumRR: Float = 0
    private var corrSamples: Int = 0

    // Public readouts — updated at the end of every process() call. LUFS
    // values are clamped to `silenceFloorLUFS` at publish (D-65): a log-domain
    // result below the floor is unmeasurable silence, not loudness, and would
    // otherwise feed the mastering normalization an enormous gain (D-62).
    public private(set) var momentaryLUFS:   Float = -70.0
    public private(set) var shortTermLUFS:   Float = -70.0
    public private(set) var integratedLUFS:  Float = -70.0
    public private(set) var truePeak:        Float = 0
    public private(set) var phaseCorrelation: Float = 1.0

    /// Documented minimum loudness. Derivation: the BS.1770-4 absolute gate
    /// admits blocks with MS ≥ 10^((−70 + 0.691)/10) ≈ 1.1724e-7, which maps
    /// to exactly −70 LUFS under L = −0.691 + 10·log10(MS); anything quieter
    /// is below the standard's measurement floor.
    public static let silenceFloorLUFS: Float = -70.0

    /// Publishes a log-domain LUFS value clamped to the silence floor.
    @inline(__always)
    private static func clampedLUFS(_ lufs: Float) -> Float {
        max(lufs, silenceFloorLUFS)
    }

    public init() {
        integratedRing = .allocate(capacity: Self.integratedRingCapacity)

        // ── True-peak polyphase tap design (init-only; render path is flat) ──
        func sinc(_ x: Double) -> Double {
            x == 0 ? 1 : sin(.pi * x) / (.pi * x)
        }
        var taps: [[Float]] = []
        for alpha in Self.tpPhases {
            let a = Double(alpha)
            var c = [Float](repeating: 0, count: 9)
            var sum: Double = 0
            for t in 0...8 {
                // Standard Blackman over the tap span t = 0…8: weight 1.0 at
                // the middle tap (t = 4, the main lobe sits on the sinc peak's
                // neighborhood) and exactly 0 at t = 0 and t = 8. (The phase-2
                // build evaluated the window at d = t − (α+4), which INVERTED
                // it — 0 at the center, 1 at the ends.)
                let w = 0.42 - 0.5 * cos(2 * .pi * Double(t) / 8.0)
                        + 0.08 * cos(4 * .pi * Double(t) / 8.0)
                c[t] = Float(sinc(a + 3.0 - Double(t)) * w)
                sum += Double(c[t])
            }
            if sum > 0 {
                for t in 0...8 { c[t] = Float(Double(c[t]) / sum) }
            }
            // vDSP_conv consumes the kernel in reverse order.
            taps.append(c.reversed())
        }
        // Flatten into one pre-allocated block (3 phases × 9 taps) so the render
        // path reads raw pointers — no array retains on the audio thread.
        phaseTapsReversed = .allocate(capacity: 27)
        for (p, row) in taps.enumerated() {
            for (m, v) in row.enumerated() {
                phaseTapsReversed[p * 9 + m] = v
            }
        }

        tpTailL = .allocate(capacity: Self.tpTailLen); tpTailR = .allocate(capacity: Self.tpTailLen)
        tpTailL.initialize(repeating: 0, count: Self.tpTailLen)
        tpTailR.initialize(repeating: 0, count: Self.tpTailLen)
        let segCap = Self.tpChunkCap + Self.tpTailLen
        tpSegL = .allocate(capacity: segCap); tpSegR = .allocate(capacity: segCap)
        tpSegL.initialize(repeating: 0, count: segCap); tpSegR.initialize(repeating: 0, count: segCap)
        tpOutL = .allocate(capacity: Self.tpChunkCap); tpOutR = .allocate(capacity: Self.tpChunkCap)
    }

    deinit {
        integratedRing.deallocate()
        phaseTapsReversed.deallocate()
        tpTailL.deallocate(); tpTailR.deallocate()
        tpSegL.deallocate(); tpSegR.deallocate()
        tpOutL.deallocate(); tpOutR.deallocate()
    }

    /// Resets program-length state (integrated LUFS, true-peak running max),
    /// plus all K-weighting biquad history. Call on transport start / stop.
    ///
    /// Clearing the biquad state matters: without it, the filters' impulse-response
    /// decay after a loud passage continues to accumulate K-weighted energy into the
    /// gated integrated mean during the first ~400 ms of "silence" after reset,
    /// pinning integrated LUFS at ~−37 instead of the expected floor.
    public func reset() {
        momentaryMS.removeAll(keepingCapacity: true)
        shortTermMS.removeAll(keepingCapacity: true)
        // Ring storage is pre-allocated — only the bookkeeping resets. Entries
        // beyond `integratedRingCount` are never read, so no need to zero them.
        integratedRingHead = 0
        integratedRingCount = 0
        integratedRingSum = 0
        blockSumL = 0; blockSumR = 0; blockSamples = 0
        corrSumLR = 0; corrSumLL = 0; corrSumRR = 0; corrSamples = 0
        truePeakMax = 0
        // The tails were already initialized in init; `initialize` is only
        // contracted for UNinitialized memory (re-initializing live memory is
        // UB), so re-init goes through `assign`.
        tpTailL.assign(repeating: 0, count: Self.tpTailLen)
        tpTailR.assign(repeating: 0, count: Self.tpTailLen)
        momentaryLUFS = -70.0; shortTermLUFS = -70.0; integratedLUFS = -70.0
        truePeak = 0; phaseCorrelation = 1.0
        // Clear filter state — see doc comment.
        preFilter.x1L = 0; preFilter.x2L = 0; preFilter.y1L = 0; preFilter.y2L = 0
        preFilter.x1R = 0; preFilter.x2R = 0; preFilter.y1R = 0; preFilter.y2R = 0
        rlbFilter.x1L = 0; rlbFilter.x2L = 0; rlbFilter.y1L = 0; rlbFilter.y2L = 0
        rlbFilter.x1R = 0; rlbFilter.x2R = 0; rlbFilter.y1R = 0; rlbFilter.y2R = 0
    }

    /// Processes `frames` samples of post-master stereo.
    /// Safe to call from the real-time render thread — no heap allocations.
    public func process(stereoL: UnsafePointer<Float>,
                        stereoR: UnsafePointer<Float>,
                        frames:  Int,
                        sampleRate: Double) {

        if sampleRate != cachedSampleRate {
            recomputeFilters(sampleRate: sampleRate)
            cachedSampleRate = sampleRate
        }

        // ── 1. True-peak: 4× polyphase FIR interpolation, running max ────────
        // Processed in chunks of tpChunkCap; each chunk is prefixed with the
        // 8-sample tail (the previous chunk's last 8 samples) so the filter
        // always has the full x[S+i−8 … S+i] span in bounds. A chunk of c
        // samples yields n = c outputs covering the intervals (S−4,S−3) …
        // (S+c−5,S+c−4); the next chunk's first output measures (S+c−4,S+c−3),
        // so coverage tiles EXACTLY — adjacent, no overlap, no gap — see the
        // design note at tpTailLen.
        var blockPeak: Float = 0
        var processed = 0
        while processed < frames {
            let c = min(Self.tpChunkCap, frames - processed)
            let lPtr = stereoL + processed
            let rPtr = stereoR + processed

            // seg = [tail(8) | chunk].
            memcpy(tpSegL, tpTailL, Self.tpTailLen * MemoryLayout<Float>.size)
            memcpy(tpSegL + Self.tpTailLen, lPtr, c * MemoryLayout<Float>.size)
            memcpy(tpSegR, tpTailR, Self.tpTailLen * MemoryLayout<Float>.size)
            memcpy(tpSegR + Self.tpTailLen, rPtr, c * MemoryLayout<Float>.size)

            // Sample-domain peak (phase 0).
            var m0: Float = 0
            vDSP_maxmgv(lPtr, 1, &m0, vDSP_Length(c))
            var m0R: Float = 0
            vDSP_maxmgv(rPtr, 1, &m0R, vDSP_Length(c))
            blockPeak = max(blockPeak, m0, m0R)

            // Three interpolation phases per channel. Output i evaluates the
            // interpolant at stream time S+i−3−α, reading seg[i … i+8] = the
            // stream span x[S+i−8 … S+i]; with the tail carrying S−8 … S−1,
            // the last output's far tap (seg[i+8] = seg[c+7]) is the final
            // seg element — exactly in bounds.
            let n = c + Self.tpTailLen - 8   // computable intervals: c
            if n > 0 {
                for p in 0..<3 {
                    let taps = UnsafePointer(phaseTapsReversed + p * 9)
                    vDSP_conv(tpSegL, 1, taps, 1, tpOutL, 1, vDSP_Length(n), 9)
                    vDSP_conv(tpSegR, 1, taps, 1, tpOutR, 1, vDSP_Length(n), 9)
                    var mp: Float = 0
                    vDSP_maxmgv(tpOutL, 1, &mp, vDSP_Length(n))
                    var mpR: Float = 0
                    vDSP_maxmgv(tpOutR, 1, &mpR, vDSP_Length(n))
                    blockPeak = max(blockPeak, mp, mpR)
                }
            }

            // Carry the last 8 samples as the next chunk's history.
            memcpy(tpTailL, tpSegL + c, Self.tpTailLen * MemoryLayout<Float>.size)
            memcpy(tpTailR, tpSegR + c, Self.tpTailLen * MemoryLayout<Float>.size)
            processed += c
        }
        truePeakMax = max(truePeakMax, blockPeak)
        truePeak = truePeakMax

        // ── 2. K-weight the signal and accumulate mean-square ────────────────
        // We filter in-place into scratch; for simplicity, process sample-by-sample.
        // K-weighted MS contributes to momentary / short-term / integrated.
        for i in 0..<frames {
            let rawL = stereoL[i], rawR = stereoR[i]

            // Phase correlation inputs (raw, not K-weighted)
            corrSumLR += rawL * rawR
            corrSumLL += rawL * rawL
            corrSumRR += rawR * rawR
            corrSamples += 1

            let (kL, kR) = applyKWeighting(l: rawL, r: rawR)
            blockSumL += kL * kL
            blockSumR += kR * kR
            blockSamples += 1

            if blockSamples >= momentaryBlockSize {
                let blockMS = (blockSumL + blockSumR) / Float(blockSamples)
                push(&momentaryMS, blockMS, limit: momentaryBlocksNeeded)
                push(&shortTermMS, blockMS, limit: shortTermBlocksNeeded)

                // Integrated stage 1 — absolute gate −70 LUFS. MS → LUFS:
                // L = -0.691 + 10·log10(MS). Gate: include if L ≥ −70 ⇔
                // MS ≥ 10^((−70 + 0.691)/10) ≈ 1.1724e-7. Gated blocks enter
                // the fixed-capacity ring — no heap traffic on the RT thread.
                if blockMS >= 1.1724e-7 {
                    if integratedRingCount < Self.integratedRingCapacity {
                        integratedRing[integratedRingCount] = blockMS
                        integratedRingCount += 1
                        integratedRingSum += blockMS
                    } else {
                        // Ring full — retire the oldest entry (trailing window).
                        integratedRingSum -= integratedRing[integratedRingHead]
                        integratedRing[integratedRingHead] = blockMS
                        integratedRingSum += blockMS
                        integratedRingHead += 1
                        if integratedRingHead == Self.integratedRingCapacity {
                            integratedRingHead = 0
                        }
                    }
                }

                blockSumL = 0; blockSumR = 0; blockSamples = 0
            }
        }

        // ── 3. Publish LUFS readouts ─────────────────────────────────────────
        if !momentaryMS.isEmpty {
            let m = momentaryMS.reduce(0, +) / Float(momentaryMS.count)
            momentaryLUFS = Self.clampedLUFS(-0.691 + 10 * log10f(max(m, 1e-20)))
        }
        if !shortTermMS.isEmpty {
            let s = shortTermMS.reduce(0, +) / Float(shortTermMS.count)
            shortTermLUFS = Self.clampedLUFS(-0.691 + 10 * log10f(max(s, 1e-20)))
        }
        if integratedRingCount > 0 {
            // Stage 1: ungated (absolute-gated) mean — O(1) via the running sum.
            let ungatedMean = integratedRingSum / Float(integratedRingCount)
            // Stage 2: BS.1770-4 relative gate — drop blocks more than 10 LU
            // below the ungated mean (MS < 0.1 × ungatedMean) and re-average.
            // One linear pass over the ring; worst case 32768 adds per 100 ms
            // block (~0.3 M ops/s) — negligible on the render thread, and
            // allocation-free.
            let relThreshold = ungatedMean * 0.1
            var gatedSum: Float = 0
            var gatedCount = 0
            var idx = integratedRingHead
            for _ in 0..<integratedRingCount {
                let ms = integratedRing[idx]
                if ms >= relThreshold { gatedSum += ms; gatedCount += 1 }
                idx += 1
                if idx == Self.integratedRingCapacity { idx = 0 }
            }
            // gatedCount ≥ 1 always: the ring's loudest block is ≥ the mean,
            // hence ≥ 0.1 × the mean. The fallback just keeps the floor safe.
            let mean = gatedCount > 0 ? gatedSum / Float(gatedCount) : ungatedMean
            integratedLUFS = Self.clampedLUFS(-0.691 + 10 * log10f(max(mean, 1e-20)))
        }

        // ── 4. Phase correlation over the momentary window ────────────────────
        // Rolling — reset every 400 ms.
        if corrSamples >= momentaryBlockSize * momentaryBlocksNeeded {
            let denom = sqrtf(corrSumLL * corrSumRR)
            phaseCorrelation = denom > 1e-12 ? corrSumLR / denom : 1.0
            corrSumLR = 0; corrSumLL = 0; corrSumRR = 0; corrSamples = 0
        }
    }

    @inline(__always)
    private func applyKWeighting(l: Float, r: Float) -> (Float, Float) {
        // Pre-filter
        let yL1 = preFilter.b0 * l
                + preFilter.b1 * preFilter.x1L
                + preFilter.b2 * preFilter.x2L
                - preFilter.a1 * preFilter.y1L
                - preFilter.a2 * preFilter.y2L
        preFilter.x2L = preFilter.x1L; preFilter.x1L = l
        preFilter.y2L = preFilter.y1L; preFilter.y1L = yL1

        let yR1 = preFilter.b0 * r
                + preFilter.b1 * preFilter.x1R
                + preFilter.b2 * preFilter.x2R
                - preFilter.a1 * preFilter.y1R
                - preFilter.a2 * preFilter.y2R
        preFilter.x2R = preFilter.x1R; preFilter.x1R = r
        preFilter.y2R = preFilter.y1R; preFilter.y1R = yR1

        // RLB high-pass
        let yL2 = rlbFilter.b0 * yL1
                + rlbFilter.b1 * rlbFilter.x1L
                + rlbFilter.b2 * rlbFilter.x2L
                - rlbFilter.a1 * rlbFilter.y1L
                - rlbFilter.a2 * rlbFilter.y2L
        rlbFilter.x2L = rlbFilter.x1L; rlbFilter.x1L = yL1
        rlbFilter.y2L = rlbFilter.y1L; rlbFilter.y1L = yL2

        let yR2 = rlbFilter.b0 * yR1
                + rlbFilter.b1 * rlbFilter.x1R
                + rlbFilter.b2 * rlbFilter.x2R
                - rlbFilter.a1 * rlbFilter.y1R
                - rlbFilter.a2 * rlbFilter.y2R
        rlbFilter.x2R = rlbFilter.x1R; rlbFilter.x1R = yR1
        rlbFilter.y2R = rlbFilter.y1R; rlbFilter.y1R = yR2

        return (yL2, yR2)
    }

    private func recomputeFilters(sampleRate sr: Double) {
        // ITU-R BS.1770-4 tabulates the K-weighting biquads only at 48 kHz.
        // At exactly 48 kHz we use the standard's table verbatim (a0 = 1 in
        // the spec, matching our normalized BiquadState). At any other rate
        // we re-derive from the analog prototypes via the RBJ bilinear forms
        // — a documented few-percent approximation away from the shelf corner.

        if abs(sr - 48000.0) < 0.5 {
            // Stage 1 — high-shelf (exact BS.1770-4 48 kHz table).
            preFilter.b0 = 1.53512485958697
            preFilter.b1 = -2.69169618940638
            preFilter.b2 = 1.19839281085285
            preFilter.a1 = -1.69065929318241
            preFilter.a2 = 0.73248077421585
            // Stage 2 — RLB high-pass (exact BS.1770-4 48 kHz table).
            rlbFilter.b0 = 1.0
            rlbFilter.b1 = -2.0
            rlbFilter.b2 = 1.0
            rlbFilter.a1 = -1.99004745483398
            rlbFilter.a2 = 0.99007225036621
            momentaryBlockSize = Int(sr * 0.1)
            return
        }

        // Pre-filter: high-shelf at f = 1681.974 Hz, gain = +3.999843 dB, Q = 0.7071.
        (preFilter.b0, preFilter.b1, preFilter.b2,
         preFilter.a1, preFilter.a2) = highShelfCoeffs(
            sampleRate: sr, freq: 1681.974450955533, gainDB: 3.999843853973, q: 0.7071752369)

        // RLB: high-pass at f = 38.13547 Hz, Q = 0.5003271.
        (rlbFilter.b0, rlbFilter.b1, rlbFilter.b2,
         rlbFilter.a1, rlbFilter.a2) = highPassCoeffs(
            sampleRate: sr, freq: 38.13547087602444, q: 0.5003270373)

        // Block size = 100 ms.
        momentaryBlockSize = Int(sr * 0.1)
    }

    private func highShelfCoeffs(sampleRate: Double, freq: Double, gainDB: Double, q: Double)
        -> (Float, Float, Float, Float, Float) {
        let A  = pow(10, gainDB / 40)
        let w0 = 2 * .pi * freq / sampleRate
        let cw = cos(w0)
        let sw = sin(w0)
        let alpha = sw / (2 * q)

        let b0 =    A * ((A + 1) + (A - 1) * cw + 2 * sqrt(A) * alpha)
        let b1 = -2 * A * ((A - 1) + (A + 1) * cw)
        let b2 =    A * ((A + 1) + (A - 1) * cw - 2 * sqrt(A) * alpha)
        let a0 =         (A + 1) - (A - 1) * cw + 2 * sqrt(A) * alpha
        let a1 =    2 * ((A - 1) - (A + 1) * cw)
        let a2 =         (A + 1) - (A - 1) * cw - 2 * sqrt(A) * alpha

        return (Float(b0/a0), Float(b1/a0), Float(b2/a0), Float(a1/a0), Float(a2/a0))
    }

    private func highPassCoeffs(sampleRate: Double, freq: Double, q: Double)
        -> (Float, Float, Float, Float, Float) {
        let w0 = 2 * .pi * freq / sampleRate
        let cw = cos(w0)
        let sw = sin(w0)
        let alpha = sw / (2 * q)

        let b0 =  (1 + cw) / 2
        let b1 = -(1 + cw)
        let b2 =  (1 + cw) / 2
        let a0 =   1 + alpha
        let a1 =  -2 * cw
        let a2 =   1 - alpha

        return (Float(b0/a0), Float(b1/a0), Float(b2/a0), Float(a1/a0), Float(a2/a0))
    }

    @inline(__always)
    private func push(_ ring: inout [Float], _ value: Float, limit: Int) {
        // Pre-reserve so the steady-state append/removeFirst cycle below never
        // grows or reallocates the backing store on the audio thread: at
        // count == limit the append fills the last reserved slot (capacity
        // limit+1) and removeFirst drops the count back without shrinking.
        if ring.capacity < limit + 1 { ring.reserveCapacity(limit + 1) }
        ring.append(value)
        if ring.count > limit { ring.removeFirst(ring.count - limit) }
    }
}
