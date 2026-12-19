/*
 *  Help & support documentation surface.
 *
 *  Two entry points:
 *    • As a workbench tab (`WorkbenchTab.help`)
 *    • As a menu item (Help ▸ ToooT Help, ⌘?)
 *
 *  Sections are markdown strings rendered with SwiftUI's native AttributedString
 *  initialiser, which gives us bold / italic / inline code / links for free
 *  without pulling in a markdown library.
 */

import SwiftUI

@MainActor
public struct HelpView: View {
    @State private var query: String = ""
    @State private var selectedSection: HelpSection.ID? = HelpSection.allSections.first?.id

    public init() {}

    public var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            contentPane
        }
        .background(StudioTheme.background)
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("Search help…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
            }
            .padding(8)
            .background(Color.white.opacity(0.05))
            .cornerRadius(6)
            .padding(8)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(filteredSections) { section in
                        Button(action: { selectedSection = section.id }) {
                            HStack {
                                Image(systemName: section.icon)
                                    .frame(width: 18)
                                    .foregroundColor(selectedSection == section.id ? StudioTheme.accent : .secondary)
                                Text(section.title)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(selectedSection == section.id ? .white : .secondary)
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(selectedSection == section.id ? StudioTheme.accent.opacity(0.15) : Color.clear)
                            .cornerRadius(4)
                        }
                        .buttonStyle(.plain)
                        .help(section.title)
                    }
                }
                .padding(8)
            }

            Spacer()

            VStack(alignment: .leading, spacing: 4) {
                Divider()
                Text("ToooT v2.0.x")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.secondary)
                Text("Open-source · MIT")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
            }
            .padding(10)
        }
        .frame(width: 240)
        .background(Color.black.opacity(0.4))
    }

    // MARK: - Content

    private var contentPane: some View {
        ScrollView {
            if let id = selectedSection,
               let section = HelpSection.allSections.first(where: { $0.id == id }) {
                VStack(alignment: .leading, spacing: 16) {
                    Text(section.title)
                        .font(.system(size: 22, weight: .black, design: .monospaced))
                        .foregroundStyle(StudioTheme.gradient)
                    if !section.subtitle.isEmpty {
                        Text(section.subtitle)
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    Divider()
                    ForEach(Array(section.body.enumerated()), id: \.offset) { _, block in
                        helpBlock(block)
                    }
                }
                .padding(28)
                .frame(maxWidth: 760, alignment: .leading)
            } else {
                Text("Select a help topic on the left.")
                    .foregroundColor(.secondary)
                    .padding(28)
            }
        }
    }

    @ViewBuilder
    private func helpBlock(_ block: HelpBlock) -> some View {
        switch block {
        case .heading(let s):
            Text(s)
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(.white)
                .padding(.top, 8)
        case .paragraph(let s):
            if let attr = try? AttributedString(markdown: s) {
                Text(attr)
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.85))
                    .lineSpacing(2)
            } else {
                Text(s).font(.system(size: 12)).foregroundColor(.white.opacity(0.85))
            }
        case .bullets(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(items, id: \.self) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").foregroundColor(StudioTheme.accent)
                        if let attr = try? AttributedString(markdown: item) {
                            Text(attr)
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.85))
                        } else {
                            Text(item).font(.system(size: 12)).foregroundColor(.white.opacity(0.85))
                        }
                    }
                }
            }
        case .keyTable(let entries):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(entries, id: \.key) { entry in
                    HStack(alignment: .top) {
                        Text(entry.key)
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundColor(StudioTheme.accent)
                            .frame(width: 110, alignment: .leading)
                            .padding(4)
                            .background(Color.white.opacity(0.05))
                            .cornerRadius(4)
                        Text(entry.desc)
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.8))
                            .padding(.top, 6)
                    }
                }
            }
        case .code(let s):
            Text(s)
                .font(.system(size: 11, design: .monospaced))
                .padding(10)
                .background(Color.black.opacity(0.45))
                .cornerRadius(6)
                .foregroundColor(.white.opacity(0.9))
        }
    }

    private var filteredSections: [HelpSection] {
        guard !query.isEmpty else { return HelpSection.allSections }
        let q = query.lowercased()
        return HelpSection.allSections.filter { section in
            if section.title.lowercased().contains(q) { return true }
            if section.subtitle.lowercased().contains(q) { return true }
            for block in section.body {
                if block.searchText.lowercased().contains(q) { return true }
            }
            return false
        }
    }
}

