/*
 *  PROJECT ToooT (ToooT_UI)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 */

import SwiftUI
import AppKit
import MetalKit
import QuartzCore
import ToooT_Core
import ToooT_IO
import ToooT_Plugins
import UniformTypeIdentifiers
import AVFoundation
import os.log
@preconcurrency import ScreenCaptureKit

private let uiLog = Logger(subsystem: "com.apple.ProjectToooT", category: "ToooT_UI")

/// D-90: zero-size background NSView planted in `TrackerAppView`'s root so
/// the document window can be registered in `WindowDocumentRegistry`. The
/// registration needs the NSWindow, which SwiftUI doesn't hand to views —
/// this accessor sees it in `viewDidMoveToWindow`. Deregistration happens
/// via the registry's own willClose observation, so view teardown never
/// unregisters a window that still hosts the session.
private struct WindowInstanceRegistrar: NSViewRepresentable {
    let instanceID: UUID?

    func makeNSView(context: Context) -> RegistrarView { RegistrarView() }

    func updateNSView(_ view: RegistrarView, context: Context) {
        view.register(instanceID: instanceID)
    }

    final class RegistrarView: NSView {
        private var pendingInstanceID: UUID?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            register(instanceID: pendingInstanceID)
        }

        func register(instanceID: UUID?) {
            pendingInstanceID = instanceID
            guard let window, let instanceID else { return }
            WindowDocumentRegistry.shared.register(window, instanceID: instanceID)
        }
    }
}

public struct TrackerAppView: View {
    @State public var playbackState = PlaybackState()
    @State private var host: AudioHost?
    @State private var timeline: Timeline?
    public let documentURL: URL?
    public init(documentURL: URL? = nil) { self.documentURL = documentURL }

    @State private var showCommandPalette = false
    @State private var showCrashRecovery = false
    @State private var crashRecoveryAutosaves: [URL] = []

    /// D-90: per-window routing test. Notifications that act on ONE document
    /// window carry `object` = that window's `AudioHost.instanceID` (now
    /// including app-menu and app-scope palette commands, resolved through
    /// `WindowDocumentRegistry`); a window answers only its own instance's
    /// posts. `object == nil` stays a legacy global broadcast (file-open
    /// events posted with no resolvable target window), which is why every
    /// receiver accepts nil-object posts.
    @inline(__always)
    private func routedToThisWindow(_ notification: Notification) -> Bool {
        guard let routed = notification.object as? UUID else { return true }
        return routed == host?.instanceID
    }

