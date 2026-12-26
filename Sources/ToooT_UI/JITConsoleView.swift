/*
 *  PROJECT ToooT (ToooT_UI)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *  ToooTShell JIT 3.0 — High-Performance DAW Scripting.
 */

import SwiftUI
import Foundation
import ToooT_Core
import ToooT_Plugins
import Accelerate

// MARK: - ToooTShell Engine

@MainActor
public final class JITInterpreter: ObservableObject {
    @Published var consoleOutput: String = "ToooTShell v3.0 [Apple Silicon Optimized]\nType 'help' for technical reference.\n"
    @Published var variables: [String: Double] = [:]
    @Published var macros: [String: String] = [:]

    internal unowned var state: PlaybackState
    internal unowned var timeline: Timeline?
    /// Set externally after init — JIT needs host for freeze/autosave/export/panic/TTS.
    public weak var host: AudioHost?
    /// Scoped scale for `quantize` / `note-in-scale` commands.
    public var activeScale: ScaleSet = .chromatic
    public var scaleRoot: Int = 60
    /// Velocity written on every noteOn the shell generates. The engine reads
    /// `value2 >= 0` as the voice velocity (0 produces a silent voice — only
    /// `value2 < 0` means "instrument defaultVolume"), and TrackerEvent's
    /// memberwise default is 0, so every generator MUST pass an explicit one.
    public var defaultNoteVelocity: Float = 0.8

    public init(state: PlaybackState, timeline: Timeline?) {
        self.state = state
        self.timeline = timeline
    }
    
    func appendOutput(_ line: String, isError: Bool = false) {
        let prefix = isError ? "![ERR] " : ""
        consoleOutput += prefix + line + "\n"
    }
    