// MARK: - Section model

public struct HelpSection: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let icon: String
    public let body: [HelpBlock]
}

public struct HelpKeyEntry: Sendable, Hashable {
    public let key: String
    public let desc: String
    public init(_ key: String, _ desc: String) { self.key = key; self.desc = desc }
}

public enum HelpBlock: Sendable {
    case heading(String)
    case paragraph(String)
    case bullets([String])
    case keyTable([HelpKeyEntry])
    case code(String)

    var searchText: String {
        switch self {
        case .heading(let s), .paragraph(let s), .code(let s): return s
        case .bullets(let xs): return xs.joined(separator: " ")
        case .keyTable(let xs): return xs.map { "\($0.key) \($0.desc)" }.joined(separator: " ")
        }
    }
}

extension HelpSection {
    public static let allSections: [HelpSection] = [
        .gettingStarted, .keyboard, .fileFormats,
        .arrangement, .session, .takesAndComping,
        .mastering, .automation, .modulation,
        .auv3Plugins, .stemSeparator, .midiGenerator, .maskingAnalyzer,
        .dawProjectExport, .collab, .troubleshooting, .resources
    ]

    public static let gettingStarted = HelpSection(
        id: "getting-started",
        title: "Getting Started",
        subtitle: "What ToooT is and the fastest path from launch to sound.",
        icon: "play.circle.fill",
        body: [
            .heading("What is ToooT?"),
            .paragraph("ToooT is a native macOS DAW built on Swift 6 + CoreAudio. It is **MIT-licensed**, **AUv3-hosting**, and combines the **tracker** paradigm (pattern grid, channel events) with a **linear arrangement** (clips on tracks) and a **session view** (Ableton-style clip launcher)."),
            .heading("First five minutes"),
            .bullets([
                "Press **⌘N** for a new project, or **⌘O** to open an existing `.mad`, `.mod`, `.xm`, or `.mid`.",
                "**Space** plays/pauses; **⌘.** stops and panics every voice.",
                "Click any tab in the toolbar to switch surfaces — Sequencer, Mastering, DSP Rack, Spatial 3D, etc.",
                "**⌘K** opens the command palette — every action in the app, fuzzy-find by name."
            ]),
            .heading("Engine model in one sentence"),
            .paragraph("The audio render thread reads an immutable `SongSnapshot` swapped atomically by the UI; everything the UI does goes through `Timeline.publishSnapshot()` so there is **never** a lock or allocation on the audio path."),
        ]
    )

    public static let keyboard = HelpSection(
        id: "keyboard",
        title: "Keyboard Shortcuts",
        subtitle: "Most-used keys. Custom presets live under Studio Settings.",
        icon: "keyboard",
        body: [
            .heading("Transport"),
            .keyTable([
                .init("Space", "Play / pause"),
                .init("⌘.", "Stop · MIDI panic on every voice"),
            ]),
            .heading("File"),
            .keyTable([
                .init("⌘N", "New tracker document"),
                .init("⌘O", "Open `.mad` / `.mod` / `.xm` / `.mid`"),
                .init("⌘E", "Export master WAV"),
                .init("⌘⇧E", "Export stems (per-channel WAVs)"),
            ]),
            .heading("Edit"),
            .keyTable([
                .init("⌘Z", "Undo (50-step history)"),
                .init("⌘⇧Z / ⌘Y", "Redo"),
                .init("⌘K", "Open command palette"),
            ]),
            .heading("Neural AI"),
            .keyTable([
                .init("⌘⇧1", "Bassline suggestion"),
                .init("⌘⇧2", "Harmony analysis"),
                .init("⌘⇧3", "Drum re-phase"),
                .init("⌘⇧4", "Neural pattern gen"),
            ]),
        ]
    )