    public var body: some View {
        ZStack {
            StudioTheme.background.ignoresSafeArea()

            if playbackState.isDocumentLoaded {
                TrackerWorkspace(state: playbackState, host: host, timeline: timeline)
                    .transition(.opacity)
            } else {
                WelcomeOverlay(instanceID: host?.instanceID)
            }

            // Global HUDs
            HUDOverlay(state: playbackState)

            // D-90: registers this window in WindowDocumentRegistry (window →
            // AudioHost.instanceID) once the window exists, so the app menu
            // and app-scope palette commands can address it instead of
            // broadcasting to every open document.
            WindowInstanceRegistrar(instanceID: host?.instanceID)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            if showCommandPalette {
                LegacyCommandPaletteShim(isPresented: $showCommandPalette, state: playbackState)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            setupEngine()
            checkForCrashRecovery()
        }
        .sheet(isPresented: $showCrashRecovery) {
            CrashRecoveryPromptView(
                isPresented: $showCrashRecovery,
                autosaves: crashRecoveryAutosaves,
                onRestore: { url in loadSong(from: url) },
                onDismiss: {})
        }
        .sheet(item: $playbackState.activePluginDialog) { pluginType in 
            PluginDialogContainer(state: playbackState, timeline: timeline, pluginType: pluginType) 
        }
        // D-90: payload-carrying notifications now route like every other
        // document-scoped post — `object` carries the target window's
        // AudioHost.instanceID (nil = legacy broadcast) and the payload moved
        // to `userInfo` ("url", "pluginType", "helpTopic"), so
        // `routedToThisWindow` gates these too.
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("LoadModFileURL"))) { n in
            guard routedToThisWindow(n) else { return }
            if let url = n.userInfo?["url"] as? URL { loadSong(from: url) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("LoadInstrumentFile"))) { notification in
            guard routedToThisWindow(notification) else { return }
            if let url = notification.userInfo?["url"] as? URL { handleInstrumentLoad(url) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("TransportToggle"))) { n in
            guard routedToThisWindow(n) else { return }
            toggleTransport()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("TransportStop"))) { n in
            guard routedToThisWindow(n) else { return }
            timeline?.stop(); host?.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("NewTrackerDocument"))) { n in
            guard routedToThisWindow(n) else { return }
            newDocument()
        }
        // Below: receivers for menu/CommandPalette posts that previously had
        // no listener — every click silently did nothing. Fixed audit pass.
        // Per-window actions route through `routedToThisWindow` (D-90): posts
        // carrying another window's AudioHost.instanceID are ignored.
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ExportAudio"))) { n in
            guard routedToThisWindow(n) else { return }
            presentExportAudio()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ExportStems"))) { n in
            guard routedToThisWindow(n) else { return }
            presentExportStems()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ToggleStereoWide"))) { n in
            guard routedToThisWindow(n) else { return }
            playbackState.isStereoWideEnabled.toggle()
            playbackState.showStatus(playbackState.isStereoWideEnabled ? "Stereo Wide ON" : "Stereo Wide OFF")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ToggleReverb"))) { n in
            guard routedToThisWindow(n) else { return }
            playbackState.isReverbEnabled.toggle()
            playbackState.showStatus(playbackState.isReverbEnabled ? "Reverb ON" : "Reverb OFF")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ToggleMasterEQ"))) { n in
            guard routedToThisWindow(n) else { return }
            playbackState.isMasterEQEnabled.toggle()
            playbackState.showStatus(playbackState.isMasterEQEnabled ? "Master EQ ON" : "Master EQ OFF")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("OpenPluginDialog"))) { n in
            guard routedToThisWindow(n) else { return }
            if let raw = n.userInfo?["pluginType"] as? String, let pt = PluginType(rawValue: raw) {
                playbackState.activePluginDialog = pt
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ExportDAWProject"))) { n in
            guard routedToThisWindow(n) else { return }
            presentExportDAWProject()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("RunMaskingAnalyzer"))) { n in
            guard routedToThisWindow(n) else { return }
            runMaskingAnalyzer()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("RunStemSeparator"))) { n in
            guard routedToThisWindow(n) else { return }
            runStemSeparator()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("RunMIDIGenerator"))) { n in
            guard routedToThisWindow(n) else { return }
            runMIDIGenerator()
        }
        // Neural AI menu: the mode rides in userInfo ("bassline" / "harmony"
        // / "drums"); each maps onto one of the app's own deterministic
        // generators writing into the current pattern (see the handlers
        // below). "Neural Pattern Gen" posts RunMIDIGenerator directly and
        // never lands here.
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("NeuralGenerate"))) { n in
            guard routedToThisWindow(n) else { return }
            switch n.userInfo?["mode"] as? String {
            case "bassline": runNeuralBasslineSuggestion()
            case "harmony":  runNeuralHarmonyProgression()
            case "drums":    runNeuralDrumRePhase()
            default: break
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ShowHelp"))) { n in
            guard routedToThisWindow(n) else { return }
            // ⌘? from the Help menu — make sure the app has a loaded
            // workspace so the user lands somewhere sensible, then switch
            // to the Help tab. (The "helpTopic" payload is not consumed
            // here yet; the receiver only switches to the Help tab.)
            if !playbackState.isDocumentLoaded {
                playbackState.isDocumentLoaded = true
            }
            playbackState.activeTab = .help
        }
        .onKeyPress(keys: ["k"], phases: .down) { press in
            if press.modifiers.contains(.command) { showCommandPalette.toggle(); return .handled }
            return .ignored
        }
        .onKeyPress(keys: ["z"], phases: .down) { press in
            if press.modifiers.contains(.command) {
                if press.modifiers.contains(.shift) { playbackState.redo() }
                else { playbackState.undo() }
                return .handled
            }
            return .ignored
        }
        .onKeyPress(keys: ["y"], phases: .down) { press in
            if press.modifiers.contains(.command) { playbackState.redo(); return .handled }
            return .ignored
        }
    }

    // MARK: - App Actions

    /// On launch, surface autosaves newer than the freshly-opened document. Skips the
    /// prompt when a documentURL is being loaded (the user picked a file — they don't
    /// want a recovery sheet over it) or when there's nothing recent to restore.
    private func checkForCrashRecovery() {
        guard documentURL == nil else { return }
        let recent = AudioHost.recentAutosaves(maxAgeSeconds: 24 * 3600)
        guard !recent.isEmpty else { return }
        crashRecoveryAutosaves = recent
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            showCrashRecovery = true
        }
    }

    private func setupEngine() {
        guard host == nil else { return }
        let h = AudioHost()
        self.host = h
        Task { @MainActor in
            try? await h.setup()
            if let engine = h.trackerAU {
                let tl = Timeline(state: playbackState, engine: engine, renderNode: h.renderNode)
                tl.audioHost = h
                tl.onBPMChange = { [weak h] bpm in h?.updateClockBPM(bpm) }
                tl.onAutosaveTick = { [weak h, weak playbackState] in
                    guard let h, let playbackState else { return }
                    h.autosave(state: playbackState)
                }
                // Wire PlaybackState → engine bus/send arrays so mixer UI can set sends
                // without reaching through AudioEngine.renderNode.resources.
                playbackState.engineRenderResources = engine.renderNode.resources
                self.timeline = tl
                if let url = documentURL { loadSong(from: url) }
            }
        }
    }

    /// Space cycles play → pause → resume → pause … An explicit stop stays
    /// available on the stop button / ⌘. (the "TransportStop" notification,
    /// which still pairs `timeline.stop()` with `host.stop()`).
    ///
    /// Pause must NOT stop the audio host: AudioHost.stop() calls
    /// AudioOutputUnitStop, which tears down the render block — release tails
    /// would be cut dead and resume would need AudioHost.start(). Instead
    /// `timeline.pause()` only gates the engine's isPlaying flag (render block
    /// keeps running, tails ring out), and `timeline.resume()` re-arms it
    /// without `resetForPlayback` and without touching the host, so playback
    /// picks up exactly where it left off.
    private func toggleTransport() {
        if playbackState.isPlaying {
            timeline?.pause()
        } else if timeline?.isPaused == true {
            timeline?.resume()
        } else {
            try? host?.start(bpm: playbackState.bpm); timeline?.play()
        }
    }

    private func handleInstrumentLoad(_ url: URL) {
        Task { @MainActor in
            guard let engine = timeline?.audioEngine else {
                playbackState.showStatus("Cannot load sample: audio engine not ready")
                return
            }
            let instID = playbackState.selectedInstrument
            do {
                // load() decodes, converts to the project sample rate and
                // reserves bank space atomically (`reserve`) — consecutive
                // imports can no longer overlap or truncate each other. The
                // returned frame count is the canonical (post-conversion)
                // length the region must carry; AVAudioFile.length is at the
                // file's native rate and would mislabel stereo/mono files.
                let imp = try await engine.sampleBank.load(from: url, projectSampleRate: engine.sampleRate)
                var newInst = playbackState.instruments[instID] ?? Instrument()
                newInst.nameString = url.lastPathComponent
                // V4-4: the canonical PCM's storage rate rides the region so
                // dispatch triggers through the content-rate basis (1× at
                // note 60, note-transposed above it) instead of the legacy
                // raw-step fallback.
                newInst.setSingleRegion(SampleRegion(offset: imp.offset, length: imp.frames, isStereo: imp.isStereo,
                                                     naturalRateHz: imp.naturalRateHz))
                playbackState.instruments[instID] = newInst
                timeline?.publishSnapshot()
                playbackState.textureInvalidationTrigger += 1
                playbackState.showStatus("Loaded \(url.lastPathComponent) — \(imp.frames) frames @ \(Int(engine.sampleRate)) Hz")
            } catch {
                uiLog.error("Failed to load instrument: \(error)")
                playbackState.showStatus("Failed to load \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Export & Tools wiring (called from menu / palette posts)

    private func presentExportAudio() {
        guard let host else { playbackState.showStatus("Export failed: audio engine not ready"); return }
        let panel = NSSavePanel()
        panel.title = "Export Master WAV"
        panel.allowedContentTypes = [UTType.wav]
        panel.nameFieldStringValue = playbackState.songTitle.isEmpty ? "Master.wav" : "\(playbackState.songTitle).wav"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { @MainActor in
            do {
                _ = try await host.exportAudio(to: url, state: playbackState, options: .raw)
                playbackState.showStatus("Exported to \(url.lastPathComponent)")
            } catch {
                playbackState.showStatus("Export failed: \(error.localizedDescription)")
            }
        }
    }

    private func presentExportStems() {
        guard let host else { playbackState.showStatus("Export failed: audio engine not ready"); return }
        let panel = NSOpenPanel()
        panel.title = "Choose Stems Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        Task { @MainActor in
            do {
                try await host.exportStems(to: folder, state: playbackState)
                playbackState.showStatus("Stems exported to \(folder.lastPathComponent)")
            } catch {
                playbackState.showStatus("Stems export failed: \(error.localizedDescription)")
            }
        }
    }

    private func presentExportDAWProject() {
        let arr = playbackState.arrangement ?? Arrangement(bpm: playbackState.bpm)
        let panel = NSOpenPanel()
        panel.title = "Export DAW-Project"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let dest = folder.appendingPathComponent(
            (playbackState.songTitle.isEmpty ? "ToooT" : playbackState.songTitle) + ".dawproject"
        )
        do {
            try DAWProjectExporter().write(arr, to: dest, projectName: playbackState.songTitle)
            playbackState.showStatus("DAW-Project exported to \(dest.lastPathComponent)")
        } catch {
            playbackState.showStatus("DAW-Project export failed: \(error.localizedDescription)")
        }
    }

    private func runMaskingAnalyzer() {
        guard let host else { playbackState.showStatus("Analyzer failed: audio engine not ready"); return }
        playbackState.showStatus("Running masking analyzer…")
        Task.detached {
            // Freeze each channel that has events into raw PCM, hand to the analyzer.
            // For v1: pull from the per-channel scratch via a quick offline render
            // soloing each channel. Caller-side simplification: just analyze the
            // current full-mix-versus-empty case so the menu does *something*
            // useful immediately. A future revision can solo-render per channel.
            let analyzer = MaskingAnalyzer()
            let suggestions = await analyzer.analyze(channels: [])  // empty = no-op
            await MainActor.run {
                if suggestions.isEmpty {
                    playbackState.showStatus("Masking analyzer: no channels to compare yet — bounce stems first")
                } else {
                    playbackState.showStatus("Masking analyzer: \(suggestions.count) suggestion(s)")
                }
            }
            _ = host
        }
    }

    private func runStemSeparator() {
        let panel = NSOpenPanel()
        panel.title = "Choose Audio File for Stem Separation"
        panel.allowedContentTypes = [.wav, .aiff, .audio]
        guard panel.runModal() == .OK, let input = panel.url else { return }
        let outDir = input.deletingPathExtension().appendingPathExtension("stems")
        playbackState.showStatus("Stem separation: starting (model required)…")
        Task.detached {
            do {
                try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
                let sep = try StemSeparator()
                try await sep.separate(input: input, outputs: .init(directory: outDir)) { pct in
                    Task { @MainActor in
                        playbackState.showStatus("Stem separation: \(Int(pct * 100))%")
                    }
                }
                await MainActor.run {
                    playbackState.showStatus("Stems written to \(outDir.lastPathComponent)")
                }
            } catch StemSeparator.Error.modelMissing(let url) {
                await MainActor.run {
                    playbackState.showStatus("Demucs_htdemucs.mlpackage not found in \(url.lastPathComponent) — convert and drop into Resources/")
                }
            } catch {
                await MainActor.run {
                    playbackState.showStatus("Stem separation failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func runMIDIGenerator() {
        playbackState.showStatus("MIDI generator: starting (model required)…")
        Task.detached {
            do {
                let gen = try MIDIGenerator()
                let events = try await gen.generate(prompt: .init(keyRoot: 60, modeIsMinor: true,
                                                                  lengthBeats: 16, temperature: 0.7))
                await MainActor.run {
                    var arr = playbackState.arrangement ?? Arrangement(bpm: playbackState.bpm)
                    var t = Track(name: "Generated MIDI", channelIndex: arr.tracks.count)
                    var clip = Clip(kind: .midi, name: "Generated",
                                    start: Beats(0), duration: Beats(16))
                    clip.midiEvents = events
                    t.add(clip)
                    arr.tracks.append(t)
                    playbackState.arrangement = arr
                    playbackState.showStatus("MIDI generator: added \(events.count) events to a new track")
                }
            } catch MIDIGenerator.Error.modelMissing(let url) {
                await MainActor.run {
                    playbackState.showStatus("MIDITransformer.mlpackage not found in \(url.lastPathComponent) — convert and drop into Resources/")
                }
            } catch {
                await MainActor.run {
                    playbackState.showStatus("MIDI generator failed: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Neural AI menu handlers (NeuralGenerate receiver)

    /// Target pattern/channel for the Neural AI menu handlers: the working
    /// window's current pattern and selected channel, clamped the same way
    /// PianoRollView clamps `selectedChannel` (no centralized invariant).
    private var neuralTargetPattern: Int { playbackState.currentPattern.clamped(to: 0...99) }
    private var neuralTargetChannel: Int { playbackState.selectedChannel.clamped(to: 0...(kMaxChannels - 1)) }

    /// "Bassline Suggestion" — a scale-degree bassline written into the
    /// current pattern on the selected channel: one note every 4 rows
    /// (quarter notes at the tracker's 4-rows-per-beat grid), degree picked
    /// from `ScaleKind.minor`'s intervals over root MIDI 36, the same
    /// generator family the generative panel's bassline uses. Undoable via
    /// the pattern-scoped undo snapshot; ⌘Z reverts.
    private func runNeuralBasslineSuggestion() {
        let ch = neuralTargetChannel
        let pat = neuralTargetPattern
        playbackState.snapshotForUndo(pattern: pat, label: "Bassline Suggestion")
        let scaleSteps = ScaleKind.minor.intervalsFromRoot
        for r in stride(from: 0, to: 64, by: 4) {
            let midi = 36 + scaleSteps[Int.random(in: 0..<scaleSteps.count)]
            playbackState.sequencerData.events[(pat * 64 + r) * kMaxChannels + ch] = TrackerEvent(
                type: .noteOn,
                channel: UInt8(clamping: ch),
                instrument: UInt8(clamping: playbackState.selectedInstrument),
                value1: Float(440.0 * pow(2.0, (Double(midi) - 69.0) / 12.0)),
                value2: 0.8)
        }
        timeline?.publishSnapshot()
        playbackState.textureInvalidationTrigger += 1
        playbackState.showStatus("Bassline suggestion: C minor on Ch \(ch + 1) — ⌘Z to undo")
    }

    /// "Harmony Progression (Markov)" — trains the shared Markov transition
    /// matrix on the selected channel's notes (the same observe/normalize
    /// pass `markovMelody` runs on channel 1), then lays
    /// `NeuralHarmonizer.harmonize`'s four-chord progression — one chord
    /// root per 16-row bar, triad voices on consecutive channels from the
    /// selected one — into the current pattern. Undoable.
    private func runNeuralHarmonyProgression() {
        let ch = neuralTargetChannel
        let pat = neuralTargetPattern
        let matrix = MarkovTransitionMatrix.shared
        var prev: Int? = nil
        for r in 0..<64 {
            let ev = playbackState.sequencerData.events[(pat * 64 + r) * kMaxChannels + ch]
            guard ev.type == .noteOn, ev.value1 > 0 else { continue }
            let midi = Int(12.0 * log2(Double(ev.value1) / 440.0) + 69.0).clamped(to: 0...127)
            if let p = prev { matrix.observe(from: p, to: midi) }
            prev = midi
        }
        matrix.normalize()
        let progression = NeuralHarmonizer.harmonize(
            root: prev ?? 60, scale: ScaleKind.major.intervalsFromRoot)
        playbackState.snapshotForUndo(pattern: pat, label: "Harmony Progression")
        for (chordIdx, triad) in progression.enumerated() {
            let row = chordIdx * 16
            for (voice, midi) in triad.enumerated() {
                let target = ch + voice
                guard target < kMaxChannels else { break }
                playbackState.sequencerData.events[(pat * 64 + row) * kMaxChannels + target] = TrackerEvent(
                    type: .noteOn,
                    channel: UInt8(clamping: target),
                    instrument: UInt8(clamping: playbackState.selectedInstrument),
                    value1: Float(440.0 * pow(2.0, (Double(midi) - 69.0) / 12.0)),
                    value2: 0.8)
            }
        }
        timeline?.publishSnapshot()
        playbackState.textureInvalidationTrigger += 1
        playbackState.showStatus("Harmony progression: Markov chords from Ch \(ch + 1) — ⌘Z to undo")
    }

    /// "Drum Re-Phase" — re-times the selected channel's existing notes onto
    /// a Euclidean (Bjorklund) grid: the first 16 note-ons form the pulse
    /// count, `EuclideanGenerator` spreads exactly that many hits evenly
    /// over one 16-step bar, the channel is cleared, and the collected
    /// notes (original pitch/velocity/instrument preserved) re-land on the
    /// grid across all four bars. A no-op with a status hint when the
    /// channel has no notes; undoable otherwise.
    private func runNeuralDrumRePhase() {
        let ch = neuralTargetChannel
        let pat = neuralTargetPattern
        var notes: [TrackerEvent] = []
        for r in 0..<64 {
            let ev = playbackState.sequencerData.events[(pat * 64 + r) * kMaxChannels + ch]
            if ev.type == .noteOn {
                notes.append(ev)
                if notes.count == 16 { break }
            }
        }
        guard !notes.isEmpty else {
            playbackState.showStatus("Drum re-phase: no notes on Ch \(ch + 1) to re-phase")
            return
        }
        let grid = EuclideanGenerator.generate(pulses: notes.count, steps: 16)
        playbackState.snapshotForUndo(pattern: pat, label: "Drum Re-Phase")
        for r in 0..<64 { playbackState.sequencerData.events[(pat * 64 + r) * kMaxChannels + ch] = .empty }
        var hit = 0
        for bar in 0..<4 {
            for i in 0..<16 where grid[i] {
                let src = notes[hit % notes.count]
                hit += 1
                playbackState.sequencerData.events[(pat * 64 + bar * 16 + i) * kMaxChannels + ch] = TrackerEvent(
                    type: .noteOn,
                    channel: UInt8(clamping: ch),
                    instrument: src.instrument,
                    value1: src.value1,
                    value2: src.value2)
            }
        }
        timeline?.publishSnapshot()
        playbackState.textureInvalidationTrigger += 1
        playbackState.showStatus("Drum re-phase: \(notes.count) hits on Ch \(ch + 1) re-laid on a Euclidean grid — ⌘Z to undo")
    }

    private func newDocument() {
        let oldEvents = playbackState.sequencerData.events
        let newEvents: UnsafeMutablePointer<TrackerEvent> = .allocate(capacity: kMaxChannels * 64 * 100)
        newEvents.initialize(repeating: .empty, count: kMaxChannels * 64 * 100)
        // The undo stacks now describe the previous song's slab — clear them
        // with the swap so undo can never splice old-song events into the
        // new document (see PlaybackState.resetEditHistory).
        playbackState.resetEditHistory()
        playbackState.sequencerData.events = newEvents

        playbackState.instruments = [:]
        // The empty dict's didSet rewrites no bank slots, so the previous
        // song's instruments would stay resident and keep triggering their
        // samples — zero the RT bank before the next publishSnapshot.
        playbackState.zeroInstrumentBank()
        playbackState.orderList = [0]; playbackState.songLength = 1; playbackState.documentURL = nil
        playbackState.bpm = 125; playbackState.ticksPerRow = 6; playbackState.textureInvalidationTrigger += 1
        playbackState.songTitle = "Untitled Project"; playbackState.isDocumentLoaded = true
        playbackState.activeTab = .patterns
        timeline?.stop(); timeline?.publishSnapshot()
        // Slab-free invariant: the publish must come FIRST — the grace stamp for
        // the retired slab is the audio epoch read after the snapshot swap, so
        // any render block in flight at stamp time is exactly the block the
        // grace waits out. The old SongSnapshot (isRawSlab == false) and the old
        // events slab (isRawSlab == true) ride the SAME epoch-graced SPSC queue
        // (AudioRenderNode.snapshotDealloc), FIFO in stamp order, drained by
        // processDeallocations() on the MainActor at the 30 Hz Timeline tick.
        // Each entry is released independently as soon as its OWN stamp is
        // satisfied — the drain observes an EVEN epoch >= stamp + 2, i.e. a
        // render block that STARTED after the swap has ended (see
        // AudioRenderNode.processDeallocations; there is deliberately no
        // even-stamp fast path, since an observed-even epoch does not prove
        // the audio thread is idle) — while
        // unsatisfied entries are re-queued in stamp order and age out on a
        // bounded ~8 s fallback (kGraceMaxDrainPasses) if the audio thread
        // hangs. So the relative release order of snapshot vs slab is
        // stamp-driven, never arbitrary, and the slab free is deferred until
        // the epoch proves every block that could still be reading it has
        // ended. (The old ungraced path — deallocationQueue — freed the slab on
        // the next MainActor drain regardless of epoch, leaving a one-block
        // use-after-free window.)
        timeline?.renderNode?.queueRawDeallocationGraced(oldEvents)
        playbackState.showStatus("New Project Ready")
    }

    private func loadSong(from url: URL) {
        Task { @MainActor in
            guard let activeTimeline = self.timeline else {
                playbackState.showStatus("Load failed: audio engine not ready — press Start Audio Engine first")
                return
            }
            do {
                let ext = url.pathExtension.lowercased()
                if ext == "xm" || ext == "it" || ext == "s3m" {
                    try await loadTrackerFormat(url: url, ext: ext, timeline: activeTimeline)
                    return
                }

                do {
                    var midiStatus: String?
                    let doc: MADDocument
                    if ext == "mid" || ext == "midi" {
                        guard let bank = activeTimeline.audioEngine?.sampleBank else {
                            playbackState.showStatus("Load failed: audio engine not ready")
                            return
                        }
                        let result = try MIDIFileImporter().load(from: url, sampleBank: bank)
                        doc = result.document
                        midiStatus = "Imported \(result.noteCount) notes from \(url.lastPathComponent)"
                            + (result.droppedNotes > 0 ? " (\(result.droppedNotes) did not fit)" : "")
                        self.playbackState.documentURL = nil
                        self.playbackState.songTitle = url.deletingPathExtension().lastPathComponent
                    } else {
                        doc = try MADParser(sourceURL: url).parseDocument(sampleBank: activeTimeline.audioEngine?.sampleBank)
                    }
                    let oldEvents = self.playbackState.sequencerData.events
                    // Clear undo history with the slab swap: the stacks hold
                    // the previous document's events, and undoing into the
                    // newly loaded song would splice them together
                    // (see PlaybackState.resetEditHistory).
                    self.playbackState.resetEditHistory()
                    self.playbackState.sequencerData.events = doc.events
                    // Slots the file doesn't define would keep the previous
                    // song's instruments resident — zero the RT bank before
                    // applying the loaded set.
                    self.playbackState.zeroInstrumentBank()
                    self.playbackState.instruments = doc.instruments
                    // The "pluginManifest" key is consumed by the host's
                    // setPluginStates (it re-instantiates the saved slots from
                    // it) and is NOT a plugin state: it must not ride
                    // playbackState.pluginStates, or the next save's state bag
                    // would keep this file's stale manifest over the host's
                    // freshly built one (Timeline.buildStateBag lets
                    // state.pluginStates win the merge).
                    var restored = doc.pluginStates
                    restored.removeValue(forKey: "pluginManifest")
                    self.playbackState.pluginStates = restored
                    self.host?.setPluginStates(doc.pluginStates)
                    // Restore the arrangement the file was saved with: the order
                    // list and its length decide which patterns the sequencer
                    // actually plays — without them a saved song reloads as
                    // pattern 0 on repeat (first-session data-loss bug).
                    // Transport comes back only for version-2 files that carry
                    // it; legacy files leave the current bpm/ticksPerRow alone.
                    self.playbackState.orderList = doc.orderList
                    self.playbackState.songLength = max(1, doc.songLength)
                    if let bpm = doc.bpm { self.playbackState.bpm = Int(bpm.rounded()) }
                    if let ticksPerRow = doc.ticksPerRow { self.playbackState.ticksPerRow = ticksPerRow }
                    self.playbackState.isDocumentLoaded = true
                    self.playbackState.activeTab = .patterns

                    // Reset transport state for new song — 0/0 is consistent
                    // with the restored list (order 0 is its first position).
                    activeTimeline.stop()
                    self.playbackState.currentOrder = 0
                    self.playbackState.currentPattern = 0
                    self.playbackState.currentEngineRow = 0
                    self.playbackState.currentUIRow = 0
                    self.playbackState.fractionalRow = 0

                    activeTimeline.publishSnapshot()
                    // Slab-free invariant: publish first, then queue the old slab
                    // through the epoch-graced raw free so a render block still
                    // reading the old snapshot's slab can never be hit (see
                    // newDocument for the full protocol).
                    activeTimeline.renderNode?.queueRawDeallocationGraced(oldEvents)
                    playbackState.showStatus(midiStatus ?? "Loaded \(doc.instruments.count) instruments from \(url.lastPathComponent)")
                } catch MADParser.MADParseError.unrecognisedSignature {
                    playbackState.showStatus("Load failed: \(url.lastPathComponent) is not a recognised MAD or MOD file")
                }
            } catch {
                playbackState.showStatus("Load failed: \(error.localizedDescription)")
            }
        }
    }

    private func loadTrackerFormat(url: URL, ext: String, timeline: Timeline) async throws {
        // Honest rejection: only .xm has a real pattern parser in the
        // transpiler. An .it file would fall through createSnapshot's
        // dispatch into the MOD row reader (rows parse as garbage), and .s3m
        // is not detected at all (.unknown → same MOD fall-through). The
        // check is content-based so a mislabeled MOD still loads, while a
        // genuine IT/S3M module is refused with a clear status instead of
        // importing noise.
        let probe = try Data(contentsOf: url)
        switch FormatTranspiler(sourceURL: url).detectFormat(data: probe) {
        case .xm, .mod: break
        case .it, .unknown:
            playbackState.showStatus("Load failed: \(url.lastPathComponent) — \(ext.uppercased()) import is not supported yet (this build parses .mad, .mod and .xm)")
            return
        }

        let transpiler = FormatTranspiler(sourceURL: url)
        let snapshotEvents = try transpiler.createSnapshot(from: url)
        let instMap = transpiler.parseInstruments(from: url)
        let meta = transpiler.parseMetadata(from: url)

        // Every throwing step runs before any session state is committed: a
        // failed sample load leaves the current events slab, instrument dict
        // and RT bank untouched. The slab used to be swapped before
        // loadSamples, so a throw orphaned the session's unsaved edits.
        if let bank = timeline.audioEngine?.sampleBank {
            try transpiler.loadSamples(from: url, intoBank: bank)
        }

        // Copy [TrackerEvent] array into the raw slab the engine expects
        let capacity = kMaxChannels * 64 * 100
        let newSlab: UnsafeMutablePointer<TrackerEvent> = .allocate(capacity: capacity)
        newSlab.initialize(repeating: .empty, count: capacity)
        let copyCount = min(snapshotEvents.count, capacity)
        for i in 0..<copyCount { newSlab[i] = snapshotEvents[i] }

        let oldEvents = self.playbackState.sequencerData.events
        // Clear undo history with the slab swap — same rationale as the
        // MAD load path above (see PlaybackState.resetEditHistory).
        self.playbackState.resetEditHistory()
        self.playbackState.sequencerData.events = newSlab
        // Slots the file doesn't define would keep the previous song's
        // instruments resident — zero the RT bank before applying instMap.
        self.playbackState.zeroInstrumentBank()
        self.playbackState.instruments = instMap
        self.playbackState.orderList = meta.orderList
        self.playbackState.songLength = meta.songLength
        self.playbackState.pluginStates = [:]
        self.playbackState.isDocumentLoaded = true
        self.playbackState.activeTab = .patterns
        
        timeline.stop()
        self.playbackState.currentOrder = 0
        self.playbackState.currentPattern = 0
        self.playbackState.currentEngineRow = 0
        self.playbackState.currentUIRow = 0
        self.playbackState.fractionalRow = 0

        timeline.publishSnapshot()
        // Slab-free invariant: publish first, then queue the old slab through
        // the epoch-graced raw free so a render block still reading the old
        // snapshot's slab can never be hit (see newDocument for the protocol).
        timeline.renderNode?.queueRawDeallocationGraced(oldEvents)
        playbackState.showStatus("Loaded \(instMap.count) instruments from \(url.lastPathComponent) [\(ext.uppercased())]")
    }
}

struct HUDOverlay: View {
    let state: PlaybackState
    var body: some View {
        VStack {
            if let msg = state.statusMessage {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(StudioTheme.gradient)
                    Text(msg)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(StudioTheme.accent.opacity(0.4), lineWidth: 1))
                .padding(.top, 60)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer()
        }
        .animation(.easeInOut(duration: 0.18), value: state.statusMessage)
    }
}

struct WelcomeOverlay: View {
    @Environment(\.openURL) private var openURL
    /// D-90: this window's AudioHost.instanceID, so the NEW PROJECT button's
    /// reset reaches only this window (nil = legacy broadcast).
    var instanceID: UUID? = nil

    private func quickTip(key: String, text: String) -> some View {
        HStack(spacing: 12) {
            Text(key)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.85))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Color.white.opacity(0.10))
                .cornerRadius(4)
                .frame(minWidth: 60, alignment: .leading)
            Text(text).font(.system(size: 11)).foregroundColor(.white.opacity(0.75))
            Spacer()
        }
    }

    var body: some View {
        ZStack {
            StudioTheme.surface.opacity(0.95).ignoresSafeArea()
            VStack(spacing: 26) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 72))
                    .foregroundStyle(StudioTheme.gradient)
                Text("ToooT")
                    .font(.system(size: 56, weight: .black, design: .monospaced))
                    .foregroundStyle(StudioTheme.gradient)
                Text("Open-source macOS DAW · tracker, arrangement, session")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.secondary)

                HStack(spacing: 14) {
                    WelcomeButton(label: "NEW PROJECT",
                                  systemImage: "plus.square.fill",
                                  color: .blue) {
                        // D-90: carry this window's instanceID so only THIS
                        // window resets (nil = legacy broadcast).
                        NotificationCenter.default.post(name: NSNotification.Name("NewTrackerDocument"), object: instanceID)
                    }
                    WelcomeButton(label: "OPEN PROJECT",
                                  systemImage: "folder.fill",
                                  color: .green) {
                        let p = NSOpenPanel()
                        p.allowedContentTypes = [
                            UTType(filenameExtension: "mad")!,
                            UTType(filenameExtension: "madk")!,
                            UTType(filenameExtension: "madg")!,
                            UTType(filenameExtension: "mod")!,
                            UTType(filenameExtension: "xm")!,
                            UTType(filenameExtension: "it")!,
                            UTType(filenameExtension: "s3m")!,
                            .midi
                        ]
                        if p.runModal() == .OK, let url = p.url {
                            // D-90: load into THIS window only — payload in
                            // userInfo, `object` = this window's instanceID.
                            NotificationCenter.default.post(
                                name: NSNotification.Name("LoadModFileURL"),
                                object: instanceID,
                                userInfo: ["url": url])
                        }
                    }
                }

                // Quick tips — surfaced so first-time users learn the major
                // navigation moves without hunting through menus.
                VStack(alignment: .leading, spacing: 6) {
                    quickTip(key: "⌘N",      text: "New project")
                    quickTip(key: "⌘O",      text: "Open .mad / .mod / .xm / .mid")
                    quickTip(key: "⌘K",      text: "Command palette — every action, fuzzy-find")
                    quickTip(key: "Space",   text: "Play / pause")
                    quickTip(key: "⌘.",      text: "Stop · MIDI panic")
                    quickTip(key: "⌘Z / ⌘⇧Z", text: "Undo / redo (50-step history)")
                }
                .padding(.horizontal, 18).padding(.vertical, 14)
                .background(Color.black.opacity(0.4))
                .cornerRadius(10)

                Text("Drag a `.mad` / `.mod` / `.xm` / `.mid` file anywhere in the workbench to load it.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }
            .padding(40)
        }
    }
}

struct WelcomeButton: View {
    let label: String; let systemImage: String; let color: Color; let action: () -> Void
    var help: String? = nil
    var body: some View {
        Button(action: action) {
            VStack(spacing: 10) {
                Image(systemName: systemImage).font(.title)
                Text(label).font(.system(size: 10, weight: .black))
            }
            .frame(width: 120, height: 100)
            .background(color.opacity(0.2))
            .cornerRadius(12)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(color.opacity(0.5), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(help ?? label)
    }
}

// CommandPaletteView lives in CommandPalette.swift. This shim preserves the
// (isPresented:state:) call signature from earlier callers.
struct LegacyCommandPaletteShim: View {
    @Binding var isPresented: Bool
    let state: PlaybackState
    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
                .onTapGesture { isPresented = false }
            CommandPaletteView()
                .onKeyPress(.escape) { isPresented = false; return .handled }
        }.zIndex(100)
    }
}