    public func run(_ script: String) {
        let lines = script.components(separatedBy: .newlines)
        var i = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("//") { i += 1; continue }
            if line.lowercased().hasPrefix("loop ") {
                let tokens = line.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                if tokens.count >= 2, let count = Int(resolve(tokens[1])),
                   let open = line.firstIndex(of: "{") {
                    // Inline one-liner (`loop 4 { note 0 1 60 }`): scan to the
                    // `}` that balances the opening brace — honouring nested
                    // braces — and execute just that text as the body.
                    var depth = 0; var close: String.Index? = nil
                    var j = open
                    while j < line.endIndex {
                        if line[j] == "{" { depth += 1 }
                        else if line[j] == "}" {
                            depth -= 1
                            if depth == 0 { close = j; break }
                        }
                        j = line.index(after: j)
                    }
                    if let close {
                        // Run the brace body `count` times — the inline form
                        // honours the loop count exactly like the block form.
                        let body = String(line[line.index(after: open)..<close])
                        for _ in 0..<max(0, count) { run(body) }
                    } else {
                        // Multi-line block: consume body lines up to a `}` line.
                        var block = ""; var depth = 0; i += 1
                        while i < lines.count {
                            let l = lines[i]; if l.contains("{") { depth += 1 }; if l.contains("}") { if depth == 0 { break }; depth -= 1 }; block += l + "\n"; i += 1
                        }
                        for _ in 0..<max(0, count) { run(block) }
                    }
                }
            } else { executeLine(line) }
            i += 1
        }
    }
    
    private func executeLine(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("$") && trimmed.contains("=") {
            let parts = trimmed.components(separatedBy: "=")
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            let expr = parts[1].trimmingCharacters(in: .whitespaces)
            if let val = evaluate(expr) { variables[name] = val; return }
        }
        let toks = trimmed.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        guard !toks.isEmpty else { return }
        let cmd = toks[0].lowercased(); let args = toks.dropFirst().map { resolve($0) }
        switch cmd {
        case "print": appendOutput(args.joined(separator: " "))
        case "bpm": handleBPM(args)
        case "vol", "volume": handleVolume(args)
        case "ch": handleChannel(args)
        case "euclid": handleEuclid(args)
        case "tidal": handleTidal(args, raw: trimmed)
        case "note": handleNote(args)
        case "clear": handleClear(args)
        case "transpose": handleTranspose(args)
        case "humanize": handleHumanize(args)
        case "evolve": handleEvolve(args)
        case "shuffle": handleShuffle(args)
        case "reverse": handleReverse(args)
        case "fill": handleFill(args)
        case "copy": handleCopy(args)
        case "arp": handleArp(args)
        case "fade": handleFade(args)
        case "inst": handleInst(args)
        case "undo": state.undo(); refresh()
        case "redo": state.redo(); refresh()
        // D-90: transport posts carry this window's AudioHost.instanceID so
        // only this window's transport responds.
        case "play": NotificationCenter.default.post(name: NSNotification.Name("TransportToggle"), object: host?.instanceID)
        case "pause":
            // Real pause — keeps the engine playhead (Timeline.pause), unlike
            // `stop` which resets to row 0.
            timeline?.pause()
            appendOutput("Paused — resume keeps the playhead")
        case "unpause", "resume":
            timeline?.resume()
        case "stop": NotificationCenter.default.post(name: NSNotification.Name("TransportStop"), object: host?.instanceID)
        case "status": printStatus()
        case "help", "?": printHelp()
        case "macro": handleMacro(trimmed)

        // ── v4 expanded command set — everything ToooT ships should be here ─────

        case "panic":
            host?.midiPanic(state: state)
            appendOutput("MIDI panic — all notes off")

        case "autosave":
            if let h = host { h.autosave(state: state); appendOutput("Autosaved to ~/Library/Application Support/ToooT/autosave/") }

        case "freeze":
            guard let h = host, let ch = args.first.flatMap({ Int($0) }) else { appendOutput("freeze <ch>", isError: true); return }
            if let inst = h.freezeChannel(ch - 1, state: state) {
                appendOutput("Froze ch\(ch) → instrument \(inst)")
            }

        case "stems":
            guard let h = host else { return }
            let dir = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first!
                .appendingPathComponent("ToooT Stems", isDirectory: true)
            Task { @MainActor in
                try? await h.exportStems(to: dir, state: state)
                self.appendOutput("Stems exported to \(dir.path)")
            }

        case "export":
            // `export master|mastered [spotify|apple|youtube|ebu] [path]`
            guard let h = host else { return }
            let target: MasteringExport.LoudnessTarget? = {
                guard args.count >= 2 else { return nil }
                switch args[1].lowercased() {
                case "spotify":  return .spotify
                case "apple":    return .appleMusic
                case "youtube":  return .youtube
                case "ebu":      return .ebuR128
                case "amazon":   return .amazonMusic
                default: return nil
                }
            }()
            let url = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first!
                .appendingPathComponent("\(state.songTitle).wav")
            let opts = target.map {
                AudioHost.ExportOptions(loudnessTarget: $0, ditherMode: .tpdf, ditherBits: 16)
            } ?? .raw
            Task { @MainActor in
                let report = try? await h.exportAudio(to: url, state: state, options: opts)
                if let r = report {
                    self.appendOutput(String(format: "Exported %@ — target %.1f LUFS, gain ×%.3f",
                                             url.lastPathComponent, r.measuredLUFS, r.gainApplied))
                } else {
                    self.appendOutput("Exported \(url.lastPathComponent) (raw)")
                }
            }

        case "stretch":
            // `stretch <inst> <factor>` — SOLA time-stretch on the instrument's first region.
            guard let h = host, args.count >= 2, let id = Int(args[0]), let f = Float(args[1]) else { return }
            if let bank = h.trackerAU?.sampleBank,
               let region = state.instruments[id]?.regions.0,
               region.length > 0 {
                let newLen = OfflineDSP.timeStretch(bank: bank, offset: region.offset,
                                                   length: region.length, factor: f)
                appendOutput("Stretched inst \(id) × \(f) → \(newLen) frames")
            }

        case "pitch", "pitchshift":
            guard let h = host, args.count >= 2, let id = Int(args[0]), let semi = Float(args[1]) else { return }
            if let bank = h.trackerAU?.sampleBank,
               let region = state.instruments[id]?.regions.0,
               region.length > 0 {
                _ = OfflineDSP.pitchShift(bank: bank, offset: region.offset,
                                          length: region.length, semitones: semi)
                appendOutput("Pitch-shifted inst \(id) by \(semi) semi")
            }

        case "send":
            // `send <ch> <bus> <amount>` (0..1).
            guard args.count >= 3, let ch = Int(args[0]), let bus = Int(args[1]),
                  let amt = Float(args[2]) else { return }
            state.setSend(channel: ch - 1, bus: bus - 1, amount: amt)
            appendOutput("ch \(ch) → bus \(bus) = \(amt)")

        case "busvol":
            guard args.count >= 2, let bus = Int(args[0]), let v = Float(args[1]) else { return }
            state.setBusVolume(v, bus: bus - 1)

        case "scale":
            // `scale major|minor|dorian|pentatonicMinor|...` [root-midi]
            guard let first = args.first, let s = ScaleSet(rawValue: first) else {
                appendOutput("Available: " + ScaleSet.allCases.map(\.rawValue).joined(separator: ", ")); return
            }
            self.activeScale = s
            if args.count >= 2, let root = Int(args[1]) { self.scaleRoot = root }
            appendOutput("Scale: \(s.rawValue), root MIDI \(scaleRoot)")

        case "quantize":
            // `quantize <ch>` — snaps every note on channel to the active scale.
            guard let ch = args.first.flatMap({ Int($0) }) else { return }
            state.snapshotForUndo(label: "Quantize ch\(ch)")
            for r in 0..<64 {
                guard let idx = slabIndex(row: r, ch: ch) else { continue }
                let ev = state.sequencerData.events[idx]
                guard ev.type == .noteOn, ev.value1 > 0 else { continue }
                state.sequencerData.events[idx].value1 =
                    MusicTheory.quantize(frequency: ev.value1,
                                         rootMIDI: scaleRoot, scale: activeScale)
            }
            refresh()

        case "chord":
            // `chord <row> <ch> <root-midi> <major|minor|maj7|...>`
            guard args.count >= 4, let row = Int(args[0]), let ch = Int(args[1]),
                  let root = Int(args[2]),
                  let q = MusicTheory.ChordQuality(rawValue: args[3]),
                  let baseIdx = slabIndex(row: row, ch: ch) else { return }
            state.snapshotForUndo(label: "Chord")
            let notes = MusicTheory.chord(rootMIDI: root, quality: q)
            for (i, midi) in notes.enumerated() {
                let targetCh = ch - 1 + i
                // Cap at the 255th (0-based) channel — the MAD channel-count
                // header byte cannot express 256 channels.
                guard targetCh < kMaxChannels - 1 else { break }
                // Consecutive channels sit kMaxChannels apart in the slab,
                // so each chord note offsets the validated base index.
                state.sequencerData.events[baseIdx + i * kMaxChannels] = TrackerEvent(
                    type: .noteOn, channel: UInt8(targetCh),
                    instrument: UInt8(state.selectedInstrument),
                    value1: midiToHz(Float(midi)),
                    value2: defaultNoteVelocity)
            }
            refresh()

        case "scene":
            // `scene save <idx> [name]` / `scene recall <idx>` / `scene list`
            guard let sub = args.first?.lowercased() else { return }
            switch sub {
            case "save":
                guard args.count >= 2, let idx = Int(args[1]) else { return }
                let name = args.count >= 3 ? args[2] : "Scene \(idx)"
                let snap = state.captureCurrentScene(name: name)
                state.sceneBank.store(snap, at: idx)
                appendOutput("Saved scene \(idx) as \"\(name)\"")
            case "recall":
                guard args.count >= 2, let idx = Int(args[1]),
                      let snap = state.sceneBank.scene(at: idx) else { return }
                state.recallScene(snap)
                appendOutput("Recalled scene \(idx) (\(snap.name))")
            case "list":
                let keys = state.sceneBank.scenes.keys.sorted()
                appendOutput(keys.map { "\($0): \(state.sceneBank.scenes[$0]?.name ?? "")" }
                                  .joined(separator: "\n"))
            default: appendOutput("scene save|recall|list", isError: true)
            }

        case "say", "talk":
            // `say "text"` — speaks via AVSpeechSynthesizer.
            let text = args.joined(separator: " ")
                           .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            guard !text.isEmpty else { return }
            ToooTTalk.shared.speak(text)
            appendOutput("🗣 \"\(text)\"")

        case "sayrender":
            // `sayrender "text" <inst>` — renders speech with `say` to a WAV,
            // loads into the instrument slot.
            guard args.count >= 2, let instID = Int(args.last ?? "0") else { return }
            let text = args.dropLast().joined(separator: " ")
                           .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("tooot-talk-\(UUID().uuidString).wav")
            if ToooTTalk.renderToFile(text: text, at: url) != nil {
                Task { @MainActor in
                    do {
                        // No explicit offset — load() reserves fresh dynamic
                        // bank space (an explicit offset: 0 would overwrite
                        // the first packed parser region). Capture the
                        // SampleImport and wire the canonical region into the
                        // instrument slot so the rendered speech is actually
                        // playable, reporting the offset/length to the user.
                        let engine = self.host?.trackerAU
                        let imp = try await engine?.sampleBank.load(
                            from: url, projectSampleRate: engine?.sampleRate)
                        guard let imp else {
                            self.appendOutput("sayrender: sample bank unavailable", isError: true)
                            return
                        }
                        var inst = self.state.instruments[instID] ?? Instrument()
                        inst.nameString = "Speech \(text.prefix(12))"
                        // V4-4: the canonical PCM's storage rate rides the
                        // region so dispatch triggers through the content-rate
                        // basis (1× at note 60, note-transposed above it)
                        // instead of the legacy raw-step fallback.
                        inst.setSingleRegion(SampleRegion(offset: imp.offset, length: imp.frames,
                                                          isStereo: imp.isStereo,
                                                          naturalRateHz: imp.naturalRateHz))
                        self.state.instruments[instID] = inst
                        self.timeline?.publishSnapshot()
                        self.state.textureInvalidationTrigger += 1
                        self.appendOutput("Rendered speech → inst \(instID): region @ \(imp.offset), \(imp.frames) frames\(imp.isStereo ? " (stereo)" : "")")
                    } catch {
                        self.appendOutput("sayrender import failed: \(error.localizedDescription)", isError: true)
                    }
                }
            }

        case "script":
            // `script <filename.js>` — runs a JS file from ~/Library/.../scripts.
            guard let name = args.first else { return }
            guard let dir = ScriptHost.shared.scriptsDirectory() else { return }
            let url = dir.appendingPathComponent(name.hasSuffix(".js") ? name : "\(name).js")
            guard let src = try? String(contentsOf: url, encoding: .utf8) else {
                appendOutput("Script not found: \(url.lastPathComponent)", isError: true); return
            }
            let result = ScriptHost.shared.run(source: src, state: state)
            appendOutput(result.log)
            appendOutput("→ \(result.result)")

        case "lufs":
            if let s = host?.trackerAU?.sharedStatePtr.pointee {
                appendOutput(String(format: "LUFS-M: %.1f  LUFS-S: %.1f  LUFS-I: %.1f  TP: %.3f  Corr: %+0.2f",
                                    s.lufsMomentary, s.lufsShortTerm, s.lufsIntegrated,
                                    s.truePeak, s.phaseCorrelation))
            }

        case "peak":
            appendOutput(String(format: "Peak: %.3f  Active: %d", state.peakLevel, state.activeVoices))

        case "template":
            // `template blank|drum-starter|ambient-pad|techno-basic`
            guard let slug = args.first,
                  let manifest = TemplateManager.builtIns.first(where: { $0.slug == slug }) else {
                appendOutput("Templates: " +
                    TemplateManager.builtIns.map(\.slug).joined(separator: ", ")); return
            }
            guard let autosaveDir = AudioHost.autosaveDirectory() else { return }
            let dir = autosaveDir.deletingLastPathComponent()
                                 .appendingPathComponent("templates")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // Same versioned filename materializeBuiltInsIfMissing writes —
            // the unversioned <slug>.mad is retired (deleted) on the next
            // launch once the current version exists.
            let url = dir.appendingPathComponent(TemplateManager.builtInFilename(for: slug))
            TemplateManager.write(manifest, to: url)
            // D-90: load into the shell's own window — payload in userInfo,
            // `object` = this window's AudioHost.instanceID (nil = legacy
            // broadcast when no host/window is wired up).
            NotificationCenter.default.post(
                name: NSNotification.Name("LoadModFileURL"),
                object: host?.instanceID,
                userInfo: ["url": url])
            appendOutput("Loaded template: \(manifest.title)")

        default: if let macro = macros[cmd] { run(macro) } else { appendOutput("Unknown command: \(cmd)", isError: true) }
        }
    }
    
    private func handleBPM(_ args: [String]) { if args.count >= 1, let n = Int(args[0]) { timeline?.setBPM(n.clamped(to: 32...255)); refresh() } else { appendOutput("BPM: \(state.bpm)") } }
    private func handleVolume(_ args: [String]) { if args.count >= 1, let f = Double(args[0]) { state.masterVolume = f.clamped(to: 0...1); refresh() } }
    private func handleChannel(_ args: [String]) {
        // 1-based ch capped at 255: the MAD channel-count header byte stores
        // at most 255, so channel 256 events could never survive a save.
        guard args.count >= 2, let ch = Int(args[0]), ch >= 1, ch < kMaxChannels else { return }
        let sub = args[1].lowercased()
        if sub == "vol" && args.count >= 3 { state.setVolume(Float(args[2]) ?? 1.0, for: ch-1) }
        else if sub == "pan" && args.count >= 3 { state.setPan(Float(args[2]) ?? 0.5, for: ch-1) }
        else if sub == "mute" { state.setMute(true, for: ch-1) }
        else if sub == "unmute" { state.setMute(false, for: ch-1) }
        else if sub == "solo" { state.setSolo(true, for: ch-1) }
        refresh()
    }
    private func handleEuclid(_ args: [String]) {
        // pulses/steps are bounded to the 64 written rows: generate() sizes an
        // array from them, so raw shell input could trap (negative count) or
        // allocate gigabytes; p > s already fills every step, so the cap
        // preserves the output for every in-range step count.
        guard args.count >= 4, let ch = Int(args[0]), ch >= 1, ch < kMaxChannels,
              let p = Int(args[1]), p >= 0, let s = Int(args[2]), s >= 0,
              let n = Float(args[3]) else { return }
        let pattern = EuclideanGenerator.generate(pulses: min(p, 64), steps: min(s, 64)); state.snapshotForUndo(label: "Euclid ch\(ch)")
        // D-54 reconciliation: value1 is MUSICAL Hz on every writer here —
        // the `n > 127` branch stores the raw value as a frequency, which
        // dispatch derives a note from and (on a region carrying
        // `naturalRateHz`) transposes from the region's rootNote; the legacy
        // raw-step read survives only on regions without the field.
        let freq = n <= 127 ? midiToHz(n) : n
        for i in 0..<min(s, 64) { guard let idx = slabIndex(row: i, ch: ch) else { continue }; state.sequencerData.events[idx] = pattern[i] ? TrackerEvent(type: .noteOn, channel: UInt8(ch-1), instrument: UInt8(state.selectedInstrument), value1: freq, value2: defaultNoteVelocity) : .empty }
        refresh()
    }
    // Raw Hz (n > 127) rides value1 as musical Hz (see handleEuclid's D-54
    // note): dispatch derives the note and transposes content-rate regions
    // from rootNote; the legacy raw-step read survives only on regions
    // without the field.
    private func handleNote(_ args: [String]) { guard args.count >= 3, let row = Int(args[0]), let ch = Int(args[1]), let n = Float(args[2]), let idx = slabIndex(row: row, ch: ch) else { return }; state.snapshotForUndo(label: "Note ch\(ch)"); let freq = n <= 127 ? midiToHz(n) : n; state.sequencerData.events[idx] = TrackerEvent(type: .noteOn, channel: UInt8(ch-1), instrument: UInt8(state.selectedInstrument), value1: freq, value2: defaultNoteVelocity); refresh() }
    private func handleClear(_ args: [String]) { if args.isEmpty { consoleOutput = "" } else if args[0] == "ch" && args.count >= 2, let ch = Int(args[1]) { state.snapshotForUndo(label: "Clear ch\(ch)"); for r in 0..<64 { if let idx = slabIndex(row: r, ch: ch) { state.sequencerData.events[idx] = .empty } }; refresh() } }
    private func handleTranspose(_ args: [String]) {
        guard args.count >= 2, let ch = Int(args[0]), let semi = Float(args[1]) else { return }; state.snapshotForUndo(label: "Transpose ch\(ch)")
        for r in 0..<64 { guard let idx = slabIndex(row: r, ch: ch) else { continue }; if state.sequencerData.events[idx].type == .noteOn { let freq = state.sequencerData.events[idx].value1; let m = 12.0 * log2(Double(freq) / 440.0) + 69.0; state.sequencerData.events[idx].value1 = Float(440.0 * pow(2.0, (m + Double(semi) - 69.0) / 12.0)) } }
        refresh()
    }
    private func handleHumanize(_ args: [String]) { guard args.count >= 2, let ch = Int(args[0]), let amt = Float(args[1]) else { return }; state.snapshotForUndo(label: "Humanize ch\(ch)"); for r in 0..<64 { guard let idx = slabIndex(row: r, ch: ch) else { continue }; if state.sequencerData.events[idx].type == .noteOn { state.sequencerData.events[idx].value2 = (state.sequencerData.events[idx].value2 + Float.random(in: -amt...amt)).clamped(to: 0.1...1.0) } }; refresh() }
    private func handleEvolve(_ args: [String]) { guard args.count >= 2, let ch = Int(args[0]), let amt = Float(args[1]) else { return }; state.snapshotForUndo(label: "Evolve ch\(ch)"); for r in 0..<64 { guard let idx = slabIndex(row: r, ch: ch) else { continue }; if state.sequencerData.events[idx].type == .noteOn && Float.random(in: 0...1) < amt { let m = 12.0 * log2(Double(state.sequencerData.events[idx].value1) / 440.0) + 69.0; state.sequencerData.events[idx].value1 = Float(440.0 * pow(2.0, (m + Double([-1,1].randomElement()!) - 69.0) / 12.0)) } }; refresh() }
    private func handleShuffle(_ args: [String]) { guard args.count >= 1, let ch = Int(args[0]) else { return }; state.snapshotForUndo(label: "Shuffle ch\(ch)"); var chunk = [TrackerEvent](); for r in 0..<64 { if let idx = slabIndex(row: r, ch: ch) { chunk.append(state.sequencerData.events[idx]) } }; chunk.shuffle(); for r in 0..<64 { guard let idx = slabIndex(row: r, ch: ch) else { continue }; state.sequencerData.events[idx] = chunk[r] }; refresh() }
    private func handleReverse(_ args: [String]) { guard args.count >= 1, let ch = Int(args[0]) else { return }; state.snapshotForUndo(label: "Reverse ch\(ch)"); var chunk = [TrackerEvent](); for r in 0..<64 { if let idx = slabIndex(row: r, ch: ch) { chunk.append(state.sequencerData.events[idx]) } }; chunk.reverse(); for r in 0..<64 { guard let idx = slabIndex(row: r, ch: ch) else { continue }; state.sequencerData.events[idx] = chunk[r] }; refresh() }
    private func handleFill(_ args: [String]) {
        guard args.count >= 3, let ch = Int(args[0]), let n = Float(args[1]), let step = Int(args[2]), step > 0 else {
            appendOutput("Usage: fill <channel> <note/hz> <step> [rows]", isError: true); return
        }
        let totalRows = args.count >= 4 ? (Int(args[3]) ?? 64) : 64
        state.snapshotForUndo(label: "Fill ch\(ch)")
        // Raw Hz (n > 127) rides value1 as musical Hz (see handleEuclid's
        // D-54 note): dispatch derives the note and transposes content-rate
        // regions from rootNote; the legacy raw-step read survives only on
        // regions without the field.
        let freq = n <= 127 ? midiToHz(n) : n
        for r in 0..<min(totalRows, 64) {
            guard let idx = slabIndex(row: r, ch: ch) else { continue }
            if r % step == 0 {
                state.sequencerData.events[idx] = TrackerEvent(type: .noteOn, channel: UInt8(ch-1), instrument: UInt8(state.selectedInstrument), value1: freq, value2: defaultNoteVelocity)
            } else {
                state.sequencerData.events[idx] = .empty
            }
        }
        // Print the raw parsed value — Int(n) would trap for out-of-range or
        // infinite input (the write path itself is finite-guarded downstream).
        appendOutput("Filled ch \(ch) with note \(n) every \(step) rows.")
        refresh()
    }
    private func handleCopy(_ args: [String]) {
        guard args.count >= 2, let src = Int(args[0]), let dst = Int(args[1]) else { appendOutput("Usage: copy <src_ch> <dest_ch>", isError: true); return }
        state.snapshotForUndo(label: "Copy ch\(src) to ch\(dst)")
        for r in 0..<64 {
            guard let srcIdx = slabIndex(row: r, ch: src),
                  let dstIdx = slabIndex(row: r, ch: dst) else { continue }
            state.sequencerData.events[dstIdx] = state.sequencerData.events[srcIdx]
        }
        appendOutput("Copied ch \(src) to ch \(dst)")
        refresh()
    }
    private func handleArp(_ args: [String]) {
        guard args.count >= 4, let ch = Int(args[0]), let base = Float(args[1]), let step = Int(args[2]), step > 0 else { appendOutput("Usage: arp <ch> <base> <step> <semi...>", isError: true); return }
        let semis = args.dropFirst(3).compactMap { Float($0) }
        guard !semis.isEmpty else { return }
        state.snapshotForUndo(label: "Arp ch\(ch)")
        var semiIdx = 0
        for r in stride(from: 0, to: 64, by: step) {
            guard let idx = slabIndex(row: r, ch: ch) else { continue }
            let freq = midiToHz(base + semis[semiIdx])
            state.sequencerData.events[idx] = TrackerEvent(type: .noteOn, channel: UInt8(ch-1), instrument: UInt8(state.selectedInstrument), value1: freq, value2: defaultNoteVelocity)
            semiIdx = (semiIdx + 1) % semis.count
        }
        appendOutput("Arp generated on ch \(ch)")
        refresh()
    }
    private func handleFade(_ args: [String]) {
        guard args.count >= 2, let ch = Int(args[0]) else { appendOutput("Usage: fade <ch> <in|out>", isError: true); return }
        let type = args[1].lowercased()
        state.snapshotForUndo(label: "Fade \(type) ch\(ch)")
        for r in 0..<64 {
            guard let idx = slabIndex(row: r, ch: ch) else { continue }
            if state.sequencerData.events[idx].type == .noteOn {
                let vol = type == "in" ? Float(r) / 63.0 : 1.0 - (Float(r) / 63.0)
                state.sequencerData.events[idx].value2 = max(0.1, vol)
            }
        }
        appendOutput("Faded \(type) ch \(ch)")
        refresh()
    }
    private func handleInst(_ args: [String]) {
        guard args.count >= 2, let id = Int(args[0]) else { return }
        if args[1].lowercased() == "name" && args.count >= 3 {
            var inst = state.instruments[id] ?? Instrument()
            inst.nameString = args.dropFirst(2).joined(separator: " ")
            state.instruments[id] = inst
            appendOutput("Inst \(id) renamed")
        }
    }
    // Raw Hz (v > 127) rides value1 as musical Hz (see handleEuclid's D-54
    // note): dispatch derives the note and transposes content-rate regions
    // from rootNote; the legacy raw-step read survives only on regions
    // without the field.
    private func handleTidal(_ args: [String], raw: String) {
        guard args.count >= 1, let ch = Int(args[0]) else { return }; guard let first = raw.firstIndex(of: "\""), let last = raw.lastIndex(of: "\"") else { return }; let pattern = String(raw[raw.index(after: first)..<last]); let steps = pattern.components(separatedBy: .whitespaces).filter { !$0.isEmpty }; guard !steps.isEmpty else { return }; state.snapshotForUndo(label: "Tidal ch\(ch)")
        for r in 0..<64 { if let idx = slabIndex(row: r, ch: ch) { state.sequencerData.events[idx] = .empty } }; let rowStep = 64.0 / Double(steps.count)
        for (i, s) in steps.enumerated() { if s == "~" { continue }; let row = Int(round(Double(i) * rowStep)); guard let idx = slabIndex(row: row, ch: ch) else { continue }; var f: Float = 0; switch s.lowercased() { case "bd": f = midiToHz(36); case "sn": f = midiToHz(38); case "hh": f = midiToHz(42); default: if let v = Float(s) { f = v <= 127 ? midiToHz(v) : v } else { continue } }; state.sequencerData.events[idx] = TrackerEvent(type: .noteOn, channel: UInt8(ch-1), instrument: UInt8(state.selectedInstrument), value1: f, value2: defaultNoteVelocity) }
        refresh()
    }
    private func handleMacro(_ raw: String) { let parts = raw.components(separatedBy: "="); if parts.count >= 2 { let name = parts[0].replacingOccurrences(of: "macro ", with: "", options: .caseInsensitive).trimmingCharacters(in: .whitespaces).lowercased(); macros[name] = parts.dropFirst().joined(separator: "=").replacingOccurrences(of: ";", with: "\n"); appendOutput("Macro '\(name)' defined.") } }
    private func resolve(_ token: String) -> String { if token.hasPrefix("$"), let val = variables[token] { return "\(val)" }; return token }
    private func evaluate(_ expr: String) -> Double? {
        var processed = expr
        for (key, val) in variables { processed = processed.replacingOccurrences(of: key, with: "\(val)") }
        // NSExpression(format:) raises an uncatchable Obj-C exception on a
        // malformed string (and on any %-containing expression), so every
        // candidate is first validated as plain arithmetic (numbers,
        // + − * / ^, balanced parentheses) — anything else evaluates to nil
        // instead of crashing the app.
        guard Self.isValidArithmetic(processed) else { return nil }
        let expression = NSExpression(format: processed)
        return expression.expressionValue(with: nil, context: nil) as? Double
    }
    /// True when `s` is a well-formed arithmetic expression over ASCII decimal
    /// numbers (optionally with `e`/`E` exponents, since substituted variable
    /// values print as e.g. `1e-05`; a decimal point must be followed by at
    /// least one digit), the operators `+ - * / ^` and balanced parentheses:
    /// operands and operators strictly alternate and the string never ends
    /// mid-expression. `%` is never accepted — NSExpression's parser aborts
    /// on any %-containing format string.
    private static func isValidArithmetic(_ s: String) -> Bool {
        func isDigit(_ c: Character) -> Bool { c.isNumber && c.isASCII }
        var depth = 0
        var expectOperand = true
        var i = s.startIndex
        func skipSpaces() { while i < s.endIndex, s[i] == " " || s[i] == "\t" { i = s.index(after: i) } }
        while i < s.endIndex {
            skipSpaces()
            guard i < s.endIndex else { break }
            if expectOperand {
                if s[i] == "(" { depth += 1; i = s.index(after: i) }
                else if s[i] == "+" || s[i] == "-" {
                    // Unary sign — never doubled (`--5` would still throw in
                    // NSExpression's parser).
                    i = s.index(after: i)
                    skipSpaces()
                    if i < s.endIndex, s[i] == "+" || s[i] == "-" { return false }
                }
                else if isDigit(s[i]) {
                    var sawDot = false
                    var digitsAfterDot = 0
                    while i < s.endIndex, isDigit(s[i]) || s[i] == "." {
                        if s[i] == "." {
                            guard !sawDot else { return false }   // one point per number
                            sawDot = true
                        } else if sawDot {
                            digitsAfterDot += 1
                        }
                        i = s.index(after: i)
                    }
                    // A bare trailing point (`5.`) throws in NSExpression's
                    // parser — at least one fractional digit is required.
                    guard !sawDot || digitsAfterDot > 0 else { return false }
                    if i < s.endIndex, s[i] == "e" || s[i] == "E" {
                        i = s.index(after: i)
                        if i < s.endIndex, s[i] == "+" || s[i] == "-" { i = s.index(after: i) }
                        guard i < s.endIndex, isDigit(s[i]) else { return false }
                        while i < s.endIndex, isDigit(s[i]) { i = s.index(after: i) }
                    }
                    expectOperand = false
                }
                else { return false }
            } else {
                if s[i] == ")" { depth -= 1; guard depth >= 0 else { return false }; i = s.index(after: i) }
                else if s[i] == "+" || s[i] == "-" || s[i] == "*" || s[i] == "/" || s[i] == "^" {
                    expectOperand = true; i = s.index(after: i)
                }
                else { return false }
            }
        }
        return !expectOperand && depth == 0
    }
    private func refresh() { state.textureInvalidationTrigger += 1; timeline?.publishSnapshot() }
    /// Event-slab index for (`row`, `ch`) on the live pattern, or nil when any
    /// component falls outside the kMaxChannels × 64 × 100 slab. Shell
    /// arguments are user input that feeds a raw pointer offset into that
    /// slab, so every sequencer read and write resolves through this guard —
    /// a nil result drops the command instead of corrupting neighbouring
    /// patterns or memory past the allocation.
    private func slabIndex(row: Int, ch: Int) -> Int? {
        // The shell still limits pattern commands to 1–255. MAD v3 and later
        // can store all 256 channels using a split channel count.
        guard state.currentPattern >= 0, state.currentPattern < 100,
              row >= 0, row < 64, ch >= 1, ch < kMaxChannels else { return nil }
        return (state.currentPattern * 64 + row) * kMaxChannels + (ch - 1)
    }
    private func midiToHz(_ m: Float) -> Float { Float(440.0 * pow(2.0, (Double(m) - 69.0) / 12.0)) }
    private func printStatus() { appendOutput("── Engine Status ──\nBPM: \(state.bpm) | Voices: \(state.activeVoices)\nVolume: \(Int(state.masterVolume*100))% | Peak: \(String(format: "%.2f", state.peakLevel))\n───────────────────") }
    private func printHelp() { 
        let helpText = """
        ── ToooTShell v3 Reference ──────────────────────────────────────
        [ CORE SYNTAX ]
        $var = expr               : Define variables (e.g., $x = 36 + 12)
        loop N { cmds }           : Iteration block
        macro name = cmd1; cmd2   : Define custom multi-command macros

        [ SEQUENCING ]
        note <row> <ch> <note>    : Rows 0–63, pattern channels 1–255
        fill <ch> <note> <step>   : Step-sequence (e.g., fill 1 36 4)
        arp <ch> <base> <s> <...> : Arpeggiator (e.g., arp 1 60 2 0 4 7)
        tidal <ch> "bd ~ sn hh"   : TidalCycles-style beat parsing
        euclid <ch> <p> <s> <note>: Euclidean rhythms (p:pulses, s:steps)
        copy <src_ch> <dest_ch>   : Clone channel events
        clear ch <n>              : Erase all events on channel <n>

        [ TRANSFORMS ]
        transpose <ch> <semi>     : Shift pitch by semitones
        humanize <ch> <amt>       : Randomize velocity
        evolve <ch> <prob>        : Procedurally alter notes
        shuffle <ch>              : Randomize event order
        reverse <ch>              : Reverse event order
        fade <ch> <in|out>        : Linear velocity fade

        [ MIXER & ENGINE ]
        ch <n> vol|pan <val>      : Adjust channel mix
        ch <n> mute|solo|unmute   : Channel toggles
        send <ch> <bus> <amt>     : Set aux-bus send amount
        busvol <bus> <val>        : Set bus master level
        inst <id> name <str>      : Rename instrument
        bpm <n> / volume <n>      : Master transport config
        play / stop / undo / redo : Transport controls
        pause / resume            : Pause keeps the playhead; stop resets to row 0
        panic                     : MIDI panic — all notes off

        [ PROJECT & I/O ]
        autosave                  : Write autosave snapshot now
        freeze <ch>               : Render channel to sample + replace events
        stems                     : Export one WAV per active channel
        export                    : Raw WAV in the Music folder
        export master <target>    : Normalize and dither (spotify|apple|youtube|ebu|amazon)
        stretch <inst> <factor>   : SOLA time-stretch on instrument's first region
        pitch <inst> <semis>      : Pitch-shift (duration preserved)
        template <slug>           : Load a starter template (e.g. drum-starter)

        [ MUSIC THEORY ]
        scale <name> [root-midi]  : Set active scale (major/minor/dorian/blues/...)
        quantize <ch>              : Snap every note on ch to active scale
        chord <row> <ch> <root-midi> <quality>: Layout a chord across channels

        [ METERING ]
        lufs                      : Print K-weighted LUFS + TP + correlation
        peak                      : Print sample peak + active voice count

        [ SCENES ]
        scene save <idx> [name]   : Capture current mixer state
        scene recall <idx>        : Apply saved scene
        scene list                : List stored scenes

        [ SCRIPTING & TTS ]
        script <file.js>          : Run a JS file from ~/Library/.../scripts
        say "text"                : Speak text via AVSpeechSynthesizer
        sayrender "text" <inst>   : Render speech via `say` into instrument slot
        ─────────────────────────────────────────────────────────────────
        """
        appendOutput(helpText) 
    }
}