    public static let fileFormats = HelpSection(
        id: "formats",
        title: "Supported File Formats",
        subtitle: "What ToooT can open, write, and bounce.",
        icon: "doc.fill",
        body: [
            .heading("Project files"),
            .bullets([
                "`.mad` — ToooT-native format (MADK / MADG / Tooo signatures). Round-trips losslessly.",
                "`.mod` / `.xm` — classic tracker formats. Read-only for now; export back to `.mad` to round-trip.",
                "`.mid`: MIDI files open as a new song with one simple instrument per part. Save as `.mad` to keep your changes.",
                "`.it` / `.s3m` — **not supported yet**. Import refuses them with a clear status instead of parsing garbage.",
            ]),
            .heading("Audio import / export"),
            .bullets([
                "**Import** (sample bank): WAV, AIFF, MP3, AAC, ALAC — anything `AVAudioFile` reads at 44.1 kHz / 48 kHz.",
                "**Export** (mixdown): WAV via File ▸ Export Master WAV. With dither + loudness normalization to Spotify / Apple / YouTube / EBU R128 targets.",
                "**Stems**: File ▸ Export Stems renders each tracker channel to its own WAV in a folder you pick.",
            ]),
            .heading("Open interchange"),
            .bullets([
                "**DAW-Project** (Bitwig-led, MIT) — File ▸ Export DAW-Project writes `project.xml` + `metadata.xml`. Cubase / Studio One / Bitwig can read this back.",
                "MIDI 2.0 UMP for I/O — per-note pitch bend, pressure, timbre on supported controllers.",
            ]),
        ]
    )

    public static let arrangement = HelpSection(
        id: "arrangement",
        title: "Linear Arrangement",
        subtitle: "Clips on tracks along a timeline — the Pro Tools / Logic paradigm.",
        icon: "rectangle.split.3x1",
        body: [
            .heading("Concept"),
            .paragraph("An **Arrangement** is a list of **Tracks**, each containing **Clips** at specific beat positions. Three clip kinds:"),
            .bullets([
                "**`.pattern`** — references a tracker pattern by index. Plays that pattern's row events on the track's `channelIndex`.",
                "**`.audio`** — references a region in the unified sample bank. Triggers a one-shot voice at clip onset; silences the voice at clip end.",
                "**`.midi`** — carries an embedded `[ClipMIDIEvent]` list. Note-on/off events dispatch through the same voice trigger machinery.",
            ]),
            .heading("Editing"),
            .paragraph("The render path consults `Arrangement.activePatternRow / audioClipsStarting / midiEvents` per row tick — no clip = falls back to the order-list. Note: the timeline editing surface (drag to move, drag the right edge to resize) is not yet wired into the workbench — today arrangements enter through the Tools ▸ Generate MIDI clip path. See `docs/KNOWN-ISSUES.md`."),
        ]
    )

    public static let session = HelpSection(
        id: "session",
        title: "Session View",
        subtitle: "Ableton-style clip launcher with quantized launch.",
        icon: "square.grid.3x3",
        body: [
            .heading("Layout"),
            .paragraph("A grid of clip slots: rows = scenes (across all tracks), columns = tracks (one per tracker channel). Click a cell with a clip to **launch** it; click an empty cell to add a new clip."),
            .heading("Quantization"),
            .paragraph("Launches snap to the boundary you pick from the toolbar (Now / 1/8 / 1/4 / 1/2 / 1 Bar / 2 Bar / 4 Bar). The engine promotes pending → live at the next boundary; the cell turns yellow (pending) then green (live)."),
            .heading("Priority chain"),
            .paragraph("When the playhead is in a row the engine resolves dispatch in this order: **session live cell** → **arrangement clip override** → **order-list pattern**. Same rule as Ableton."),
            .heading("Status"),
            .paragraph("The engine side ships (live cells, quantized launch, the priority chain above). The clip-launch grid itself is not yet wired into the workbench tabs — there is no cell to click today. See `docs/KNOWN-ISSUES.md`."),
        ]
    )

    public static let takesAndComping = HelpSection(
        id: "takes",
        title: "Takes & Comping",
        subtitle: "Record many passes; paint regions to pick the best bits.",
        icon: "rectangle.stack",
        body: [
            .heading("Recording modes"),
            .bullets([
                "**Replace** — each new pass clears the channel's takes.",
                "**Overdub** — new passes append; latest is active.",
                "**Loop** — punch-in at a region; one take per loop pass.",
            ]),
            .heading("Comping"),
            .paragraph("The Takes tab lists every recorded take as a stacked row. **Drag** horizontally on a take to paint a comp region — that take becomes active for the dragged span. Overlapping regions follow last-write-wins."),
            .heading("Engine playback"),
            .paragraph("Each take's PCM is allocated into the unified sample bank via `TakeLane.cacheInBank`. The render path triggers a one-shot voice at every region's `startBeat` — same shape as audio clips."),
        ]
    )

