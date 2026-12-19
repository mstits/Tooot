/*
 *  PROJECT ToooT (ToooT_Plugins)
 *  Linear-phase EQ via FFT overlap-save convolution.
 *
 *  Classic mastering move: apply an EQ curve without introducing phase distortion.
 *  Unlike minimum-phase biquad EQs, this does NOT shift frequencies against each
 *  other — crucial when layering stems or doing parallel / M/S processing.
 *
 *  Design (corrected): the kernel is a genuine linear-phase FIR of odd length
 *  L = 2049 taps, centered at (L-1)/2 = 1024. It is built by frequency sampling:
 *  the target magnitude (10-band log-frequency interpolation) is laid on the
 *  4096-point bin grid with the linear-phase ramp e^{-j2πk·1024/N}, inverse-FFT'd
 *  to the time domain, Blackman-windowed to its 2049-tap support, and re-FFT'd
 *  once into the full complex kernel spectrum. The windowed truncation is what
 *  makes the *aperiodic* impulse response short enough for overlap-save; without
 *  it the implied kernel is the full 4096-point periodic response and the valid
 *  (non-wrap-around) region is empty — every block would be time-aliased.
 *
 *  With L = 2049 and 4096-point blocks the overlap-save valid region is
 *  [2048, 2048+frames) for any frames ≤ 2048, so the extraction below is exact.
 *  The centered kernel delays the output by 1024 samples:
 *
 *    • `latency` (kAudioUnitProperty_Latency) reports 1024 / sampleRate.
 *    • The master chain has no PDC, so the host should treat the EQ as adding
 *      1024 samples to the master path (exports are not latency-compensated
 *      either — see the KNOWN LIMITATION note in AudioHost.loadAUv3Plugin).
 *    • Warmup emits the plain causal convolution from stream sample 0 — the
 *      outputs are never force-zeroed. For flat gains that is 1024 zero
 *      samples (the centered kernel IS the delay, so a flat EQ is silent for
 *      exactly its latency). For non-flat gains the same window carries the
 *      kernel's causal pre-ring and continues seamlessly — forcing it to
 *      zero would discard the pre-ring and put a step discontinuity at
 *      sample 1024 on hot input.
 *
 *  Cost: ~1024-sample latency, one 4096-pt complex FFT pair per 2048 samples
 *  per channel. CPU-heavier than biquads; slight pre-ringing on sharp
 *  transients with extreme cuts. Standard tradeoffs.
 *
 *  Implementation: 4096-point overlap-save per channel, full COMPLEX FFTs
 *  (vDSP_fft_zip) — no packed-real bin conventions to get wrong, DC and Nyquist
 *  are ordinary bins of the Hermitian kernel spectrum. All scratch is allocated
 *  in init; the render path is allocation-free.
 *
 *  Sample rate: `renderSampleRate` (below) is read each block; the kernel is
 *  rebuilt whenever it changes. Host contract: AudioHost sets it from the
 *  engine's rate right after installing the plugin:
 *      eq.renderSampleRate = au.sampleRate
 */

import Foundation
import AVFoundation
import Accelerate
import os
import ToooT_Core

public final class LinearPhaseEQ: ToooTBaseEffect {

    /// Fixed 10-band design (octave-ish bands spanning 31 Hz – 16 kHz).
    public static let bandCenters: [Float] = [
        31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000
    ]
    public static let numBands = 10

    /// Per-band gain in dB, settable from the main actor. Published to the
    /// render thread under `paramLock` (D-64); this array remains the
    /// main-side readout. Default = flat.
    public private(set) var bandGainsDB: [Float] = Array(repeating: 0, count: numBands)
    public func setBandGain(_ dB: Float, band: Int) {
        guard band >= 0, band < Self.numBands else { return }
        bandGainsDB[band] = dB
        // Publish gains + dirty flag as one unit: the render block snapshots
        // both under the same lock, so a mid-rebuild change either lands
        // before this block's snapshot (rebuilt now) or after it (the flag
        // survives and the next block rebuilds).
        paramLock.withLock { state in
            state.gainsDB[band] = dB
            state.dirty = true
        }
    }

