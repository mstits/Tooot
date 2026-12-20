/*
 *  PROJECT ToooT
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *  macOS 15+ Tabbed Document Architecture (minimum per Package.swift).
 */

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ToooT_UI
import ToooT_Core
@preconcurrency import ScreenCaptureKit
import os.log

private let appLog = Logger(subsystem: "com.apple.ProjectToooT", category: "App")

@main
struct ProjectToooTApp: App {
    
    // Global settings for the 2026 Studio Environment
    @State private var globalTheme = "CarbonDeep"
    @State private var captureState = AppState()
    @State private var hotkeyHandler: GlobalHotkeyHandler?

    init() {
        #if os(macOS)
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        #endif
        // ⌘K palette baseline: register the app-scope commands (the ones that
        // route through NotificationCenter) once at launch so the palette is
        // never empty. Session-scoped commands register later, per window,
        // against the live PlaybackState/AudioHost/Timeline.
        CommandRegistry.shared.registerDefaults()
    }

    var body: some Scene {
        // Multi-Window Support: Each song is a discrete instance
        WindowGroup(for: URL.self) { $url in
            TrackerAppView(documentURL: url)
                .frame(minWidth: 1000, minHeight: 700)
                .onAppear {
                    if hotkeyHandler == nil {
                        hotkeyHandler = GlobalHotkeyHandler { Task { @MainActor in toggleRecording() } }
                    }
                    // Materialize the built-in starter templates once so the
                    // File ▸ "New Project from Template…" picker (and the JIT
                    // shell's `template` command) always have .mad files to load.
                    // Idempotent: skips templates already on disk.
                    TemplateManager.materializeBuiltInsIfMissing()
                    #if os(macOS)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        if let window = NSApplication.shared.windows.first(where: { $0.canBecomeMain }) {
                            window.makeKeyAndOrderFront(nil)
                        }
                    }
                    #endif
                }
        }
        .windowStyle(.hiddenTitleBar)
        
        MenuBarExtra {
            MenuBarRecorder(state: captureState, toggleRecording: toggleRecording, refreshWindows: refreshWindows)
        } label: {
            Image(systemName: captureState.isRecording ? "record.circle.fill" : "record.circle")
                .foregroundColor(captureState.isRecording ? .red : .primary)
        }
        .menuBarExtraStyle(.window)
        
        .commands {
            SidebarCommands()
            ToolbarCommands()
            CommandGroup(replacing: .newItem) {
                Button("New Tracker Document") {
                    postToActiveDocument("NewTrackerDocument")
                }.keyboardShortcut("n", modifiers: .command)
                Button("Open Document...") {
                    presentOpenDocumentPanel()
                }.keyboardShortcut("o", modifiers: .command)
                Divider()
                // ⌘S — the handler lives in Timeline (one per open document
                // window); it observes "SaveDocument" and runs the same
                // NSSavePanel + MADWriter flow as the workspace toolbar's save
                // icon. TrackerWorkspace and TrackerAppView are outside the
                // session-ui edit scope, so the notification is the seam.
                Button("Save") {
                    postToActiveDocument("SaveDocument")
                }.keyboardShortcut("s", modifiers: .command)
                Button("New Project from Template…") {
                    presentTemplatePicker()
                }.keyboardShortcut("t", modifiers: [.command, .shift])
                Divider()
                Button("Export Master WAV…") {
                    postToActiveDocument("ExportAudio")
                }.keyboardShortcut("e", modifiers: .command)
                Button("Export Stems…") {
                    postToActiveDocument("ExportStems")
                }.keyboardShortcut("e", modifiers: [.command, .shift])
                Button("Export DAW-Project…") {
                    postToActiveDocument("ExportDAWProject")
                }
            }
            CommandMenu("Tools") {
                Button("Stem Separator (Demucs)…") {
                    postToActiveDocument("RunStemSeparator")
                }
                Button("Generate MIDI (Transformer)…") {
                    postToActiveDocument("RunMIDIGenerator")
                }
                Button("Frequency-Masking Analyzer") {
                    postToActiveDocument("RunMaskingAnalyzer")
                }
                Divider()
                Button("Toggle Stereo Wide") {
                    postToActiveDocument("ToggleStereoWide")
                }
                Button("Toggle Pro Reverb") {
                    postToActiveDocument("ToggleReverb")
                }
                Button("Toggle Master EQ") {
                    postToActiveDocument("ToggleMasterEQ")
                }
            }
            CommandGroup(replacing: .help) {
                Button("ToooT Help") {
                    postToActiveDocument("ShowHelp")
                }.keyboardShortcut("?", modifiers: [.command])
                Button("Keyboard Shortcuts") {
                    postToActiveDocument("ShowHelp", userInfo: ["helpTopic": "keyboard"])
                }
                Button("Troubleshooting") {
                    postToActiveDocument("ShowHelp", userInfo: ["helpTopic": "troubleshooting"])
                }
            }
            CommandMenu("Filter Plugs") {
                Button("Amplitude") { openPluginDialog("amplitude") }
                Button("Backwards") { openPluginDialog("backwards") }
                Button("Crop") { openPluginDialog("crop") }
                Button("Crossfade") { openPluginDialog("crossfade") }
                Button("Depth") { openPluginDialog("depth") }
                Button("Echo") { openPluginDialog("echo") }
                Button("Fade") { openPluginDialog("fade") }
                Button("Invert") { openPluginDialog("invert") }
                Button("Length") { openPluginDialog("length") }
                Button("Mix") { openPluginDialog("mix") }
                Button("Normalize") { openPluginDialog("normalize") }
                Button("Sampling Rate") { openPluginDialog("samplingRate") }
                Button("Silence") { openPluginDialog("silence") }
                Button("Smooth") { openPluginDialog("smooth") }
                Button("Tone Generator") { openPluginDialog("toneGenerator") }
            }
            CommandMenu("Digital Plugs") {
                Button("Complex Fade") { openPluginDialog("complexFade") }
                Button("Fade Note") { openPluginDialog("fadeNote") }
                Button("Fade Volume") { openPluginDialog("fadeVolume") }
                Button("Note Translate") { openPluginDialog("noteTranslate") }
                Button("Propagate") { openPluginDialog("propagate") }
                Button("Revert") { openPluginDialog("revert") }
            }
            CommandMenu("I/O Plugs") {
                Button("Import MIDI") { openPluginDialog("importMIDI") }
                Button("Import Classic App") { openPluginDialog("importClassicApp") }
                Divider()
                Button("AIFF Bridge") { openPluginDialog("ioAIFF") }
                Button("WAVE Bridge") { openPluginDialog("ioWave") }
                Button("FastTracker XI") { openPluginDialog("ioXI") }
                Button("Gravis PAT") { openPluginDialog("ioPAT") }
                // Label matches the ioMINs dialog's own title (PluginDialogs),
                // so the menu and the dialog it opens carry one name.
                Button("Load Sample (Audio File)") { openPluginDialog("ioMINs") }
                Button("Sys7 Sound") { openPluginDialog("ioSys7") }
                Button("QuickTime") { openPluginDialog("ioQuickTime") }
            }
            // The Neural AI items route through the per-window convention
            // (D-90): payload in userInfo, `object` = the active window's
            // AudioHost.instanceID. TrackerUI's receiver turns the first
            // three into the deterministic generators the app really has;
            // the fourth posts straight to the CoreML transformer path.
            CommandMenu("Neural AI") {
                Button("Bassline Suggestion") {
                    postToActiveDocument("NeuralGenerate", userInfo: ["mode": "bassline"])
                }.keyboardShortcut("1", modifiers: [.command, .shift])
                Button("Harmony Progression (Markov)") {
                    postToActiveDocument("NeuralGenerate", userInfo: ["mode": "harmony"])
                }.keyboardShortcut("2", modifiers: [.command, .shift])
                Button("Drum Re-Phase") {
                    postToActiveDocument("NeuralGenerate", userInfo: ["mode": "drums"])
                }.keyboardShortcut("3", modifiers: [.command, .shift])
                Button("Neural Pattern Gen") {
                    // The app's one real neural generator: Tools ▸ Generate
                    // MIDI's CoreML transformer (receiver reports a missing
                    // model instead of failing silently).
                    postToActiveDocument("RunMIDIGenerator")
                }.keyboardShortcut("4", modifiers: [.command, .shift])
            }
            CommandMenu("Transport") {
                // No key equivalent on Play/Stop: a plain-Space menu shortcut
                // captures spacebar in every text field, so transport stays on
                // the button and the ⌘K palette.
                Button("Play/Stop") {
                    postToActiveDocument("TransportToggle")
                }
                Button("Stop") {
                    postToActiveDocument("TransportStop")
                }.keyboardShortcut(".", modifiers: .command)
            }
        }
        
        // Settings Panel
        Window("Studio Settings", id: "settings") {
            StudioSettingsView()
                .frame(minWidth: 520, minHeight: 420)
        }
        .windowResizability(.contentSize)
    }
    
    // MARK: - Per-window command posting (D-90)

    /// Posts a document-scoped command to the window the user is working in.
    /// The menu bar has no SwiftUI window handle, so the target is resolved
    /// through `WindowDocumentRegistry` (key window → AudioHost.instanceID,
    /// registered by each document window's `WindowInstanceRegistrar`); with
    /// no mapped window the post keeps `object: nil`, the legacy broadcast
    /// every window answers (e.g. menu used with no document window open).
    /// Payloads ride in `userInfo` so `object` stays free for the routing
    /// token (D-90): `OpenPluginDialog` carries "pluginType", `ShowHelp`
    /// carries "helpTopic", `LoadModFileURL` carries "url".
    @MainActor
    private func postToActiveDocument(_ name: String, userInfo: [String: Any] = [:]) {
        NotificationCenter.default.post(
            name: NSNotification.Name(name),
            object: WindowDocumentRegistry.shared.keyWindowInstanceID(),
            userInfo: userInfo
        )
    }

    /// Posts `OpenPluginDialog` with the plugin id in `userInfo` under
    /// "pluginType", routed to the active document window.
    @MainActor
    private func openPluginDialog(_ pluginType: String) {
        postToActiveDocument("OpenPluginDialog", userInfo: ["pluginType": pluginType])
    }

    // MARK: - Open Document

    /// File ▸ Open… handler. Shows an NSOpenPanel filtered to the formats
    /// `loadSong(from:)` knows how to parse, then posts the chosen URL on
    /// `LoadModFileURL` so the active workspace picks it up. The previous
    /// implementation posted a `nil` URL on the same notification, which the
    /// receiver silently dropped — so ⌘O appeared to do nothing.
    @MainActor
    private func presentOpenDocumentPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.title = "Open Project"
        panel.prompt = "Open"
        panel.allowedContentTypes = [
            UTType(filenameExtension: "mad")  ?? .data,
            UTType(filenameExtension: "madk") ?? .data,
            UTType(filenameExtension: "madg") ?? .data,
            UTType(filenameExtension: "mod")  ?? .data,
            UTType(filenameExtension: "xm")   ?? .data,
            UTType(filenameExtension: "it")   ?? .data,
            UTType(filenameExtension: "s3m")  ?? .data,
            .midi,
        ]
        if panel.runModal() == .OK, let url = panel.url {
            // D-90: the file goes to the active window only — the URL rides
            // in userInfo, `object` carries the routing instance UUID.
            postToActiveDocument("LoadModFileURL", userInfo: ["url": url])
        }
    }

    // MARK: - New Project from Template

    /// File ▸ New Project from Template… — surfaces the built-in starter
    /// projects TemplateManager has materialized to disk, then posts the chosen
    /// .mad on `LoadModFileURL`, the same path ⌘O and the JIT shell's
    /// `template` command use.
    @MainActor
    private func presentTemplatePicker() {
        TemplateManager.materializeBuiltInsIfMissing()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.title = "New Project from Template"
        panel.prompt = "Create"
        panel.message = "Choose a starter template."
        panel.directoryURL = TemplateManager.templateDirectory()
        panel.allowedContentTypes = [UTType(filenameExtension: "mad") ?? .data]
        if panel.runModal() == .OK, let url = panel.url {
            // D-90: load into the active window only.
            postToActiveDocument("LoadModFileURL", userInfo: ["url": url])
        }
    }

    // MARK: - Capture Controls
    
    @MainActor
    private func toggleRecording() {
        if captureState.isRecording {
            stopCapture()
        } else {
            startCapture()
        }
    }
    
    @MainActor
    private func startCapture() {
        guard let window = captureState.selectedWindow else { return }
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("ToooT_Capture_\(Date().timeIntervalSince1970).mp4")
        Task {
            do {
                try await RecorderManager.shared.startCapture(window: window, outputURL: fileURL)
                captureState.isRecording = true
                captureState.startTimer()
            } catch {
                appLog.error("Capture start failed: \(error)")
            }
        }
    }

    @MainActor
    private func stopCapture() {
        Task {
            do {
                try await RecorderManager.shared.stopCapture()
                captureState.isRecording = false
                captureState.stopTimer()
            } catch {
                appLog.error("Capture stop failed: \(error)")
            }
        }
    }
    
    private func refreshWindows() {
        Task {
            let content = try? await SCShareableContent.current
            await MainActor.run {
                captureState.availableWindows = content?.windows.filter { 
                    $0.isOnScreen && $0.title != nil && !$0.title!.isEmpty 
                } ?? []
            }
        }
    }
}
