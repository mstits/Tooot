/*
 *  PROJECT ToooT (ToooT_Core)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *
 *  RenderParity — offline/realtime render-parity harness (F-mc).
 *
 *  Drives one deterministic project through the three render paths the
 *  engine ships — the realtime render block, the serial offline render and
 *  the concurrent offline render — and reports the sample-level difference
 *  between their outputs. The UAT suite (sections 74–77) consumes it to pin
 *  the offline master chain to the live one (D-10) and the bus-return
 *  ordering across both paths (D-36).
 *
 *  The harness is test machinery, not render code: nothing here runs on the
 *  audio thread, and every allocation happens at fixture build time.
 */

import Foundation
import AVFoundation
import AudioToolbox
import Accelerate

// MARK: - RenderParityProject

/// Deterministic project description the harness renders. Kept small on
/// purpose: every knob exists because a parity case needs to control it
/// (voice count for the concurrent fp-reorder bound, velocity for the
/// under-unity linearity precondition of the bus-ordering case, …).
public struct RenderParityProject: Sendable {
    public var bpm: Int32
    public var ticksPerRow: Int32
    /// Order-list length; the list is the identity [0, 1, …] and every
    /// pattern carries the same events, so playback is uniform.
    public var songPatterns: Int
    /// Channels 0..<soundingChannels fire a noteOn on every
    /// `retriggerEveryRows` rows of every pattern (instrument ch+1).
    public var soundingChannels: Int
    public var retriggerEveryRows: Int
    public var velocity: Float
    /// Peak amplitude of the shared looping saw wave.
    public var sawAmplitude: Float

    public init(bpm: Int32 = 120,
                ticksPerRow: Int32 = 6,
                songPatterns: Int = 2,
                soundingChannels: Int = 8,
                retriggerEveryRows: Int = 4,
                velocity: Float = 0.5,
                sawAmplitude: Float = 0.5) {
        self.bpm = bpm
        self.ticksPerRow = ticksPerRow
        self.songPatterns = songPatterns
        self.soundingChannels = soundingChannels
        self.retriggerEveryRows = retriggerEveryRows
        self.velocity = velocity
        self.sawAmplitude = sawAmplitude
    }
}

// MARK: - RenderParityReport

/// Result of one sample-level comparison between two rendered passes.
public struct RenderParityReport: Sendable {
    public let framesCompared: Int
    public let maxAbsDiff: Float
    public let rmsDiff: Double
}

// MARK: - RenderParityHarness

/// Builds a deterministic fixture, renders it through each render path and
/// compares the outputs. One harness owns one `RenderResources` +
/// `AudioRenderNode` pair and its fixture slabs; call `resetTransport`
/// between passes so every path starts from the identical transport state.
///
/// Parity contract this harness makes assertable (see UAT 74–77):
///   • realtime render block vs `renderOffline` — bit-exact over an
///     in-song window, provided the pass uses no sidechain source, no
///     per-channel plugin latency (PDC rings at 0) and no aux sends. All
///     three are live-path-only stages (ducking and PDC live in the render
///     block; aux-bus summing lives in the CoreAudio wrapper), so with them
///     quiescent both paths execute the identical operation sequence —
///     same `processTickSequencer` dispatch, same per-segment voice
///     processing, same mixing order, same metronome sample loop, same
///     master limiter/tanh stage — on the same fp inputs.
///   • `renderOffline` vs `renderOfflineConcurrent` — ≤1e-3 absolute: the
///     concurrent path's `mixLock` acquisition order is nondeterministic,
///     so fp32 partial sums reorder (~N·ε, ε ≈ 1.19e-7; the same bound UAT
///     53 defends).
/// The comparison window must sit INSIDE the song: the offline paths stop
/// at the song end while the realtime block wraps, so tail behaviour is
/// out of scope by design (use `framesForRows` to size the window).
public final class RenderParityHarness {

    public let resources: RenderResources
    public let node: AudioRenderNode
    public let statePtr: UnsafeMutablePointer<EngineSharedState>
    public let maxFrames: Int
    public let project: RenderParityProject
    public let sampleRate: Double

    private let bank: UnifiedSampleBank
    private let eventSlab: UnsafeMutablePointer<TrackerEvent>
    private let instSlab: UnsafeMutablePointer<Instrument>
    private let envSlab: UnsafeMutablePointer<Int32>
    private let snapshot: SongSnapshot
    /// Persistent stereo AudioBufferList the realtime driver re-points at
    /// each slice of the destination — the render block writes through
    /// `bufList[0]/[1]` exactly like a host would.
    private let rtABL: UnsafeMutableAudioBufferListPointer

    /// Samples per pattern row at the project's tempo — the same formula
    /// the tick clock uses (`samplesPerTick = sampleRate * 2.5 / bpm`).
    public var samplesPerRow: Double {
        (sampleRate * 2.5) / Double(max(32, project.bpm)) * Double(project.ticksPerRow)
    }