    public static let mastering = HelpSection(
        id: "mastering",
        title: "Mastering Chain",
        subtitle: "Linear-phase EQ → stereo widen → reverb → safety limiter.",
        icon: "slider.vertical.3",
        body: [
            .heading("Order"),
            .paragraph("The master chain runs **post-mix, pre-export** in this fixed order:"),
            .bullets([
                "**Linear-phase EQ** — 10 log-spaced bands (31 Hz – 16 kHz). Toggle and adjust per band from the Mastering tab.",
                "**Stereo Wide** — single-knob widener.",
                "**Reverb** — convolution-based, room → hall.",
                "**Safety limiter** — true-peak ceiling, look-ahead 64 samples.",
            ]),
            .heading("Metering"),
            .paragraph("ITU-R BS.1770-4 LUFS (momentary / short-term / integrated) + 4× true-peak + L/R phase correlation. Visible on the Mastering tab; also written into `EngineSharedState` so any UI can read it without sampling the audio thread."),
            .heading("Loudness-normalized export"),
            .paragraph("File ▸ Export Master WAV with options: target = Spotify / Apple Music / YouTube / EBU R128 / Amazon. Two-pass measure-then-apply, true-peak ceiling capped, residual overs soft-clipped via tanh."),
        ]
    )

    public static let automation = HelpSection(
        id: "automation",
        title: "Automation Lanes",
        subtitle: "Timeline curves for any RT-safe parameter.",
        icon: "chart.line.uptrend.xyaxis",
        body: [
            .heading("Targets"),
            .bullets([
                "Channel volume / pan / per-bus send — `ch.<N>.{volume,pan,send.<bus>}`",
                "Bus volume — `bus.<B>.volume`",
                "Master volume — `master.volume`",
                "Tempo — `tempo.bpm` (clamped to 20–999)",
                "AUv3 plugin params — `plugin.<channel>.<slot>.<paramAddress>`",
            ]),
            .heading("Editing"),
            .paragraph("Click in the canvas to insert a point; drag to move; click a point to select. Inspector below shows TIME / VALUE / INDEX + curve picker (Linear / S-Curve) + Delete."),
            .heading("RT path"),
            .paragraph("`AutomationSnapshot` is published atomically. The render evaluator runs every row tick before voices trigger, so automation values are correct from the first sample of each row."),
        ]
    )

    public static let modulation = HelpSection(
        id: "modulation",
        title: "Modulation Routing (DAG)",
        subtitle: "Patchable LFO / sidechain / envelope → channel volume / pan / send.",
        icon: "wave.3.left.circle",
        body: [
            .heading("Sources"),
            .bullets([
                "**LFO** — `param` is the rate in Hz (Float bits in UInt32).",
                "**Sidechain peak** — tracks `RenderResources.sidechainPeak`.",
                "**Envelope** — ADSR drive (reserved).",
                "**MIDI CC** — `param` is the CC number 0–127.",
            ]),
            .heading("Slots"),
            .paragraph("A `ModSlot` connects a source index → destination kind + index, scaled by `amount`. Bipolar slots write `[-amount, +amount]`; unipolar map sin LFOs to `[0, amount]`."),
            .heading("Evaluation"),
            .paragraph("Runs at every row tick **after** automation, so modulation stacks additively on top of automation-set values. The 128-slot mod buffer in `RenderResources.modBuffer` is pre-allocated — zero allocations on the audio path."),
        ]
    )

    public static let auv3Plugins = HelpSection(
        id: "auv3",
        title: "AUv3 Plugin Hosting",
        subtitle: "4 inserts per channel + 1 instrument + 4 inserts per bus.",
        icon: "fx",
        body: [
            .heading("Loading"),
            .paragraph("AUv3 plugins discover automatically via `AVAudioUnitComponentManager`. Cold scan can take 1–3 s; ToooT defers it to a detached `Task` so cold launch isn't blocked. Once discovery completes, the plugin browser surfaces every installed v3 unit."),
            .heading("Native UI"),
            .paragraph("Each loaded plugin's native UI is reachable from the **DSP Rack** tab — click a plugin row in the *Loaded AUv3 Inserts* section to open its native `NSViewController` in a sheet. View controllers are cached per plugin instance so reopening doesn't redo the XPC handshake."),
            .heading("Out-of-process"),
            .paragraph("AUv3 hosting is out-of-process by default on macOS — plugin crashes don't take down ToooT. The render block does a per-block `internalRenderBlock` call, RT-safe."),
        ]
    )

