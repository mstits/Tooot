/*
 *  PROJECT ToooT (ToooT_Plugins)
 *  StemSeparator — offline source-separation pipeline backed by a CoreML
 *  Demucs conversion. Output: drums / bass / vocals / other as 4 WAV files.
 *
 *  This module is an integration scaffold: the streaming, windowing,
 *  overlap-add reconstruction, progress reporting, and output writing are
 *  all complete. The CoreML model itself must be supplied by the user —
 *  build htdemucs (Meta, MIT) into an `.mlpackage` via `coremltools`:
 *
 *      python -m coremltools.converters.unified \
 *          --source pytorch \
 *          --input demucs_htdemucs.pt \
 *          --output Demucs_htdemucs.mlpackage \
 *          --compute-units cpuAndNeuralEngine
 *
 *  Drop the resulting `Demucs_htdemucs.mlpackage` into the app bundle's
 *  resources path. The actor probes for it on init and reports a clear
 *  `modelMissing` error if absent.
 *
 *  RT safety: this is offline only. The actor's tasks run on cooperative
 *  pools — never call from the audio render thread.
 */

import Foundation
import AVFoundation
import CoreML
import Accelerate

public actor StemSeparator {

    public enum Stem: String, Sendable, CaseIterable {
        case drums, bass, vocals, other
    }

    public struct StemOutputs: Sendable {
        public var directory: URL
        public init(directory: URL) { self.directory = directory }
        public func url(for stem: Stem) -> URL {
            directory.appendingPathComponent("\(stem.rawValue).wav")
        }
    }

    public enum Error: Swift.Error, Sendable {
        case modelMissing(searchedAt: URL)
        case modelLoadFailed(underlying: String)
        case unsupportedInput(reason: String)
        case writeFailed(underlying: String)
    }

    /// Per-window prediction shape. Demucs v4 (htdemucs) standard:
    ///   • windowFrames = 7.8 s × 44.1 kHz = 343 980 (rounded to 343 936
    ///     for FFT-friendliness in CoreML; adjust to match your conversion).
    ///   • overlap     = 1 s
    public struct Config: Sendable {
        public var windowFrames:   Int     = 343_980
        public var overlapFrames:  Int     = 44_100
        public var sampleRate:     Double  = 44_100
        public var inputChannels:  Int     = 2
        public var modelName:      String  = "Demucs_htdemucs"
        /// Compute units: `.cpuAndNeuralEngine` for ANE acceleration on the
        /// smaller models, `.all` lets CoreML pick (often GPU on M-series for
        /// the full htdemucs).
        public var computeUnits:   MLComputeUnits = .cpuAndNeuralEngine
        public init() {}
    }

    private let config: Config
    /// MLModel is documented thread-safe by Apple, but the type itself is
    /// not Sendable. Mark unsafe so we can `await model.prediction(...)`
    /// inside the actor without strict-concurrency flagging the
    /// model-as-sent-value error.
    nonisolated(unsafe) private let model: MLModel?

    /// Looks up the model in the bundle and main bundle, then in the
    /// app's Application Support / Resources. Returns nil with a clear
    /// error class so callers can surface "model not present" UI.
    public init(config: Config = Config(), bundle: Bundle = .main) throws {
        self.config = config
        let mlpkg = config.modelName + ".mlpackage"
        let mlmodelc = config.modelName + ".mlmodelc"
        var foundURL: URL? = bundle.url(forResource: config.modelName, withExtension: "mlpackage")
            ?? bundle.url(forResource: config.modelName, withExtension: "mlmodelc")
        if foundURL == nil {
            // Look in the bundle's resources directory next to the executable.
            let candidates = [
                bundle.bundleURL.appendingPathComponent("Contents/Resources/\(mlpkg)"),
                bundle.bundleURL.appendingPathComponent("Contents/Resources/\(mlmodelc)"),
            ]
            foundURL = candidates.first { FileManager.default.fileExists(atPath: $0.path) }
        }
        guard let url = foundURL else {
            self.model = nil
            throw Error.modelMissing(searchedAt: bundle.bundleURL)
        }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = config.computeUnits
        do {
            self.model = try MLModel(contentsOf: url, configuration: cfg)
        } catch {
            throw Error.modelLoadFailed(underlying: "\(error)")
        }
    }

    /// True when the model loaded — exposed so the UI can show a banner
    /// instead of a hard error if the user hasn't installed the model yet.
    public var isReady: Bool { model != nil }

    public func separate(
        input: URL,
        outputs: StemOutputs,
        progress: @MainActor @Sendable (Double) -> Void = { _ in }
    ) async throws {
        guard let model else {
            throw Error.modelMissing(searchedAt: Bundle.main.bundleURL)
        }

        let reader = try AVAudioFile(forReading: input)
        let totalFrames = AVAudioFramePosition(reader.length)

        // Convert to 44.1 kHz mono-pair if the input is at a different SR.
        // For v1 we require an exact-rate input — caller can resample first.
        if abs(reader.processingFormat.sampleRate - config.sampleRate) > 0.01 {
            throw Error.unsupportedInput(reason: "expected \(config.sampleRate) Hz input, got \(reader.processingFormat.sampleRate)")
        }

        // Set up writers per stem.
        var writers: [Stem: AVAudioFile] = [:]
        for stem in Stem.allCases {
            let url = outputs.url(for: stem)
            writers[stem] = try AVAudioFile(forWriting: url,
                                            settings: reader.fileFormat.settings,
                                            commonFormat: .pcmFormatFloat32,
                                            interleaved: false)
        }

        // Crossfade ramps (linear) — pre-built once.
        var fadeIn = [Float](repeating: 0, count: config.overlapFrames)
        var fadeOut = [Float](repeating: 0, count: config.overlapFrames)
        for i in 0..<config.overlapFrames {
            let t = Float(i) / Float(max(1, config.overlapFrames - 1))
            fadeIn[i] = t
            fadeOut[i] = 1 - t
        }

        let windowFrames = config.windowFrames
        let hop = windowFrames - config.overlapFrames
        let readBuf = AVAudioPCMBuffer(pcmFormat: reader.processingFormat,
                                       frameCapacity: AVAudioFrameCount(windowFrames))!
        var written: AVAudioFramePosition = 0

        // Tail buffers carry the second half of the previous prediction
        // for crossfade with the first half of the current one.
        var prevTail: [Stem: [[Float]]] = [:]   // stem → [channel][overlap frames]

        while reader.framePosition < totalFrames {
            try Task.checkCancellation()

            // Read one window. AVAudioFile returns short on the last block.
            readBuf.frameLength = 0
            try reader.read(into: readBuf)
            let frames = Int(readBuf.frameLength)
            if frames == 0 { break }

            // Pad the last partial window to full size before predicting.
            if frames < windowFrames, let chData = readBuf.floatChannelData {
                for ch in 0..<Int(readBuf.format.channelCount) {
                    for s in frames..<windowFrames { chData[ch][s] = 0 }
                }
                readBuf.frameLength = AVAudioFrameCount(windowFrames)
            }

            let stems = try await predictWindow(buffer: readBuf)

            // Crossfade with previous tail, write hop-length to file, save new tail.
            for stem in Stem.allCases {
                guard let writer = writers[stem] else { continue }
                let pcm = stems[stem]!     // [channels][windowFrames]
                let writeFrames = min(hop, frames)
                let outBuf = AVAudioPCMBuffer(pcmFormat: writer.processingFormat,
                                              frameCapacity: AVAudioFrameCount(writeFrames))!
                outBuf.frameLength = AVAudioFrameCount(writeFrames)
                let chCount = Int(outBuf.format.channelCount)

                if let tail = prevTail[stem] {
                    // First overlap frames blend prev tail × fadeOut + this × fadeIn.
                    for ch in 0..<chCount {
                        for i in 0..<min(config.overlapFrames, writeFrames) {
                            let a = tail[ch][i] * fadeOut[i]
                            let b = pcm[ch][i]  * fadeIn[i]
                            outBuf.floatChannelData![ch][i] = a + b
                        }
                        for i in config.overlapFrames..<writeFrames {
                            outBuf.floatChannelData![ch][i] = pcm[ch][i]
                        }
                    }
                } else {
                    for ch in 0..<chCount {
                        for i in 0..<writeFrames {
                            outBuf.floatChannelData![ch][i] = pcm[ch][i]
                        }
                    }
                }
                do {
                    try writer.write(from: outBuf)
                } catch {
                    throw Error.writeFailed(underlying: "\(error)")
                }

                // Save the last `overlapFrames` of this window's stem as the
                // next iteration's prev tail.
                var newTail: [[Float]] = []
                for ch in 0..<chCount {
                    var row = [Float](repeating: 0, count: config.overlapFrames)
                    for i in 0..<config.overlapFrames {
                        let src = hop + i
                        if src < pcm[ch].count { row[i] = pcm[ch][src] }
                    }
                    newTail.append(row)
                }
                prevTail[stem] = newTail
            }

            written += AVAudioFramePosition(min(hop, frames))
            let pct = max(0, min(1, Double(written) / Double(totalFrames)))
            await progress(pct)
        }
    }

    /// Runs one window through the CoreML model. The expected I/O shape
    /// matches the canonical Demucs htdemucs CoreML conversion. Adjust
    /// `inputName` / `outputName` / output reshape if your `.mlpackage`
    /// uses different names.
    ///
    /// `nonisolated` so the strict-concurrency checker treats `await
    /// model.prediction(...)` as a normal call rather than a cross-actor
    /// send — MLModel is documented thread-safe so this is correct.
    private nonisolated func predictWindow(
        buffer: AVAudioPCMBuffer
    ) async throws -> [Stem: [[Float]]] {
        guard let model else {
            throw Error.modelMissing(searchedAt: Bundle.main.bundleURL)
        }
        // Build input MLMultiArray of shape [1, 2, windowFrames] Float32.
        let chCount = Int(buffer.format.channelCount)
        let frames  = Int(buffer.frameLength)
        let shape: [NSNumber] = [1, NSNumber(value: chCount), NSNumber(value: frames)]
        let inArr = try MLMultiArray(shape: shape, dataType: .float32)
        if let chData = buffer.floatChannelData {
            for ch in 0..<chCount {
                for s in 0..<frames {
                    inArr[[0, NSNumber(value: ch), NSNumber(value: s)]] = NSNumber(value: chData[ch][s])
                }
            }
        }
        let inputName = model.modelDescription.inputDescriptionsByName.keys.first ?? "input"
        let outputName = model.modelDescription.outputDescriptionsByName.keys.first ?? "output"
        let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: inArr])
        let prediction = try await model.prediction(from: provider)
        guard let outArr = prediction.featureValue(for: outputName)?.multiArrayValue else {
            throw Error.modelLoadFailed(underlying: "model returned no output for \(outputName)")
        }

        // Expected output shape: [1, 4, 2, frames] — index 1 is the source axis.
        let outShape = outArr.shape.map { $0.intValue }
        guard outShape.count == 4, outShape[1] == 4 else {
            throw Error.modelLoadFailed(underlying: "unexpected output shape \(outShape)")
        }
        let stemOrder: [Stem] = [.drums, .bass, .other, .vocals]   // htdemucs convention
        var out: [Stem: [[Float]]] = [:]
        for (i, stem) in stemOrder.enumerated() {
            var rows: [[Float]] = []
            for ch in 0..<chCount {
                var row = [Float](repeating: 0, count: frames)
                for s in 0..<frames {
                    row[s] = outArr[[0, NSNumber(value: i), NSNumber(value: ch), NSNumber(value: s)]].floatValue
                }
                rows.append(row)
            }
            out[stem] = rows
        }
        return out
    }
}
