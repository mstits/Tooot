/*
 *  PROJECT ToooT (ToooT_Core)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 */

import Foundation

/// Fixed-layout 256-bit channel bitmask (one bit per tracker channel) for the
/// engine-side mute/solo matrix. Value type with no heap references so it can
/// live inside `EngineSharedState` and be read by the render thread with plain
/// loads; bit SET means the flag is active (so a zero-initialized mask means
/// "everything audible").
public struct ChannelMask: Sendable, BitwiseCopyable {
    public var words: (UInt64, UInt64, UInt64, UInt64)

    public init() { self.words = (0, 0, 0, 0) }

    @inline(__always)
    public func isSet(_ ch: Int) -> Bool {
        guard ch >= 0 && ch < 256 else { return false }
        let bit = UInt64(1) << UInt64(ch & 63)
        switch ch >> 6 {
        case 0:  return words.0 & bit != 0
        case 1:  return words.1 & bit != 0
        case 2:  return words.2 & bit != 0
        default: return words.3 & bit != 0
        }
    }

    @inline(__always)
    public mutating func set(_ ch: Int) {
        guard ch >= 0 && ch < 256 else { return }
        let bit = UInt64(1) << UInt64(ch & 63)
        switch ch >> 6 {
        case 0:  words.0 |= bit
        case 1:  words.1 |= bit
        case 2:  words.2 |= bit
        default: words.3 |= bit
        }
    }
}

/// Atomic state shared between the UI and the Real-Time Audio Thread.
public struct EngineSharedState {
    public var isPlaying: Int32 = 0
    public var currentEngineRow: Int32 = 0
    public var currentPattern: Int32 = 0
    public var currentOrder: Int32 = 0
    
    public var samplesProcessed: Int32 = 0
    public var samplesPerRow: Int32 = 1000
    /// Single-float atomic playhead position: integer part = pattern row [0, 63],
    /// fractional part = within-row progress [0, 1).  Written as ONE 32-bit store
    /// by the audio thread so the Metal draw thread always reads row + frac together —
    /// no torn-read race between currentEngineRow and a separate fractional field.
    public var playheadPosition: Float = 0
    /// mach_absolute_time() captured immediately before playheadPosition is written.
    /// Metal extrapolates playheadPosition forward at display refresh rate (120 Hz)
    /// between the ~5 ms audio callback writes.
    public var fractionalRowHostTime: UInt64 = 0
    /// Seconds per pattern row at the current BPM and ticksPerRow.
    /// Written alongside playheadPosition so extrapolation uses the live tempo.
    public var rowDurationSeconds: Float = 0
    
    public var peakLevel: Float = 0.0
    public var activeVoices: Int32 = 0
    public var masterVolume: Float = 0.8

    // Mastering-grade metering on the master bus. All updated once per render block.
    //
    //  • `truePeak`       — peak of a 4×-oversampled (FIR linear-phase) master, in linear
    //                       amplitude. Use 20·log10(truePeak) for dBTP. Standards: EBU R128
    //                       (broadcast) allows −1 dBTP; Apple / Spotify streaming targets
    //                       −1 dBTP. Catches inter-sample peaks that raw peak misses.
    //  • `lufsMomentary`  — K-weighted loudness over the last 400 ms, in LUFS. Real-time.
    //  • `lufsShortTerm`  — K-weighted loudness over the last 3 s. Real-time.
    //  • `lufsIntegrated` — K-weighted, gated (ITU-R BS.1770-4) over the full playback.
    //                       Updated each block; reset at play start. This is the "program"
    //                       loudness — Spotify −14, Apple Music −16, broadcast R128 −23.
    //  • `phaseCorrelation` — Pearson correlation between L and R over the last 400 ms.
    //                       +1 = mono-compatible, 0 = uncorrelated stereo, −1 = phase-
    //                       inverted (likely a bug or an M/S artefact).
    public var truePeak:         Float = 0.0
    public var lufsMomentary:    Float = -70.0
    public var lufsShortTerm:    Float = -70.0
    public var lufsIntegrated:   Float = -70.0
    public var phaseCorrelation: Float = 1.0
    
    public var isStereoWideEnabled: Int32 = 0
    public var isReverbEnabled: Int32 = 0
    public var isMasterEQEnabled: Int32 = 0
    public var isMetronomeEnabled: Int32 = 0
    public var isMasterLimiterEnabled: Int32 = 1 // On by default for safety
    public var sidechainChannel: Int32 = -1 // -1 = disabled, 0...255 = source channel
    public var sidechainAmount: Float = 0.0 // 0.0 = none, 1.0 = full duck
    /// Opt-in flag for the parallel voice-processing path inside the realtime
    /// render block (see `RTVoiceScheduler` and `AudioRenderNode.renderBlock`).
    /// Defaults to 0 (serial). Set to 1 from the UI to dispatch voice.process()
    /// across a pre-spawned worker pool. Treat as experimental until stress-
    /// validated on representative projects.
    public var realtimeMulticoreEnabled: Int32 = 0
    public var bpm: Int32 = 125
    public var ticksPerRow: Int32 = 6

    /// Engine-side mute/solo matrix (V27-0). The publishing thread writes the
    /// raw per-channel mute/solo flags here (see
    /// `AudioRenderNode.publishMuteSolo`); every render path consults
    /// `isChannelAudible` AFTER the per-channel volume is read, so an
    /// automation lane writing `ch.<N>.volume` can no longer resurrect a
    /// muted channel within one row — the mask gates the mix stage itself,
    /// downstream of every volume write. A zero-initialized mask means
    /// "everything audible", so offline exports (fresh `EngineSharedState`)
    /// are unaffected.
    public var channelMuteMask: ChannelMask = ChannelMask()
    public var channelSoloMask: ChannelMask = ChannelMask()
    /// 1 when at least one channel is soloed — solo then mutes every
    /// non-soloed channel regardless of its mute bit.
    public var anyChannelSolo: Int32 = 0
    /// Algorithmic seed — written by the audio engine each row, read atomically by synthesis
    /// modules in NeuralIntelligenceView.  Encodes: upper 16 bits = pattern×64+row,
    /// lower 16 bits = BPM×ticksPerRow, giving a unique, tempo-aware seed per row.
    public var algSeed: UInt32 = 0
    // Note: per-channel volumes/pans are in RenderResources (AudioRenderNode) and
    // AudioEngine.channelVolumesPtr/channelPansPtr — not duplicated here.

    /// True when channel `ch` contributes to the master/bus mix under the
    /// current mute/solo matrix: unmuted, and — when any channel is soloed —
    /// soloed. Called per voice per render path; plain loads only, no locks,
    /// no allocation.
    @inline(__always)
    public func isChannelAudible(_ ch: Int) -> Bool {
        if channelMuteMask.isSet(ch) { return false }
        if anyChannelSolo != 0 { return channelSoloMask.isSet(ch) }
        return true
    }

    public init() {}
}