    public static let stemSeparator = HelpSection(
        id: "stems",
        title: "Stem Separator (Demucs)",
        subtitle: "Tools ▸ Stem Separator. Splits a mix into drums / bass / vocals / other.",
        icon: "scissors",
        body: [
            .heading("Setup"),
            .paragraph("Bring your own model — Demucs v4 (htdemucs) is MIT-licensed. Convert with `coremltools`:"),
            .code("""
python -m coremltools.converters.unified \\
    --source pytorch \\
    --input demucs_htdemucs.pt \\
    --output Demucs_htdemucs.mlpackage \\
    --compute-units cpuAndNeuralEngine
"""),
            .paragraph("Drop the resulting `Demucs_htdemucs.mlpackage` into the app bundle's Resources folder. ToooT probes for it on init; if absent the menu reports a clear *modelMissing* status."),
            .heading("How it runs"),
            .paragraph("Streams the input file in 7.8 s windows with 1 s overlap. Each window runs through CoreML on the ANE; outputs crossfade with overlap-add. Progress reports back to the status HUD as percent-complete."),
        ]
    )

    public static let midiGenerator = HelpSection(
        id: "midi-gen",
        title: "Generate MIDI (Transformer)",
        subtitle: "Tools ▸ Generate MIDI. Local transformer → new arrangement clip.",
        icon: "brain.head.profile",
        body: [
            .heading("Models"),
            .bullets([
                "**Magenta MusicTransformer** (Apache 2.0) — well-documented.",
                "**Anticipation / Mistral-MIDI** (MIT) — smaller, conventional tokenizer.",
            ]),
            .heading("Setup"),
            .paragraph("Convert your transformer to `MIDITransformer.mlpackage` via `coremltools` and drop it into Resources. ToooT uses Magenta's *performance event* vocabulary by default (PAD / SOS / EOS / 128 note-on / 128 note-off / 128 time-shift / velocity-bin)."),
            .heading("Output"),
            .paragraph("Generated `[ClipMIDIEvent]` becomes a new `.midi` arrangement clip on a fresh track. The render path picks it up immediately on the next snapshot publish."),
        ]
    )

    public static let maskingAnalyzer = HelpSection(
        id: "masking",
        title: "Frequency-Masking Analyzer",
        subtitle: "Tools ▸ Frequency-Masking Analyzer. Suggests EQ cuts by spectrum overlap.",
        icon: "waveform.and.magnifyingglass",
        body: [
            .heading("How it works"),
            .paragraph("Per channel, computes a Hann-windowed FFT (via `vDSP.FFT`) over frozen PCM. Bins energy into the same 10 log-spaced bands the linear-phase EQ uses. Pair-wise compares mean band energy: if channel A exceeds B by ≥ 6 dB and B is above the noise floor, A is masking B in that band."),
            .heading("Output"),
            .paragraph("Ranked `[MaskingSuggestion]` list — masked channel, masking channel, band centre, recommended dB cut, confidence 0–1. The suggested cut is half the masking ratio, capped at −6 dB."),
            .heading("Limitations"),
            .paragraph("v1 is offline-only. Caller must pre-freeze each channel to PCM (`AudioHost.freezeChannel`) before handing the list to `MaskingAnalyzer.analyze`. The Tools menu item ships the wiring but the freeze-loop is reserved for v2."),
        ]
    )