    /// Builds the fixture: a looping saw wave in the bank, one instrument
    /// per sounding channel pointing at it, and the retrigger grid written
    /// into every pattern of the identity order list.
    public init(project: RenderParityProject = RenderParityProject(),
                sampleRate: Double = 44100,
                maxFrames: Int = 4096) {
        precondition(maxFrames > 0, "RenderParityHarness: maxFrames must be positive")
        self.project = project
        self.sampleRate = sampleRate
        self.maxFrames = maxFrames

        let bankLen = 1024
        let bank = UnifiedSampleBank(capacity: bankLen)
        // Saw wave, fast to compute, non-zero everywhere — every voice
        // resamples the same PCM at a different step so the mix exercises
        // the interpolator, not just accumulation.
        for i in 0..<bankLen {
            bank.samplePointer[i] = (Float(i) / Float(bankLen / 2) - 1.0) * project.sawAmplitude
        }
        self.bank = bank

        let slabCount = kMaxChannels * 64 * 100
        let evSlab = UnsafeMutablePointer<TrackerEvent>.allocate(capacity: slabCount)
        evSlab.initialize(repeating: .empty, count: slabCount)
        self.eventSlab = evSlab

        let inSlab = UnsafeMutablePointer<Instrument>.allocate(capacity: 256)
        inSlab.initialize(repeating: Instrument(), count: 256)
        self.instSlab = inSlab
        for ch in 0..<max(1, project.soundingChannels) {
            var inst = Instrument()
            var region = SampleRegion(offset: 0, length: bankLen)
            region.loopStart = 0
            region.loopLength = bankLen
            region.loopType = .classic
            inst.setSingleRegion(region)
            inSlab[ch + 1] = inst
        }

        let eSlab = UnsafeMutablePointer<Int32>.allocate(capacity: 256)
        eSlab.initialize(repeating: 0, count: 256)
        self.envSlab = eSlab

        let patterns = max(1, project.songPatterns)
        let step = max(1, project.retriggerEveryRows)
        for p in 0..<patterns {
            for row in stride(from: 0, to: 64, by: step) {
                for ch in 0..<max(1, project.soundingChannels) {
                    evSlab[(p * 64 + row) * kMaxChannels + ch] = TrackerEvent(
                        type: .noteOn,
                        channel: UInt8(ch),
                        instrument: UInt8(ch + 1),
                        value1: 220.0 * Float(1.0 + Double(ch) * 0.05),
                        value2: project.velocity)
                }
            }
        }

        let snap = SongSnapshot(events: evSlab, instruments: inSlab,
                                orderList: Array(0..<patterns),
                                songLength: patterns,
                                volEnv: eSlab, panEnv: eSlab, pitchEnv: eSlab)
        self.snapshot = snap

        let st = UnsafeMutablePointer<EngineSharedState>.allocate(capacity: 1)
        st.initialize(to: EngineSharedState())
        self.statePtr = st

        let res = RenderResources(maxFrames: maxFrames)
        self.resources = res
        self.node = AudioRenderNode(resources: res, statePtr: st, bank: bank,
                                    eventBuffer: AtomicRingBuffer<TrackerEvent>(capacity: 16),
                                    sampleRate: sampleRate)
        node.swapSnapshot(snap)

        // Persistent 2-buffer AudioBufferList (same allocation pattern as
        // RenderBlockWrapper's bus lists); the driver re-points mData at
        // each destination slice before every render-block call.
        let abl = AudioBufferList.allocate(maximumBuffers: 2)
        abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil)
        abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil)
        self.rtABL = abl
    }

    deinit {
        eventSlab.deallocate()
        instSlab.deallocate()
        envSlab.deallocate()
        statePtr.deallocate()
        free(rtABL.unsafeMutablePointer)
    }

    // MARK: Pass setup

    /// Resets the transport, the master-chain state and the mix slabs so
    /// the next pass starts from the identical state regardless of which
    /// path rendered last. Every parity comparison MUST call this before
    /// each render — the render paths carry tick phase, limiter envelopes
    /// and voice state across calls by design.
    public func resetTransport(masterVolume: Float = 1.0,
                               limiterEnabled: Bool = true,
                               metronomeEnabled: Bool = false) {
        node.resetForPlayback()          // tick phase, samplesProcessed, voices, offline limiter
        node.resetOfflineTickPhase()     // offline tick phase + offline limiter gain
        statePtr.pointee.isPlaying = 1
        statePtr.pointee.bpm = project.bpm
        statePtr.pointee.ticksPerRow = project.ticksPerRow
        statePtr.pointee.masterVolume = masterVolume
        statePtr.pointee.currentOrder = 0
        statePtr.pointee.currentEngineRow = 0
        statePtr.pointee.isMasterLimiterEnabled = limiterEnabled ? 1 : 0
        statePtr.pointee.isMetronomeEnabled = metronomeEnabled ? 1 : 0
        // Live-path-only stages stay quiescent so the paths stay comparable
        // (see the parity contract in the class header).
        statePtr.pointee.sidechainChannel = -1
        statePtr.pointee.sidechainAmount = 0
        statePtr.pointee.realtimeMulticoreEnabled = 0
        resources.limiterGain = 1.0
        resources.metronomeAmplitude = 0
        resources.metronomePhase = 0
        resources.sidechainPeak = 0
    }

    /// Restores the mix slabs the render paths read (faders, pans, sends,
    /// bus volumes, PDC rings) to their fresh-`RenderResources` values.
    /// The bus-ordering case flips these between passes; everything else
    /// leaves them at the init defaults.
    public func resetMixState() {
        for ch in 0..<kMaxChannels {
            resources.channelVolumes[ch] = 1.0
            resources.channelPans[ch] = 0.5
            for b in 0..<kAuxBusCount {
                resources.sendAmounts[ch * kAuxBusCount + b] = 0
            }
            resources.channelLatencies[ch] = 0
            resources.delayIndices[ch] = 0
        }
        for b in 0..<kAuxBusCount {
            resources.busVolumes[b] = 1.0
        }
    }

    // MARK: Path drivers

    /// Drives the realtime render block in `maxFrames` slices — the same
    /// segmentation the offline paths chunk at, which is what makes the
    /// two outputs sample-alignable. Writes exactly `frames` frames.
    /// `frames` must be a multiple of `maxFrames` so every slice lines up
    /// with the offline chunking (a partial trailing slice would shift the
    /// tick-phase seams relative to the offline pass).
    @discardableResult
    public func renderRealtime(frames: Int,
                               intoL l: UnsafeMutablePointer<Float>,
                               intoR r: UnsafeMutablePointer<Float>) -> Int {
        precondition(frames > 0 && frames % maxFrames == 0,
                     "RenderParityHarness.renderRealtime: frames must be a positive multiple of maxFrames")
        let block = node.renderBlock
        var written = 0
        while written < frames {
            let n = min(frames - written, maxFrames)
            rtABL[0] = AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(n * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(l.advanced(by: written)))
            rtABL[1] = AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(n * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(r.advanced(by: written)))
            var ts = AudioTimeStamp()
            var flags = AudioUnitRenderActionFlags()
            _ = block(&flags, &ts, UInt32(n), 0, rtABL.unsafeMutablePointer, nil, nil)
            written += n
        }
        return written
    }

    /// Drives one offline path with the same `maxFrames` chunking the
    /// realtime driver uses (a single `renderOffline` call chunks at
    /// `RenderResources.maxFrames` internally, so one call with a
    /// multiple-of-`maxFrames` count segments identically to the export
    /// loop's per-buffer calls). Writes exactly `frames` frames unless the
    /// song ends first.
    @discardableResult
    public func renderOffline(frames: Int,
                              intoL l: UnsafeMutablePointer<Float>,
                              intoR r: UnsafeMutablePointer<Float>,
                              concurrent: Bool) -> Int {
        precondition(frames > 0 && frames % maxFrames == 0,
                     "RenderParityHarness.renderOffline: frames must be a positive multiple of maxFrames")
        if concurrent {
            return node.renderOfflineConcurrent(frames: frames, snap: snapshot,
                                                state: statePtr, bufferL: l, bufferR: r)
        }
        return node.renderOffline(frames: frames, snap: snapshot,
                                  state: statePtr, bufferL: l, bufferR: r)
    }

    /// Frames worth of `rows` pattern rows, floored to a multiple of
    /// `maxFrames` so callers get a comparison window that is both inside
    /// the song (keep `rows` well under `64 * songPatterns`) and chunk-aligned.
    public func framesForRows(_ rows: Int) -> Int {
        let f = Int((Double(rows) * samplesPerRow).rounded(.down))
        return f - (f % maxFrames)
    }

    // MARK: Comparison

    /// Sample-level difference between two stereo renders.
    public static func compare(_ aL: UnsafePointer<Float>, _ aR: UnsafePointer<Float>,
                               _ bL: UnsafePointer<Float>, _ bR: UnsafePointer<Float>,
                               frames: Int) -> RenderParityReport {
        var maxDiff: Float = 0
        var sq: Double = 0
        for i in 0..<frames {
            let dL = aL[i] - bL[i]
            let dR = aR[i] - bR[i]
            maxDiff = max(maxDiff, abs(dL), abs(dR))
            sq += Double(dL * dL + dR * dR)
        }
        let rms = frames > 0 ? (sq / Double(2 * frames)).squareRoot() : 0
        return RenderParityReport(framesCompared: frames, maxAbsDiff: maxDiff, rmsDiff: rms)
    }

    /// Peak absolute sample over both channels.
    public static func peak(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>,
                            frames: Int) -> Float {
        var peakL: Float = 0
        var peakR: Float = 0
        vDSP_maxmgv(l, 1, &peakL, vDSP_Length(frames))
        vDSP_maxmgv(r, 1, &peakR, vDSP_Length(frames))
        return max(peakL, peakR)
    }
}