@MainActor
public struct JITConsoleView: View {
    @Bindable var state: PlaybackState; @StateObject private var interpreter: JITInterpreter
    @State private var scriptInput: String = "// ToooTShell v3\nloop 4 {\n  $n = 36 + 12\n  euclid 1 3 8 $n\n  print \"Loop Iterated\"\n}\nstatus"
    @State private var singleLine: String = ""; @FocusState private var isTextFieldFocused: Bool
    public init(state: PlaybackState, timeline: Timeline?, host: AudioHost? = nil) {
        self.state = state
        let interp = JITInterpreter(state: state, timeline: timeline)
        interp.host = host
        self._interpreter = StateObject(wrappedValue: interp)
    }
    public var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) { headerView; outputLogView; replView; Divider().background(Color.green.opacity(0.2)); scriptEditorView }.padding(10)
            sidebarView
        }.background(Color(white: 0.08)).onAppear { isTextFieldFocused = true }
    }
    private var headerView: some View { HStack { Image(systemName: "terminal.fill").foregroundColor(.green); Text("ToooTShell JIT 3.0").font(.system(size: 11, weight: .black, design: .monospaced)).foregroundColor(.green); Spacer(); Button("CLEAR LOG") { interpreter.consoleOutput = "" }.font(.system(size: 8, weight: .bold)).buttonStyle(.plain).foregroundColor(.gray) } }
    private var outputLogView: some View { ScrollViewReader { proxy in ScrollView { Text(interpreter.consoleOutput).font(.system(size: 10, design: .monospaced)).foregroundColor(.green.opacity(0.85)).frame(maxWidth: .infinity, alignment: .leading).id("bottom") }.frame(minHeight: 150, maxHeight: 400).background(Color.black).cornerRadius(6).onChange(of: interpreter.consoleOutput) { _, _ in withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } } } }
    private var replView: some View { HStack(spacing: 6) { Text(">").foregroundColor(.green).font(.system(size: 11, weight: .bold, design: .monospaced)); TextField("Enter command...", text: $singleLine).font(.system(size: 11, design: .monospaced)).foregroundColor(.green).textFieldStyle(.plain).focused($isTextFieldFocused).onSubmit { guard !singleLine.isEmpty else { return }; interpreter.appendOutput("> \(singleLine)"); interpreter.run(singleLine); singleLine = ""; isTextFieldFocused = true } }.padding(8).background(Color.black).cornerRadius(6).overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.green.opacity(0.3), lineWidth: 1)) }
    private var scriptEditorView: some View { VStack(alignment: .leading, spacing: 4) { HStack { Text("SCRIPT BATCH").font(.system(size: 9, weight: .bold)).foregroundColor(.gray); Spacer(); Button("RUN SCRIPT") { interpreter.run(scriptInput) }.font(.system(size: 9, weight: .bold)).tint(.green).buttonStyle(.borderedProminent) }; TextEditor(text: $scriptInput).font(.system(size: 10, design: .monospaced)).foregroundColor(.green).scrollContentBackground(.hidden).background(Color.black).cornerRadius(6).overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.green.opacity(0.2), lineWidth: 1)).frame(minHeight: 120) } }
    private var sidebarView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("SHELL STATE").font(.system(size: 9, weight: .black)).foregroundColor(.gray)
            ScrollView { VStack(alignment: .leading, spacing: 16) { StateSection(title: "VARS", items: interpreter.variables.keys.sorted().map { ($0, "\(String(format: "%.2f", interpreter.variables[$0]!))") }, color: .green); StateSection(title: "MACROS", items: interpreter.macros.keys.sorted().map { ($0, "") }, color: .cyan); VStack(alignment: .leading, spacing: 10) { Text("EXAMPLES").font(.system(size: 8, weight: .bold)).foregroundColor(.purple.opacity(0.5)); ExampleItem(name: "Techno Generator", code: "$k=36\nloop 4 {\n  euclid 1 5 16 $k\n  $k = $k + 1\n}", input: $scriptInput); ExampleItem(name: "Acid Shuffle", code: "fill 1 48 4\nloop 8 {\n  shuffle 1\n  transpose 1 1\n}", input: $scriptInput) } } }
            Spacer(); Button("RESET ALL") { interpreter.variables.removeAll(); interpreter.macros.removeAll() }.font(.system(size: 8, weight: .bold)).buttonStyle(.bordered)
        }.frame(width: 150).padding(10).background(Color.black.opacity(0.2))
    }
}

struct StateSection: View {
    let title: String; let items: [(String, String)]; let color: Color
    var body: some View { VStack(alignment: .leading, spacing: 4) { Text(title).font(.system(size: 8, weight: .bold)).foregroundColor(color.opacity(0.5)); ForEach(items, id: \.0) { name, val in HStack { Text(name).foregroundColor(color); Spacer(); Text(val).foregroundColor(.white) }.font(.system(size: 9, design: .monospaced)) } } }
}

struct ExampleItem: View {
    let name: String; let code: String; @Binding var input: String
    var body: some View { Text(name).font(.system(size: 9, design: .rounded)).foregroundColor(.white.opacity(0.8)).onTapGesture { input = "// \(name)\n\(code)" } }
}