    public static let dawProjectExport = HelpSection(
        id: "dawproject",
        title: "DAW-Project Export",
        subtitle: "File ▸ Export DAW-Project. Open interchange XML.",
        icon: "square.and.arrow.up",
        body: [
            .heading("What it is"),
            .paragraph("DAW-Project is the Bitwig-led MIT open interchange format. Cubase / Studio One / Bitwig all read it. Replaces AAF / OMF as the proper open path."),
            .heading("What we export"),
            .bullets([
                "Tempo + time signature",
                "Tracks (with mute/solo state)",
                "Clips (pattern → midi-typed, audio → audio-typed, midi → midi-typed)",
                "Per-clip gain + fades",
                "MIDI notes (paired note-on/off into note-with-duration)",
            ]),
            .heading("Round-trip"),
            .paragraph("v1 is export-only. Round-trip import is a follow-up; for now, ToooT writes XML other DAWs can import, not vice versa."),
        ]
    )

    public static let collab = HelpSection(
        id: "collab",
        title: "P2P Collaboration",
        subtitle: "Network.framework + Bonjour discovery + UDP parameter stream.",
        icon: "person.2.fill",
        body: [
            .heading("Architecture"),
            .bullets([
                "**Discovery** — Bonjour on `_tooot._tcp.local.` via `NWBrowser`",
                "**Structural sync** — TCP per peer; length-prefixed Automerge change blobs",
                "**Live tweaks** — UDP multicast at 60 Hz; fixed-size 36-byte `ParamPacket`",
            ]),
            .heading("Latency"),
            .paragraph("LAN one-way is typically 1–5 ms; user-perceived latency including jitter buffer is well under 30 ms. Two collaborators can move the same fader without conflict; structural edits (clip moves, instrument loads) sync via Automerge."),
            .heading("Status"),
            .paragraph("Transport (Bonjour + NWConnection + UDP packet wire format) ships in v2.0.x. The Automerge document layer requires vendoring `automerge-swift` — currently a documented seam."),
        ]
    )

    public static let troubleshooting = HelpSection(
        id: "troubleshooting",
        title: "Troubleshooting",
        subtitle: "Things that go wrong and how to fix them.",
        icon: "wrench.and.screwdriver.fill",
        body: [
            .heading("App opens but no sound"),
            .bullets([
                "Press **Space** — transport may be paused.",
                "Check the master volume slider on the Mastering tab.",
                "Verify the engine is up — the status HUD should not say *audio engine not ready*.",
                "Pick a different output device in macOS sound preferences if your default is muted.",
            ]),
            .heading("Plugin scan hangs"),
            .paragraph("A cold `AVAudioUnitComponentManager` cache can take noticeably longer the first time. ToooT runs the scan in the background off the cold-launch path — the plugin list populates progressively."),
            .heading("Crashed during a session"),
            .paragraph("On next launch, ToooT scans for autosaves newer than 24 hours and presents a recovery prompt. Cadence is 60 s of wall-clock time; rolling window of 10 saves per project."),
            .heading("Imported file doesn't load"),
            .paragraph("Check the status HUD for the specific reason: *not a recognised MAD or MOD file* means the parser's signature/marker probe failed; *audio engine not ready* means the engine hasn't booted yet (wait a moment after launch)."),
            .heading("Stem separator / MIDI generator says model missing"),
            .paragraph("These ship with a clear sentinel — convert the model and drop the `.mlpackage` into the app bundle's Resources folder. See the dedicated help sections."),
        ]
    )

    public static let resources = HelpSection(
        id: "resources",
        title: "Resources & Source",
        subtitle: "Where to learn more.",
        icon: "book.fill",
        body: [
            .heading("Documentation"),
            .bullets([
                "`docs/ARCHITECTURE.md` — module layout + render-thread invariants",
                "`docs/FEATURE_ROADMAP.md` — what ships today vs what's planned",
                "`docs/MAD_FORMAT.md` — `.mad` binary format spec",
                "`docs/PLUGINS.md` — AUv3 / CLAP / VST3 hosting notes",
                "`docs/TUTORIAL.md` — step-by-step first session",
                "`CHANGELOG.md` — release-by-release diff",
            ]),
            .heading("Open formats ToooT prefers"),
            .bullets([
                "**CLAP** (BSD-3) over VST3 (proprietary SDK gate)",
                "**Ambisonic B-format** + binaural over Atmos (closed Dolby renderer)",
                "**DAW-Project** (MIT) over AAF / OMF",
                "**Automerge** (MIT) over central-server collab",
            ]),
            .heading("License"),
            .paragraph("ToooT is **MIT**. No GPL/AGPL dependencies. Build it, fork it, ship it — open-source authoring is the goal."),
        ]
    )
}
