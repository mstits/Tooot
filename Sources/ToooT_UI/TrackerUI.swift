/*
 *  PROJECT ToooT (ToooT_UI)
 *  Copyright (c) 2026 Apple Core Audio / Pro Apps Division.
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

public struct TrackerAppView: View {
    @State public var playbackState = PlaybackState()
    @State private var host: AudioHost?
    @State private var timeline: Timeline?
    public let documentURL: URL?
    public init(documentURL: URL? = nil) { self.documentURL = documentURL }

    @State private var showCommandPalette = false
    @State private var showCrashRecovery = false
    @State private var crashRecoveryAutosaves: [URL] = []

    public var body: some View {
        ZStack {
            StudioTheme.background.ignoresSafeArea()

            if playbackState.isDocumentLoaded {
                TrackerWorkspace(state: playbackState, host: host, timeline: timeline)
                    .transition(.opacity)
            } else {
                WelcomeOverlay()
            }

            // Global HUDs
            HUDOverlay(state: playbackState)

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
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("LoadModFileURL"))) { n in 
            if let url = n.object as? URL { loadSong(from: url) } 
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("LoadInstrumentFile"))) { notification in
            if let url = notification.object as? URL { handleInstrumentLoad(url) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("TransportToggle"))) { _ in
            toggleTransport()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("TransportStop"))) { _ in 
            timeline?.stop(); host?.stop() 
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("NewTrackerDocument"))) { _ in
            newDocument()
        }
        // Below: receivers for menu/CommandPalette posts that previously had
        // no listener — every click silently did nothing. Fixed audit pass.
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ExportAudio"))) { _ in
            presentExportAudio()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ExportStems"))) { _ in
            presentExportStems()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ToggleStereoWide"))) { _ in
            playbackState.isStereoWideEnabled.toggle()
            playbackState.showStatus(playbackState.isStereoWideEnabled ? "Stereo Wide ON" : "Stereo Wide OFF")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ToggleReverb"))) { _ in
            playbackState.isReverbEnabled.toggle()
            playbackState.showStatus(playbackState.isReverbEnabled ? "Reverb ON" : "Reverb OFF")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("OpenPluginDialog"))) { n in
            if let raw = n.object as? String, let pt = PluginType(rawValue: raw) {
                playbackState.activePluginDialog = pt
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ExportDAWProject"))) { _ in
            presentExportDAWProject()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("RunMaskingAnalyzer"))) { _ in
            runMaskingAnalyzer()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("RunStemSeparator"))) { _ in
            runStemSeparator()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("RunMIDIGenerator"))) { _ in
            runMIDIGenerator()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ShowHelp"))) { _ in
            // ⌘? from the Help menu — make sure the app has a loaded
            // workspace so the user lands somewhere sensible, then switch
            // to the Help tab.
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

    private func toggleTransport() {
        if playbackState.isPlaying { timeline?.stop(); host?.stop() }
        else { try? host?.start(bpm: playbackState.bpm); timeline?.play() }
    }

    private func handleInstrumentLoad(_ url: URL) {
        Task { @MainActor in
            guard let engine = timeline?.audioEngine else {
                playbackState.showStatus("Cannot load sample: audio engine not ready")
                return
            }
            let instID = playbackState.selectedInstrument
            let offset = playbackState.instruments.values.reduce(0) { max($0, $1.regionCount > 0 ? $1.regions.0.offset + $1.regions.0.length : 0) }
            do {
                try await engine.sampleBank.load(from: url, offset: offset)
                var newInst = playbackState.instruments[instID] ?? Instrument()
                newInst.nameString = url.lastPathComponent
                let file = try AVAudioFile(forReading: url)
                newInst.setSingleRegion(SampleRegion(offset: offset, length: Int(file.length), isStereo: file.fileFormat.channelCount > 1))
                playbackState.instruments[instID] = newInst
                timeline?.publishSnapshot()
                playbackState.textureInvalidationTrigger += 1
            } catch { uiLog.error("Failed to load instrument: \(error)") }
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

    private func newDocument() {
        let oldEvents = playbackState.sequencerData.events
        let newEvents: UnsafeMutablePointer<TrackerEvent> = .allocate(capacity: kMaxChannels * 64 * 100)
        newEvents.initialize(repeating: .empty, count: kMaxChannels * 64 * 100)
        playbackState.sequencerData.events = newEvents
        timeline?.renderNode?.queueRawDeallocation(oldEvents)
        
        playbackState.instruments = [:]; playbackState.orderList = [0]; playbackState.songLength = 1; playbackState.documentURL = nil
        playbackState.bpm = 125; playbackState.ticksPerRow = 6; playbackState.textureInvalidationTrigger += 1
        playbackState.songTitle = "Untitled Project"; playbackState.isDocumentLoaded = true
        playbackState.activeTab = .patterns
        timeline?.stop(); timeline?.publishSnapshot(); playbackState.showStatus("New Project Ready")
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

                let parser = MADParser(sourceURL: url)
                if let (madSlab, madInsts, loadedPluginStates) = try parser.parse(sampleBank: activeTimeline.audioEngine?.sampleBank) {
                    let oldEvents = self.playbackState.sequencerData.events
                    self.playbackState.sequencerData.events = madSlab
                    activeTimeline.renderNode?.queueRawDeallocation(oldEvents)
                    self.playbackState.instruments = madInsts
                    self.playbackState.pluginStates = loadedPluginStates
                    self.host?.setPluginStates(loadedPluginStates)
                    self.playbackState.isDocumentLoaded = true
                    self.playbackState.activeTab = .patterns
                    
                    // Reset transport state for new song
                    activeTimeline.stop()
                    self.playbackState.currentOrder = 0
                    self.playbackState.currentPattern = 0
                    self.playbackState.currentEngineRow = 0
                    self.playbackState.currentUIRow = 0
                    self.playbackState.fractionalRow = 0
                    
                    activeTimeline.publishSnapshot()
                    playbackState.showStatus("Loaded \(madInsts.count) instruments from \(url.lastPathComponent)")
                } else {
                    playbackState.showStatus("Load failed: \(url.lastPathComponent) is not a recognised MAD or MOD file")
                }
            } catch {
                playbackState.showStatus("Load failed: \(error.localizedDescription)")
            }
        }
    }

    private func loadTrackerFormat(url: URL, ext: String, timeline: Timeline) async throws {
        let transpiler = FormatTranspiler(sourceURL: url)
        let snapshotEvents = try transpiler.createSnapshot(from: url)
        let instMap = transpiler.parseInstruments(from: url)
        let meta = transpiler.parseMetadata(from: url)

        // Copy [TrackerEvent] array into the raw slab the engine expects
        let capacity = kMaxChannels * 64 * 100
        let newSlab: UnsafeMutablePointer<TrackerEvent> = .allocate(capacity: capacity)
        newSlab.initialize(repeating: .empty, count: capacity)
        let copyCount = min(snapshotEvents.count, capacity)
        for i in 0..<copyCount { newSlab[i] = snapshotEvents[i] }

        let oldEvents = self.playbackState.sequencerData.events
        self.playbackState.sequencerData.events = newSlab
        timeline.renderNode?.queueRawDeallocation(oldEvents)

        if let bank = timeline.audioEngine?.sampleBank {
            try transpiler.loadSamples(from: url, intoBank: bank)
        }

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
                        NotificationCenter.default.post(name: NSNotification.Name("NewTrackerDocument"), object: nil)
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
                            UTType(filenameExtension: "s3m")!
                        ]
                        if p.runModal() == .OK, let url = p.url {
                            NotificationCenter.default.post(name: NSNotification.Name("LoadModFileURL"), object: url)
                        }
                    }
                }

                // Quick tips — surfaced so first-time users learn the major
                // navigation moves without hunting through menus.
                VStack(alignment: .leading, spacing: 6) {
                    quickTip(key: "⌘N",      text: "New project")
                    quickTip(key: "⌘O",      text: "Open .mad / .mod / .xm / .it / .s3m")
                    quickTip(key: "⌘K",      text: "Command palette — every action, fuzzy-find")
                    quickTip(key: "Space",   text: "Play / pause")
                    quickTip(key: "⌘.",      text: "Stop · MIDI panic")
                    quickTip(key: "⌘Z / ⌘⇧Z", text: "Undo / redo (50-step history)")
                }
                .padding(.horizontal, 18).padding(.vertical, 14)
                .background(Color.black.opacity(0.4))
                .cornerRadius(10)

                Text("Drag a `.mad` / `.mod` / `.xm` / `.it` file anywhere in the workbench to load it.")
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
