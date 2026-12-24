
# ToooT — Open-source macOS DAW

**ToooT** is a high-performance Digital Audio Workstation for **macOS 15+** on **Apple Silicon**. Built entirely in **Swift 6** with strict concurrency, it pairs the classic tracker grid and a linear arrangement with session-grid launch semantics against a zero-allocation audio engine, AUv3 / CLAP / VST3 plugin hosting, mastering-grade metering, and a procedural composition shell.

<img width="2485" height="1219" alt="hero" src="https://github.com/user-attachments/assets/80427647-3422-4508-8ef8-7a42d9aa3eb4" />

![Platform](https://img.shields.io/badge/platform-macOS%2015%2B-lightgrey)
![Swift](https://img.shields.io/badge/swift-6.0-orange)
![License](https://img.shields.io/badge/license-MIT-green)

---

## Features & Capabilities

Project ToooT isn't just a traditional sequencer; it's a modern workstation designed around speed, hardware acceleration, and algorithmic intelligence.

### Audio engine
- **Zero-allocation render thread**: `ToooT_Core` runs on a strictly C-pointer-backed render loop. No Swift arrays, dictionaries, or object allocations happen on the audio thread.
- **Vectorized DSP**: every math operation routes through `vDSP` / Accelerate — Hermite resampling, volume ramping (`vDSP_vrampmul`), summing — easily supporting 256+ concurrent channels.
- **Multi-core offline render**: `renderOfflineConcurrent` parallelizes voice processing across cores with a per-voice scratch pool. Drives `exportAudio` bounces. Parity with the serial path is asserted within the fp32 sum-reorder bound — UAT 53 requires max abs diff < 1e-3.
- **Plugin delay compensation**: per-channel delay machinery for AUv3 chains. Plugin latency is published for wired slots only — per-channel effect inserts are still bypassed until the render-path insert hook lands, and offline exports are not latency-compensated (see `docs/KNOWN-ISSUES.md`).
- **Variable sample rate**: 44.1 / 48 / 88.2 / 96 / 192 kHz threaded end-to-end through the render block, voices, metering, and export.

### Three composition paradigms

- **Tracker grid** — classic ProTracker / FastTracker workflow. 120 Hz Metal-rendered pattern view with GPU instancing for thousands of scrolling cells.
- **Linear arrangement** — Pro Tools / Logic / Reaper paradigm. The engine reads from clips when an arrangement is loaded, falling back to pattern-grid playback otherwise; pattern, audio and MIDI clips all drive the render path. The drag-to-edit timeline surface is not yet wired into the workbench — today arrangements enter through the Generate MIDI tool (`docs/KNOWN-ISSUES.md`).
- **Session grid** — Ableton-style clip-launch engine semantics (quantized launch, live-cell override of arrangement + order list) ship in the render path; the clip-launch grid UI is not yet surfaced in the workbench (`docs/KNOWN-ISSUES.md`).

### Automation
- **Render-path engine automation** — atomic `AutomationSnapshot` swap on the audio thread, evaluated at every row boundary. Targets: `master.volume`, `tempo.bpm`, per-channel volume / pan / send, per-bus volume.
- **Plugin parameter automation** — every loaded AUv3 plugin's parameter tree is registered automatically (`plugin.<channel>.<slot>.<address>`); evaluated at UI tick rate via `AUParameter.setValue` (documented thread-safe).
- **Three-pane editor** — sidebar lists every available target with a status dot per active lane; gridded canvas with bar lines + value markers + curve fill; point inspector with linear / S-curve picker + delete. Click empty space to insert a point, drag to move, click a point to select.

### Tempo, markers, time signatures
- **Tempo automation** — write through the `tempo.bpm` target; engine clamps to [20, 999] at row boundaries.
- **Markers** — named cue points (Verse / Drop / Bridge); `seekToMarker(named:)` jumps the playhead.
- **Time signatures** — multiple signature changes per project, persisted in the `.mad` `TOOO` chunk. Mid-song meter consumption by the render path is in progress.

### Recording + comping
- **Take lanes** — per channel; `RecordingMode { replace, overdub, loop }`. Replace clears prior takes; overdub stacks; loop captures successive passes through a region. Each take's PCM caches into `UnifiedSampleBank` via `TakeLane.cacheInBank` so the render path can trigger voices straight from the bank.
- **Region comping** — drag horizontally on a take row in the **Takes** tab to paint that take active for the dragged span. `CompRegion` is the model; the engine triggers a one-shot voice at every region's `startBeat`. Last-write-wins on overlap.

### Modulation
- **Routing DAG** — patchable LFO / sidechain peak / envelope / MIDI CC sources → channel volume / pan / send, bus volume, master volume destinations. Bipolar slots write `[-amount, +amount]`; unipolar map sin LFOs to `[0, amount]`.
- **Render-thread evaluator** — `evaluateModulation` runs at every row tick after automation, additively writing source × amount into the same destination fields automation touches. 128-slot mod buffer in `RenderResources.modBuffer` is pre-allocated — zero allocations on the audio path. Atomic `ModSnapshot` swap mirrors the automation pattern.

### Tools (offline / actor-based)
- **Stem Separator** — Tools ▸ Stem Separator. CoreML / Demucs htdemucs (MIT). Streaming AVAudioFile I/O, 7.8 s windows with 1 s overlap-add crossfade, ANE / GPU compute. Drop a converted `Demucs_htdemucs.mlpackage` into Resources to activate.
- **Generate MIDI** — Tools ▸ Generate MIDI. CoreML transformer (Magenta MusicTransformer or Anticipation/Mistral-MIDI). Autoregressive sampling with temperature softmax + Magenta performance-event vocabulary decoder. Output drops as a new `.midi` arrangement clip.
- **Frequency-Masking Analyzer** — Tools ▸ Frequency-Masking Analyzer. `vDSP.FFT`, pair-wise spectral overlap detection, ranked `[MaskingSuggestion]` with confidence scoring, recommended dB cuts mapped to the linear-phase EQ band table.

### Open interchange
- **[MIDI file import](docs/TUTORIAL.md#open-a-midi-file)** — Open a `.mid` or `.midi` file as a song with separate parts, sustain and drum sounds. Check the import status for notes that did not fit.
- **DAW-Project export** — File ▸ Export DAW-Project. Bitwig-led MIT XML format. Tracks, pattern/audio/MIDI clips, fades, gains, MIDI notes (paired note-on/off → note-with-duration). Cubase / Studio One / Bitwig read it back.

### Collaboration foundation
- **`Network.framework` P2P** — `NWBrowser` Bonjour discovery on `_tooot._tcp.local.`, `NWListener` for structural sync, UDP multicast for fixed-size 36-byte `ParamPacket` parameter drags. Automerge document layer is a documented seam (vendor `automerge-swift` to enable structural CRDT sync).

### Help & onboarding
- **Help tab** — 17 sections covering Getting Started, Keyboard Shortcuts, File Formats, Arrangement, Session, Takes & Comping, Mastering, Automation, Modulation, AUv3, Stem Separator, MIDI Generator, Masking Analyzer, DAW-Project Export, Collab, Troubleshooting, Resources. Sidebar nav + live search; markdown rendering.
- **Tooltips on hover** across every workbench tab button, transport control, session-grid action, arrangement track header, plugin slot.

### ToooTShell JIT — procedural composition
Integrated floating console for code-driven composition:
- **Generative rhythms**: Euclidean (`euclid`) or TidalCycles-style (`tidal`) drum patterns.
- **Algorithmic transforms**: `humanize` (randomize velocity/timing), `evolve` (procedural note mutations), `reverse`, `shuffle`.
- **Bulk editing**: `fill` for step-sequencing, `arp` for arpeggios, `fade` for velocity ramps.
- **Custom macros**: chain commands (`macro build = copy 1 2; fade 2 out`).

### Generative panel
SwiftUI panel for procedural composition without the JIT shell:
- **8 generators** — Markov Melody / Euclidean Beat / L-System Arp / Harmony Layer / Bassline / Drum Pattern / Chord Progression / Variation.
- **Style picker** — Techno / Drum & Bass / Ambient / Hip-Hop / Jazz / Breakbeat (each shapes the drum pattern generator).
- **Music theory controls** — 12 chromatic keys, 8 scales (major / minor / dorian / phrygian / lydian / mixolydian / pentatonic / blues).
- **Intensity + complexity sliders** — control density per generator.
- **Three flavor tiers** — *Studio* (clean, classic), *Organic* (humanized timing + breath), *Generative* (stochastic / glitchy / experimental).

### Waveform editor
- **Non-destructive DSP**: normalize, reverse, silence, crop, resample, crossfade-looping directly on PCM data.
- **Instant undo buffer**: every DSP edit snapshots into memory; rollback with one click.
- **Harmonic generation**: draw directly onto the spectral canvas or trace imported images to generate wavetables.

### Spatial audio
- **PHASE 3D engine** — Apple's Physical Audio Spatialization Engine drives the actual 3D mix.
- **Top-down spatial editor** — SwiftUI Canvas view: listener at center, draggable channel dots around them. Angle = panning, distance = attenuation, dot size = volume. Distance rings at 1 m / 2 m / 4 m / 8 m, cardinal cross + Front/Back/L/R labels. Hover any channel for live position + volume readout.

### Plugin hosting
- **AUv3** — instrument slots (1 per channel) plus per-bus insert chains (4 slots per aux bus) and a master insert slot for the linear-phase EQ. Per-channel effect inserts load and are surfaced in the DSP Rack, but stay bypassed until the render-path per-channel insert hook lands (loaded ≠ audible — the rack badges them).
- **CLAP** — BSD-3-licensed; full discovery, load, real-time process.
- **VST3** — direct Objective-C++ bridge against the Steinberg SDK. No JUCE.
- **Plugin scan deferred off cold-launch path** — `AUv3HostManager.discoverPluginsAsync()` runs on a detached utility Task; main thread isn't blocked while `AVAudioUnitComponentManager` enumerates.

### Mixing + mastering chain
- **Mixer console** — `StudioKnob` + `StudioFader` widgets, virtualized for high channel counts.
- **Linear-phase EQ in the master chain** — 10 log-spaced bands (31 Hz – 16 kHz), 4096-point overlap-save FFT convolution. Order: EQ → stereo widen → reverb → safety limiter.
- **True-peak limiter** — 4× inter-sample peak detection, 64-sample look-ahead, dBTP ceiling.
- **Multiband compressor** — 3-band Linkwitz-Riley.
- **ITU-R BS.1770-4 LUFS metering** — momentary / short-term / gated integrated.
- **Sidechain ducking** — real-time global routing for compression "pumping" effects.
- **TPDF dither + loudness-normalized export** — Spotify / Apple Music / YouTube / EBU R128 targets.

### Format compatibility
- **Lossless `.mad`** — native chunk-based file format. Preserves DSP state, AUv3 / VST3 plugin state, scenes, arrangements, session grids, automation, markers, time signatures, take lanes.
- **Retro tracker support** — `.mod` and `.xm` load + play. `.it` / `.s3m` import is refused with a clear not-supported status until real parsers exist.
- **Universal drag-and-drop** — drop a sample or project file anywhere in the workbench.
- **Video sync** — load `.mp4` / `.mov` to follow your composition; `VideoSyncModel` corrects drift > 1 frame.
- **Quick Look + Spotlight primitives** — `MADMetadataReader` + `MADThumbnail` ship pure-Foundation extractors ready to drop into a Quick Look `.appex` or Spotlight `.mdimporter`. Recipes in [docs/MAD_QUICKLOOK_SPOTLIGHT.md](docs/MAD_QUICKLOOK_SPOTLIGHT.md).

### macOS native integration
- **AppIntents (Shortcuts.app)** — Open Project / Open Last Autosave / New Project intents (discoverable from Spotlight and the Shortcuts gallery only when built via Xcode — see the AppIntents note under Building and Running).
- **Auto-save + crash recovery** — 60 s autosave cadence, rolling 10-file per-title window. On launch, recent autosaves surface in a recovery sheet for one-click restore.
- **Document type registration** — Finder double-click on `.mad` opens ToooT (UTI declared in `Info.plist`).
- **Keyboard shortcuts** — preset modes (ToooT / Pro Tools / Logic), customizable bindings, persisted via `UserDefaults`.
- **Command palette** — ⌘K fuzzy finder over every shipped command.
- **Undo history browser** — 50-step stack with descriptive labels, jump-to-step.
- **Cold-launch instrumentation** — `os_signpost` intervals on EngineBoot / InternalDSPBoot / OutputUnitBoot under subsystem `com.apple.ProjectToooT` / category `ColdLaunch`.

---

## Architecture

ToooT separates the audio thread (zero-allocation, lock-free) from the UI thread (SwiftUI `@Observable`) via two atomic snapshot bridges — one for song data, one for automation lanes. Every cross-thread mutation goes through them.

```mermaid
graph TD;
    %% UI Layer
    subgraph UILayer [UI Layer · @MainActor]
        UI_WB[SwiftUI Workbench + Tooltips]
        UI_Tracker[Tracker Grid · 120 Hz Metal]
        UI_Arr[Arrangement Timeline]
        UI_Sess[Session Clip Grid]
        UI_Auto[Automation Editor]
        UI_Comp[Comping Canvas · drag-paint]
        UI_Spatial[Spatial Editor · Canvas]
        UI_JIT[JIT Shell]
        UI_Generative[Generative Panel]
        UI_AUv3UI[AUv3 Plugin Window · cached NSViewController]
        UI_Help[Help Tab · 17 sections]
        UI_WB --- UI_Tracker & UI_Arr & UI_Sess & UI_Auto & UI_Comp & UI_Spatial & UI_JIT & UI_Generative & UI_AUv3UI & UI_Help
    end

    %% Tools Layer (offline)
    subgraph ToolsLayer [Tools · offline / actor]
        Tool_Stem[StemSeparator · Demucs CoreML]
        Tool_MIDI[MIDIGenerator · Transformer CoreML]
        Tool_Mask[MaskingAnalyzer · vDSP FFT]
        Tool_DAWP[DAWProjectExporter · open XML]
    end

    %% State Layer
    subgraph StateLayer [State · Swift 6 strict concurrency]
        State_PS[PlaybackState · @Observable]
        State_Seq[SequencerData + InstrumentBank]
        State_Auto[BezierAutomationLane]
        State_Timing[TimingMap · markers + signatures]
        State_Takes[TakeLane + CompRegion]
        State_Arr[Arrangement · clips on tracks]
        State_Sess[SessionGrid · pending + live]
        State_Mod[ModSlot graph]
        UI_WB <==>|two-way binding| State_PS
        State_PS --> State_Seq
        State_PS --> State_Auto
        State_PS --> State_Timing
        State_PS --> State_Takes
        State_PS --> State_Arr
        State_PS --> State_Sess
        State_PS --> State_Mod
        UI_JIT -.->|AST execution| State_PS
    end

    %% Bridge
    subgraph BridgeLayer [Thread-safe bridges]
        Bridge_TL[Timeline · 30 Hz sync loop]
        Bridge_Song[SongSnapshot · atomic swap]
        Bridge_Auto[AutomationSnapshot · atomic swap]
        Bridge_Mod[ModSnapshot · atomic swap]
        State_PS --> Bridge_TL
        Bridge_TL -->|raw pointer slab + arrangement + sessionLive + takeLanes| Bridge_Song
        Bridge_TL -->|merged Core lanes| Bridge_Auto
        Bridge_TL -->|sources + slots| Bridge_Mod
    end

    %% Real-time Audio Layer
    subgraph AudioLayer [Audio engine · CoreAudio render thread]
        Audio_RN[AudioRenderNode]
        Audio_TickSeq[processTickSequencer · row advance]
        Audio_Apply[applyAutomation · row boundary]
        Audio_Mod[evaluateModulation · stacks on automation]
        Audio_Priority[Priority chain: session → arrangement → order list]
        Audio_AudioMIDI[Audio + MIDI clip dispatch]
        Audio_Take[Take comp region trigger]
        Audio_Metro[Metronome trigger · shared offline + RT]
        Audio_Voice[SynthVoice · vDSP_vlint resampler]
        Audio_Sched[RTVoiceScheduler · opt-in parallel voice path]
        Audio_Mix[Per-channel + per-bus vDSP_vsma]
        Audio_Buses[Aux bus inserts · 4 slots × 4 buses]
        Audio_Master[Master EQ → Stereo Wide → Reverb]
        Audio_Lim[Safety limiter + LUFS / true-peak / phase]
        Audio_Out[CoreAudio output]

        Bridge_Song -->|consumed by| Audio_RN
        Bridge_Auto -->|consumed by| Audio_RN
        Bridge_Mod  -->|consumed by| Audio_RN
        Audio_RN --> Audio_TickSeq
        Audio_TickSeq --> Audio_Apply
        Audio_TickSeq --> Audio_Mod
        Audio_TickSeq --> Audio_Priority
        Audio_TickSeq --> Audio_AudioMIDI
        Audio_TickSeq --> Audio_Take
        Audio_TickSeq --> Audio_Metro
        Audio_Priority --> Audio_Voice
        Audio_AudioMIDI --> Audio_Voice
        Audio_Take --> Audio_Voice
        Audio_Voice -.->|optional parallel| Audio_Sched
        Audio_Voice --> Audio_Mix
        Audio_Sched --> Audio_Mix
        Audio_Mix --> Audio_Buses
        Audio_Buses --> Audio_Master
        Audio_Master --> Audio_Lim
        Audio_Lim --> Audio_Out
        Audio_RN -.->|nonisolated polling| Bridge_TL
    end

    %% Plugin Layer
    subgraph PluginLayer [Plugin hosting]
        Plug_AU[AUv3 · per-channel + per-bus + master]
        Plug_CLAP[CLAP · BSD-3]
        Plug_VST3[VST3 · gated by SDK]
        Plug_Reg[pluginParamRegistry · UI-rate automation]
        Plug_View[AUv3ViewCache · NSViewController per AU]
        Plug_AU --> Audio_Mix
        Plug_CLAP --> Audio_Mix
        Plug_VST3 --> Audio_Mix
        Plug_AU -.-> Plug_Reg
        Plug_AU -.-> Plug_View
        Plug_View --> UI_AUv3UI
        Plug_Reg -.-> Bridge_TL
    end

    %% I/O Layer
    subgraph IOLayer [I/O]
        IO_Bank[UnifiedSampleBank · dynamic alloc + take cache]
        IO_MAD[MADParser / MADWriter]
        IO_Spatial[SpatialManager · PHASE 3D]
        IO_Collab[CollabSession · Bonjour + UDP ParamPacket]
        IO_DAWP[DAWProjectExporter · XML]
        IO_Bank -->|raw PCM pointer| Audio_Voice
        IO_MAD -.->|deserialize| State_Seq
        Audio_RN -.->|spatialPush| IO_Spatial
        State_Arr -.->|export| IO_DAWP
        Bridge_TL -.->|broadcast / receive| IO_Collab
    end

    %% Tools fan-out
    Tool_Stem -.->|writes WAV stems| IO_Bank
    Tool_MIDI -.->|adds .midi clip| State_Arr
    Tool_Mask -.->|cuts EQ band| State_PS

    style UI_WB fill:#003f5c,stroke:#fff,stroke-width:2px,color:#fff
    style State_PS fill:#58508d,stroke:#fff,stroke-width:2px,color:#fff
    style Bridge_Song fill:#bc5090,stroke:#fff,stroke-width:2px,color:#fff
    style Bridge_Auto fill:#bc5090,stroke:#fff,stroke-width:2px,color:#fff
    style Bridge_Mod  fill:#bc5090,stroke:#fff,stroke-width:2px,color:#fff
    style Audio_RN fill:#ff6361,stroke:#fff,stroke-width:2px,color:#fff
    style Audio_Out fill:#ffa600,stroke:#fff,stroke-width:2px,color:#fff
```

### Tools + collaboration data flow

The render thread is fenced from anything that could allocate or block. Heavy
work — stem separation, transformer MIDI generation, masking analysis, DAW
interchange, P2P sync — runs entirely in actors on background tasks and
publishes back through the same `Timeline.publishSnapshot()` bridge the rest
of the UI uses.

```mermaid
graph LR;
    User[User] -->|menu / palette| Menu{NotificationCenter}
    Menu -->|RunStemSeparator| Stem[StemSeparator actor]
    Menu -->|RunMIDIGenerator| MIDI[MIDIGenerator actor]
    Menu -->|RunMaskingAnalyzer| Mask[MaskingAnalyzer actor]
    Menu -->|ExportDAWProject| DAWP[DAWProjectExporter]
    Menu -->|ExportAudio / ExportStems| Export[AudioHost.exportAudio / exportStems]

    Stem -->|7.8 s windows| ANE1[CoreML · ANE / GPU]
    MIDI -->|tokens → logits → softmax sample| ANE2[CoreML · ANE / GPU]
    Mask -->|vDSP.FFT per channel| CPU[CPU · Accelerate]

    Stem -->|4× WAV writers| Disk1[Disk · stems folder]
    MIDI -->|ClipMIDIEvent[]| Arr[Arrangement.tracks]
    Mask -->|MaskingSuggestion[]| EQ[LinearPhaseEQ band cut]
    DAWP -->|project.xml + metadata.xml| Disk2[Disk · .dawproject bundle]

    Collab[CollabSession actor] -->|UDP multicast| Wire1[ParamPacket · 36 bytes]
    Collab -->|TCP per peer| Wire2[Automerge change blob · seam]
    Wire1 -->|onParam hook| Timeline[Timeline.publishSnapshot]
    Arr --> Timeline
    EQ --> Timeline
    Timeline -->|atomic swap| Engine[Audio render thread]

    style ANE1 fill:#bc5090,color:#fff
    style ANE2 fill:#bc5090,color:#fff
    style Engine fill:#ff6361,color:#fff
    style Disk1 fill:#ffa600,color:#fff
    style Disk2 fill:#ffa600,color:#fff
```

### Module breakdown

- **`ToooT_Core`** — zero-allocation render loop: `AudioRenderNode`, `SynthVoice`, `RenderResources`, the three atomic-snapshot bridges (`SongSnapshot`, `AutomationSnapshot`, `ModSnapshot`), `EngineSharedState`, `AtomicRingBuffer`, `UnifiedSampleBank`, `MasterMeter` (LUFS / true-peak / phase correlation), `MusicTheory`, `Arpeggiator`, `Arrangement` (with engine consumption — pattern + audio + MIDI clip dispatch), `SessionGrid` (with engine-consumed live cells), `Modulation` (LFO / sidechain / envelope / MIDI CC → channel volume / pan / send / bus / master), `Automation`, `Scenes`, `Markers` + `TimingMap`, `RecordingTake` + `TakeLane` + `CompRegion` (with bank cache), `RTVoiceScheduler` (opt-in pthread-backed parallel voice path), `Fuzzer`, `StabilityMonitor`.
- **`ToooT_UI`** — SwiftUI frontend: tracker grid (Metal 120 Hz), mixer, JIT console, waveform editor, arrangement timeline, session clip grid, three-pane automation editor, spatial editor (Canvas), generative panel, **comping canvas** (drag-paint take regions), **AUv3 plugin window** (cached `NSViewController` via `requestViewController`), **Help tab** (17 sections with sidebar nav + search), **tooltips** across the workbench, command palette, undo-history browser, crash-recovery sheet, video sync, JS scripting host, TTS via `AVSpeechSynthesizer`. Also `AudioHost` (engine wiring, plugin lifecycle, AUv3 parameter registry) and `Timeline` (MainActor 30 Hz sync loop, threads `Arrangement` / `SessionGrid` / `TakeLane` snapshots into the engine).
- **`ToooT_IO`** — `MADParser` / `MADWriter`, `MIDI2Manager` (MIDI 2.0 UMP + MPE dispatch), `SpatialManager` (PHASE 3D), `MADMetadataReader` + `MADThumbnail` (Quick Look / Spotlight extractors), **`CollabSession`** (`NWBrowser` Bonjour discovery + `NWListener` structural sync + UDP `ParamPacket` live tweaks), **`DAWProjectExporter`** (Bitwig-led MIT XML interchange).
- **`ToooT_Plugins`** — AUv3 hosting + bundled DSP (`ReverbPlugin`, `StereoWidePlugin`, `TruePeakLimiter`, `MultibandCompressor`, `LinearPhaseEQ`) + `MasteringExport` (TPDF dither + LUFS normalize) + `OfflineDSP` + `GPU_DSP` (Metal compute kernels), plus **offline tool actors**: `MaskingAnalyzer` (vDSP FFT, pair-wise spectral overlap detection), `StemSeparator` (Demucs CoreML, streaming overlap-add), `MIDIGenerator` (transformer CoreML, Magenta-vocabulary autoregressive sampler).
- **`ToooT_VST3`** — Objective-C++ bridge linking directly against Steinberg's VST3 SDK. No JUCE.
- **`ToooT_CLAP` / `ToooT_CLAP_C`** — BSD-3-Clause CLAP plugin host. BSD-licensed ABI vendored; C loader wraps `dlopen` on `.clap` bundles; Swift layer manages instance lifecycle.

---

## Building and Running

**Requirements:**
- Xcode 16.0+ (macOS 15+). Full Xcode is required, not just Command Line Tools: CLT ships the macOS SDK, but it does not provide the SwiftUI macro plugin binaries (external macro implementations such as `SwiftUIMacros.StateMacro`), so building the `ToooT_UI` tier under CLT alone fails with `external macro implementation type 'SwiftUIMacros.StateMacro' could not be found`.
- Apple Silicon (M-series processor recommended)

```bash
# Clone the repository
git clone https://github.com/mstits/Tooot.git
cd Tooot

# Build via Swift Package Manager. Use `swift build -c release` for the
# shippable build. If your environment cannot use the SwiftPM sandbox
# (e.g. restricted CI containers), add --disable-sandbox to both the
# build and bundle.sh (via DISABLE_SANDBOX=1) so the flags match.
swift build

# Package the application bundle. Run this after a successful build —
# bundle.sh resolves the binary via `swift build --show-bin-path` for the
# chosen configuration and fails with a clear message if it is missing.
# Pass DEBUG=1 to bundle the debug binary; DISABLE_SANDBOX=1 forwards
# --disable-sandbox to the (re)build.
./bundle.sh

# Run the app
open ToooT.app
```

**AppIntents note:** (separate from the macro-plugin requirement above) Shortcuts.app / Spotlight discovery of the shipped AppIntents (Open Project / Open Last Autosave / New Project) requires the AppIntents metadata extraction step that only runs as part of an Xcode build. A plain `swift build` never extracts that metadata, so the intents exist in code but are not discoverable from Shortcuts or Spotlight until the app is built and packaged with Xcode.

---

## Testing

The repository includes a User Acceptance Testing (UAT) suite covering the audio engine, mastering chain (including linear-phase EQ activation + metronome trigger on the offline path), plugin hosting, mixer routing, MIDI 2.0 / MPE dispatch, automation evaluator (engine + plugin params + tempo + markers), modulation DAG (LFO writes), arrangement engine consumption (pattern + audio + MIDI clip dispatch), session-live cell consumption, take comp regions (bank cache → region-start trigger), masking analyzer (synthetic 500 Hz mask detection), DAW-Project XML round-trip, `CollabSession.ParamPacket` wire format, `RTVoiceScheduler` parallel dispatch, snapshot lifecycle (concurrent stress + leak verification), and a multi-second A/B comparison against `openmpt123` for tracker-format fidelity. Concurrent / serial render parity is asserted within a 1e-3 max-abs-diff bound (fp32 sum-order reordering).

The runner must finish with zero failures and prints its own pass and skip counts. Environmental sections that can skip (opt-in openmpt A/B, VST3-SDK branch, AUv3 discovery on a cold cache, Metal-only GPU_DSP, system-plugin hosting) are reported as skipped, not silently dropped and never counted as passes.

```bash
swift build
swift test
"$(swift build --show-bin-path)"/UATRunner
```

For MIDI changes, run `swift test --filter MIDIFileImportTests` to check timing, channel allocation, pattern limits and save/reload. Run `swift test --filter HostedMIDIReceiveTests` to exercise the live input callback on a background thread.

A separate fuzz runner feeds random bytes at the parsers (`MADParser`, MIDI UMP, `FormatTranspiler`) and a stress runner exercises the engine under sustained load:

```bash
BIN="$(swift build --show-bin-path)"
"$BIN"/FuzzRunner
"$BIN"/StressRunner
```

---

## Documentation

Deeper reading in `docs/`:

- [ARCHITECTURE.md](docs/ARCHITECTURE.md) — module graph, thread model, render pipeline, snapshot lifecycle, memory ownership.
- [FEATURE_ROADMAP.md](docs/FEATURE_ROADMAP.md) — honest assessment of what ships today vs what pro DAWs offer; current state of every roadmap item.
- [TUTORIAL.md](docs/TUTORIAL.md) — first-session walkthrough.
- [MAD_FORMAT.md](docs/MAD_FORMAT.md) — `.mad` file layout, instrument header, plugin-state trailer, round-trip guarantees.
- [MAD_QUICKLOOK_SPOTLIGHT.md](docs/MAD_QUICKLOOK_SPOTLIGHT.md) — recipes for wrapping the Quick Look `.appex` and Spotlight `.mdimporter` extensions in Xcode.
- [JIT_SHELL.md](docs/JIT_SHELL.md) — ToooTShell command reference and macro system.
- [KNOWN-ISSUES.md](docs/KNOWN-ISSUES.md) — known deferred issues, one line each with the reason.
- [PLUGINS.md](docs/PLUGINS.md) — AUv3 hosting contract, bundled effects, VST3 status and enablement steps.

For release-by-release changes, see [CHANGELOG.md](CHANGELOG.md).

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.