    // ── Kernel-parameter handoff, main actor ↔ render thread (D-64) ──────────
    // bandGainsDB alone is unsynchronized shared state — the render block must
    // never read it directly. The locked state carries the authoritative gains
    // and the rebuild flag; `gainSnapshotRT` is a preallocated buffer the render
    // thread copies into under the lock and is the only thing the kernel
    // builder reads.
    private struct ParamState: Sendable {
        var gainsDB: [Float]
        var dirty: Bool
    }
    private let paramLock = OSAllocatedUnfairLock<ParamState>(initialState: ParamState(
        gainsDB: Array(repeating: 0, count: LinearPhaseEQ.numBands), dirty: true))
    private let gainSnapshotRT: UnsafeMutablePointer<Float>   // numBands floats

    // FFT plumbing. 4096-point complex FFTs; kernel impulse response is 2049 taps.
    private static let fftSize: Int     = 4096
    private static let halfFFT: Int     = 2048   // N/2; max overlap-save block
    private static let kernelLength: Int = 2049  // odd, centered
    private static let kernelLatency: Int = 1024 // (L-1)/2
    private static let logN: vDSP_Length = 12    // log2(4096)
    private let fftSetup: FFTSetup

    /// Sample rate the kernel was designed for. Settable from the main actor;
    /// see the host contract in the header comment. The render thread rebuilds
    /// the kernel whenever this differs from its cached value.
    public var renderSampleRate: Double = 44100

    // Kernel frequency-domain representation — full complex spectrum, length N.
    private let kernelRe: UnsafeMutablePointer<Float>
    private let kernelIm: UnsafeMutablePointer<Float>

    // Kernel-design scratch (used only inside rebuildKernel; allocated once so
    // a mid-stream rebuild never touches the heap).
    private let designRe: UnsafeMutablePointer<Float>
    private let designIm: UnsafeMutablePointer<Float>
    private let window:   UnsafeMutablePointer<Float>   // Blackman, 2049 taps

    // Per-channel overlap-save state: the previous 2048 input samples.
    private let histL: UnsafeMutablePointer<Float>
    private let histR: UnsafeMutablePointer<Float>

    // Persistent render scratch — the render path must never malloc.
    private let workRe: UnsafeMutablePointer<Float>     // N
    private let workIm: UnsafeMutablePointer<Float>     // N
    private let tmpRe:  UnsafeMutablePointer<Float>     // N (complex-mul dest)
    private let tmpIm:  UnsafeMutablePointer<Float>     // N
    private let inScratchL: UnsafeMutablePointer<Float> // halfFFT (pre-conv copy)
    private let inScratchR: UnsafeMutablePointer<Float>

    private var cachedSampleRate: Float = 0

    public override init(componentDescription: AudioComponentDescription,
                         options: AudioComponentInstantiationOptions = []) throws {
        guard let setup = vDSP_create_fftsetup(Self.logN, FFTRadix(kFFTRadix2)) else {
            throw NSError(domain: "LinearPhaseEQ", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "vDSP FFT setup failed"])
        }
        self.fftSetup = setup

        let alloc: (Int) -> UnsafeMutablePointer<Float> = { n in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            p.initialize(repeating: 0, count: n); return p
        }
        kernelRe = alloc(Self.fftSize)
        kernelIm = alloc(Self.fftSize)
        designRe = alloc(Self.fftSize)
        designIm = alloc(Self.fftSize)
        workRe   = alloc(Self.fftSize)
        workIm   = alloc(Self.fftSize)
        tmpRe    = alloc(Self.fftSize)
        tmpIm    = alloc(Self.fftSize)
        histL    = alloc(Self.halfFFT)
        histR    = alloc(Self.halfFFT)
        inScratchL = alloc(Self.halfFFT)
        inScratchR = alloc(Self.halfFFT)
        window   = alloc(Self.kernelLength)
        gainSnapshotRT = alloc(Self.numBands)

