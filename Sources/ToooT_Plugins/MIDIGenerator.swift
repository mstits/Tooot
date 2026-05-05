/*
 *  PROJECT ToooT (ToooT_Plugins)
 *  MIDIGenerator — offline transformer-based MIDI generation actor.
 *
 *  Like `StemSeparator`, this is an integration scaffold: tokenization,
 *  model loading, autoregressive sampling loop, and `[ClipMIDIEvent]`
 *  conversion are implemented; the actual transformer must be supplied
 *  as a CoreML `.mlpackage`.
 *
 *  Convert one of these MIT/Apache-2.0 models with coremltools:
 *    • Magenta MusicTransformer (Apache 2.0)
 *    • Anticipation / Mistral-MIDI (MIT)
 *
 *  Drop the resulting `MIDITransformer.mlpackage` into the app bundle
 *  resources. The actor probes for it on init and reports a clear
 *  `modelMissing` error if absent.
 *
 *  Output format: a list of `ClipMIDIEvent` ready to drop into a `.midi`
 *  arrangement clip. The render path already consumes that.
 *
 *  RT safety: this is offline. Never call from the audio render thread.
 */

import Foundation
import CoreML
import ToooT_Core

public actor MIDIGenerator {

    public struct Prompt: Sendable {
        public var keyRoot: Int             // MIDI note number (C4 = 60)
        public var modeIsMinor: Bool
        public var lengthBeats: Double
        public var temperature: Float       // 0.7 typical
        public var seed: UInt64?
        /// Optional textual style hint passed to the tokenizer if the
        /// converted model accepts text conditioning. For pure-MIDI models
        /// this is ignored.
        public var styleHint: String?
        public init(keyRoot: Int = 60, modeIsMinor: Bool = false,
                    lengthBeats: Double = 16, temperature: Float = 0.7,
                    seed: UInt64? = nil, styleHint: String? = nil) {
            self.keyRoot = keyRoot; self.modeIsMinor = modeIsMinor
            self.lengthBeats = lengthBeats; self.temperature = temperature
            self.seed = seed; self.styleHint = styleHint
        }
    }

    public enum Error: Swift.Error, Sendable {
        case modelMissing(searchedAt: URL)
        case modelLoadFailed(underlying: String)
        case generationFailed(underlying: String)
    }

    public struct Config: Sendable {
        public var modelName: String       = "MIDITransformer"
        public var maxTokens: Int          = 1024
        public var vocabSize: Int          = 388     // Magenta default vocabulary
        public var contextSize: Int        = 256
        public var computeUnits: MLComputeUnits = .cpuAndNeuralEngine
        public init() {}
    }

    private let config: Config
    nonisolated(unsafe) private let model: MLModel?

    public init(config: Config = Config(), bundle: Bundle = .main) throws {
        self.config = config
        var found: URL? = bundle.url(forResource: config.modelName, withExtension: "mlpackage")
            ?? bundle.url(forResource: config.modelName, withExtension: "mlmodelc")
        if found == nil {
            let candidates = [
                bundle.bundleURL.appendingPathComponent("Contents/Resources/\(config.modelName).mlpackage"),
                bundle.bundleURL.appendingPathComponent("Contents/Resources/\(config.modelName).mlmodelc"),
            ]
            found = candidates.first { FileManager.default.fileExists(atPath: $0.path) }
        }
        guard let url = found else {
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

    public var isReady: Bool { model != nil }

    public func generate(prompt: Prompt) async throws -> [ClipMIDIEvent] {
        guard let model else {
            throw Error.modelMissing(searchedAt: Bundle.main.bundleURL)
        }
        // Seed tokens: encode key + mode as the first few "control" tokens,
        // then run autoregressive sampling until we hit lengthBeats worth of
        // events or maxTokens. This is the typical Magenta/Anticipation
        // convention — adjust to your model's vocabulary.
        var tokens: [Int] = encodePromptTokens(prompt)
        let stopAfter = min(config.maxTokens, tokens.count + Int(prompt.lengthBeats * 16))

        while tokens.count < stopAfter {
            try Task.checkCancellation()
            let context = Array(tokens.suffix(config.contextSize))
            let next = try predictNextToken(context: context, temperature: prompt.temperature)
            tokens.append(next)
            if isEndToken(next) { break }
        }

        return try decodeTokensToEvents(tokens, prompt: prompt)
    }

    // MARK: - Tokenization

    /// Magenta-style "performance" event vocabulary:
    ///   0      — pad
    ///   1      — start-of-sequence
    ///   2      — end-of-sequence
    ///   3..130 — note-on (note 0..127)
    ///   131..258 — note-off (note 0..127)
    ///   259..386 — time-shift (10 ms..1.28 s in 10 ms steps)
    ///   387    — velocity bin marker (followed by next noteOn)
    private nonisolated func encodePromptTokens(_ prompt: Prompt) -> [Int] {
        // Keep it simple: SOS plus a single "establish key" note at root.
        return [1, 3 + prompt.keyRoot, 131 + prompt.keyRoot]
    }

    private nonisolated func isEndToken(_ token: Int) -> Bool { token == 2 }

    private nonisolated func predictNextToken(
        context: [Int],
        temperature: Float
    ) throws -> Int {
        guard let model else { throw Error.modelMissing(searchedAt: Bundle.main.bundleURL) }
        let inArr = try MLMultiArray(shape: [1, NSNumber(value: context.count)],
                                     dataType: .int32)
        for (i, t) in context.enumerated() {
            inArr[[0, NSNumber(value: i)]] = NSNumber(value: t)
        }
        let inputName = model.modelDescription.inputDescriptionsByName.keys.first ?? "tokens"
        let outputName = model.modelDescription.outputDescriptionsByName.keys.first ?? "logits"
        let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: inArr])
        let prediction = try model.prediction(from: provider, options: MLPredictionOptions())
        guard let logits = prediction.featureValue(for: outputName)?.multiArrayValue else {
            throw Error.generationFailed(underlying: "no logits in model output")
        }
        // Logits shape: [1, contextLen, vocab] — take the last position.
        let shape = logits.shape.map { $0.intValue }
        guard shape.count >= 2 else {
            throw Error.generationFailed(underlying: "unexpected logits shape \(shape)")
        }
        let lastIdx = shape[shape.count - 2] - 1
        let vocab = shape.last!
        var probs = [Float](repeating: 0, count: vocab)
        var maxLogit: Float = -.infinity
        for v in 0..<vocab {
            let key: [NSNumber] = shape.count == 3
                ? [0, NSNumber(value: lastIdx), NSNumber(value: v)]
                : [NSNumber(value: lastIdx), NSNumber(value: v)]
            let f = logits[key].floatValue / max(0.01, temperature)
            probs[v] = f
            if f > maxLogit { maxLogit = f }
        }
        // Softmax then sample.
        var sum: Float = 0
        for v in 0..<vocab { probs[v] = expf(probs[v] - maxLogit); sum += probs[v] }
        if sum > 0 { for v in 0..<vocab { probs[v] /= sum } }
        let r = Float.random(in: 0..<1)
        var acc: Float = 0
        for v in 0..<vocab {
            acc += probs[v]
            if r <= acc { return v }
        }
        return vocab - 1
    }

    /// Decodes a Magenta-style performance token stream into beat-keyed
    /// `ClipMIDIEvent` records. Time-shift tokens advance the cursor;
    /// note-on/off tokens emit events.
    private nonisolated func decodeTokensToEvents(
        _ tokens: [Int],
        prompt: Prompt
    ) throws -> [ClipMIDIEvent] {
        var beat: Double = 0
        var lastVelocity: Int = 100
        var out: [ClipMIDIEvent] = []
        let secsPerBeat = 60.0 / 120.0   // assume 120 bpm at decode time
        for t in tokens {
            switch t {
            case 1, 2: continue
            case 3...130:
                let note = t - 3
                out.append(ClipMIDIEvent(beatOffset: beat, kind: .noteOn,
                                         note: note, velocity: lastVelocity,
                                         instrument: 1))
            case 131...258:
                let note = t - 131
                out.append(ClipMIDIEvent(beatOffset: beat, kind: .noteOff,
                                         note: note, velocity: 0, instrument: 1))
            case 259...386:
                let stepMs = (t - 259 + 1) * 10
                beat += Double(stepMs) / 1000.0 / secsPerBeat
            case 387:
                // Velocity-bin marker — the next note-on uses the velocity
                // implied by the *following* token (bins of 4). Simplified
                // here: leave lastVelocity alone.
                break
            default:
                break
            }
            if beat >= prompt.lengthBeats { break }
        }
        return out
    }
}