        // Symmetric Blackman window over the kernel's full support [0, 2048],
        // centered at 1024. Zero endpoints → the truncated Dirichlet tails of
        // the frequency-sampled response are faded out smoothly.
        for i in 0..<Self.kernelLength {
            let x = Float(i) / Float(Self.kernelLength - 1)
            window[i] = 0.42 - 0.5 * cosf(2 * Float.pi * x)
                       + 0.08 * cosf(4 * Float.pi * x)
        }

        try super.init(componentDescription: componentDescription, options: options)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
        kernelRe.deallocate(); kernelIm.deallocate()
        designRe.deallocate(); designIm.deallocate()
        window.deallocate()
        histL.deallocate(); histR.deallocate()
        workRe.deallocate(); workIm.deallocate()
        tmpRe.deallocate(); tmpIm.deallocate()
        inScratchL.deallocate(); inScratchR.deallocate()
        gainSnapshotRT.deallocate()
    }

    /// Algorithmic latency in samples — the centered FIR's group delay.
    public static let latencySamples: Int = kernelLatency

    /// kAudioUnitProperty_Latency. Hosts (incl. AudioHost.loadAUv3Plugin's PDC
    /// query) read this to delay-compensate. The setter exists because the
    /// Obj-C property is readwrite; latency here is fixed by the design, so
    /// writes are ignored.
    public override var latency: TimeInterval {
        get { Double(Self.kernelLatency) / max(8000.0, renderSampleRate) }
        set { }   // design-fixed; intentionally ignored
    }

    // MARK: - Kernel construction

    /// Log-frequency interpolation of the band gains at `freq` (identical
    /// semantics to the original magnitude grid: clamped below 31 Hz and above
    /// 16 kHz to the end bands). Reads the render-side snapshot — never the
    /// main-actor-owned `bandGainsDB` array.
    @inline(__always)
    private func gainDB(at freq: Float) -> Float {
        if freq < Self.bandCenters[0] {
            return gainSnapshotRT[0]
        }
        if freq >= Self.bandCenters[Self.numBands - 1] {
            return gainSnapshotRT[Self.numBands - 1]
        }
        var i = 0
        while i < Self.numBands - 1 && Self.bandCenters[i + 1] < freq { i += 1 }
        let lo = log10f(Self.bandCenters[i])
        let hi = log10f(Self.bandCenters[i + 1])
        let lg = log10f(freq)
        let t  = hi > lo ? (lg - lo) / (hi - lo) : 0
        return gainSnapshotRT[i] + (gainSnapshotRT[i + 1] - gainSnapshotRT[i]) * t
    }

    /// Builds the complex kernel spectrum from `bandGainsDB` at `sampleRate`.
    /// Runs on the first render after a gain/rate change — a one-off ~1 ms of
    /// DSP (two 4096-pt FFTs + 2049 multiplies), no allocations.
    private func rebuildKernel(sampleRate: Float) {
        let N      = Self.fftSize
        let halfN  = Self.halfFFT
        let center = Float(Self.kernelLatency)

        // 1. Desired linear-phase spectrum on the bin grid:
        //    H[k] = g(f_k) · e^{-j2πk·center/N}   (k = 0…N/2),
        //    Hermitian mirror for k = N/2+1…N-1 so the IFFT is real.
        //    DC (k=0) and Nyquist (k=N/2) are ordinary bins here.
        for k in 0...halfN {
            let freq   = Float(k) * sampleRate / Float(N)
            let g      = powf(10.0, gainDB(at: freq) / 20.0)
            let phase  = -2 * Float.pi * Float(k) * center / Float(N)
            designRe[k] = g * cosf(phase)
            designIm[k] = g * sinf(phase)
        }
        for k in halfN + 1..<N {
            designRe[k] =  designRe[N - k]
            designIm[k] = -designIm[N - k]
        }

        // 2. Impulse response: unscaled inverse complex FFT → h = IFFT(H)/N.
        //    With flat gains H[k] = e^{-j2πk·center/N} and h = δ(center) exactly,
        //    so a flat EQ is bit-exact unity through the whole chain.
        var split = DSPSplitComplex(realp: designRe, imagp: designIm)
        vDSP_fft_zip(fftSetup, &split, 1, Self.logN, FFTDirection(kFFTDirection_Inverse))
        var invN: Float = 1.0 / Float(N)
        vDSP_vsmul(designRe, 1, &invN, designRe, 1, vDSP_Length(N))
        vDSP_vsmul(designIm, 1, &invN, designIm, 1, vDSP_Length(N))

        // 3. Time-limit to the 2049-tap centered support, clear the rest.
        vDSP_vmul(designRe, 1, window, 1, designRe, 1, vDSP_Length(Self.kernelLength))
        vDSP_vclr(designRe + Self.kernelLength, 1, vDSP_Length(N - Self.kernelLength))
        vDSP_vclr(designIm, 1, vDSP_Length(N))

        // 4. Kernel spectrum = FFT(windowed h). The forward FFT below runs IN
        //    PLACE on kernelRe/kernelIm, so the windowed impulse response must
        //    be copied into them FIRST (design → kernel → FFT). The phase-2
        //    code FFT-ed the still-zero kernel buffers and only then (never)
        //    held the design, so the kernel spectrum was flat zero and the EQ
        //    output silence. Stored full-length; the render loop multiplies it
        //    into the input spectrum bin-for-bin.
        memcpy(kernelRe, designRe, N * MemoryLayout<Float>.size)
        memcpy(kernelIm, designIm, N * MemoryLayout<Float>.size)
        var ksplit = DSPSplitComplex(realp: kernelRe, imagp: kernelIm)
        vDSP_fft_zip(fftSetup, &ksplit, 1, Self.logN, FFTDirection(kFFTDirection_Forward))
    }

    // MARK: - Overlap-save convolution on one channel

    /// Processes one sub-block (frames ≤ 2048) of one channel in place.
    ///
    /// `history` holds the 2048 input samples immediately preceding this block
    /// (zeros during warmup, so the first blocks compute the plain causal
    /// convolution from stream sample 0 — pre-ring included, never zeroed).
    @inline(__always)
    private func convolveChannel(input: UnsafeMutablePointer<Float>,
                                 history: UnsafeMutablePointer<Float>,
                                 inScratch: UnsafeMutablePointer<Float>,
                                 frames: Int) {
        let N     = Self.fftSize
        let halfN = Self.halfFFT
        assert(frames <= halfN,
               "LinearPhaseEQ requires frames ≤ halfFFT (2048); caller must split larger blocks.")

        // 0. Snapshot the incoming input for the history slide (output will
        //    overwrite `input` in place).
        memcpy(inScratch, input, frames * MemoryLayout<Float>.size)

        // 1. Work buffer = [history 2048 | input frames | zeros]. The valid
        //    overlap-save outputs land at work indices [2048, 2048+frames).
        memcpy(workRe, history, halfN * MemoryLayout<Float>.size)
        memcpy(workRe + halfN, input, frames * MemoryLayout<Float>.size)
        vDSP_vclr(workRe + halfN + frames, 1, vDSP_Length(N - halfN - frames))
        vDSP_vclr(workIm, 1, vDSP_Length(N))

        // 2. Forward complex FFT.
        var split = DSPSplitComplex(realp: workRe, imagp: workIm)
        vDSP_fft_zip(fftSetup, &split, 1, Self.logN, FFTDirection(kFFTDirection_Forward))

        // 3. Complex multiply by the kernel spectrum (bin-for-bin, all N bins).
        var ksplit = DSPSplitComplex(realp: kernelRe, imagp: kernelIm)
        var tsplit = DSPSplitComplex(realp: tmpRe, imagp: tmpIm)
        vDSP_zvmul(&split, 1, &ksplit, 1, &tsplit, 1, vDSP_Length(N), 1)

        // 4. Inverse FFT (unscaled → N × the circular convolution). vDSP FFTs
        //    transform in place, so copy the product into the work buffers first.
        memcpy(workRe, tmpRe, N * MemoryLayout<Float>.size)
        memcpy(workIm, tmpIm, N * MemoryLayout<Float>.size)
        var outSplit = DSPSplitComplex(realp: workRe, imagp: workIm)
        vDSP_fft_zip(fftSetup, &outSplit, 1, Self.logN, FFTDirection(kFFTDirection_Inverse))
        var invN: Float = 1.0 / Float(N)
        vDSP_vsmul(workRe, 1, &invN, workRe, 1, vDSP_Length(N))

        // 5. Emit the valid overlap-save region [2048, 2048+frames). During
        //    warmup the zero history makes this the plain causal convolution:
        //    flat gains are exactly silent for the first 1024 stream samples
        //    (the centered kernel IS the delay — no forcing needed), and
        //    non-flat gains emit the kernel's causal pre-ring with no step
        //    discontinuity where the latency window ends.
        memcpy(input, workRe + halfN, frames * MemoryLayout<Float>.size)

        // 6. Slide history forward: drop the oldest `frames`, append the
        //    pre-convolution input.
        memmove(history, history + frames, (halfN - frames) * MemoryLayout<Float>.size)
        memcpy(history + (halfN - frames), inScratch, frames * MemoryLayout<Float>.size)
    }

    // MARK: - Render block

    public override var internalRenderBlock: AUInternalRenderBlock {
        return { [weak self] _, _, frameCount, _, outputData, _, _ in
            guard let self else { return noErr }
            let frames = Int(frameCount)
            let abl = UnsafeMutableAudioBufferListPointer(outputData)
            guard abl.count >= 2,
                  let L = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let R = abl[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }

            // D-64: snapshot the kernel parameters under the lock — band gains
            // and the dirty flag move as one unit, so a gain write that lands
            // mid-block is either in this snapshot (rebuilt now) or leaves the
            // flag set for the next block. The snapshot copy lands in a
            // preallocated buffer: no allocation on the render thread.
            var dirty = false
            self.paramLock.withLockUnchecked { state in
                state.gainsDB.withUnsafeBufferPointer { src in
                    memcpy(self.gainSnapshotRT, src.baseAddress!,
                           Self.numBands * MemoryLayout<Float>.size)
                }
                dirty = state.dirty
                state.dirty = false
            }

            // Rebuild the kernel lazily — on a band-gain change or a sample-rate
            // change. No allocations; ~1 ms of DSP on the first affected block.
            let sr = Float(self.renderSampleRate)
            if dirty || sr != self.cachedSampleRate {
                self.cachedSampleRate = sr
                self.rebuildKernel(sampleRate: sr)
            }

            // If the caller's block is bigger than halfFFT (2048), split it.
            // Each chunk emits its overlap-save valid region directly; the
            // zero history during warmup supplies the causal pre-ring / the
            // 1024-sample delay naturally (see the header comment).
            let maxChunk = Self.halfFFT
            var off = 0
            while off < frames {
                let n = min(maxChunk, frames - off)
                self.convolveChannel(input: L.advanced(by: off), history: self.histL,
                                     inScratch: self.inScratchL, frames: n)
                self.convolveChannel(input: R.advanced(by: off), history: self.histR,
                                     inScratch: self.inScratchR, frames: n)
                off += n
            }
            return noErr
        }
    }
}
