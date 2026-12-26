# Changelog

All notable changes to ToooT are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Documentation
- Updated the workspace tutorial, in-app Help and architecture diagrams for MIDI import, Arrangement and Session Grid, hosted MIDI routing and MAD v4.
- Documented differences between live playback and offline export, the `export master TARGET` shell syntax, plugin bypass states and [verification steps](docs/VERIFICATION.md).

### Added
- **MIDI files open as songs**: use ⌘O, drag and drop, the browser or
  I/O Plugs ▸ Import MIDI. The whole song plays at the file's tempo with its
  note lengths and sustain pedal. Each part gets its own simple instrument, and
  drums get drum sounds. Tempo changes keep their real-time length at one song
  tempo. Import used to add notes to the open song, loop the first pattern and
  play every part on instrument 1.
- **Offline/realtime render-parity harness** — `ToooT_Core/RenderParity.swift`
  builds a deterministic project (looping saw bank, per-channel instruments,
  retrigger grid) and drives it through all three render paths — the
  realtime render block, `renderOffline` and `renderOfflineConcurrent` —
  with identical `maxFrames` chunking, resetting transport + mix state
  between passes. `RenderParityHarness.compare/peak` report max-abs and rms
  difference over an in-song comparison window. UAT §74 pins realtime vs
  serial offline bit-exact (with sidechain, PDC and aux sends quiescent the
  two paths execute the identical operation sequence, so any nonzero diff
  is a real parity bug), §75 pins the D-10 master-chain flags on both
  offline paths, §76 extends the serial-vs-concurrent 1e-3 fp-reorder bound
  to a longer window, and §77 asserts the D-36 bus-return ordering (offline
  bus returns summed pre-master-stage, scaling 1:1 with busVolumes and with
  masterVolume × 0.5; live engine block leaves bus summing to the wrapper).
- **Session-view live-cell render path** — `SongSnapshot.sessionLive`
  carries a render-thread-safe `[SessionLiveSnapshot.Cell]` derived from
  `SessionGrid.livePlayback` + per-column `liveSinceBeat`. The render path
  treats live cells as priority-1 overrides over arrangement clips and the
  order list (matches the Ableton "session overrides arrangement" rule).
  Pattern cells substitute the row; `.audio` and `.midi` cells loop with
  per-loop trigger / event dispatch via shared dispatch helper. Quantized
  launches now actually advance: `Timeline.publishSnapshot` calls
  `SessionGrid.advanceLaunches(nowBeat:)` every UI tick. Plus
  `PlaybackState.arrangement` and `PlaybackState.sessionGrid` were added
  so the live engine consumes them — pre-fix only the test harness did.
- **Take comp regions + render path playback** — `TakeLane.regions:
  [CompRegion]` for region-based active-take selection.
  `TakeLane.cacheInBank(_:)` allocates each take's interleaved PCM into the
  unified sample bank; the render path triggers a voice from the cached
  bank region whenever the playhead crosses a region's `startBeat`.
  `RecordingTake` gained `bankOffset`/`bankLength` (runtime-only — never
  persisted). `TakeLaneSnapshot` is the RT-safe handoff.
- **Modulation routing DAG** — new `ToooT_Core/Modulation.swift` with
  `ModSource`, `ModSlot`, `ModSnapshot`. Sources: LFO, sidechain peak,
  envelope, MIDI CC. Destinations: channel volume / pan / send, bus
  volume, master volume. `RenderResources.modBuffer` is a flat 128-slot
  Float* allocated at engine init. `evaluateModulation` runs at every row
  tick after automation, additively writing source × amount into the same
  destination fields automation already touches. Bipolar slots span
  `[-amount, +amount]`; unipolar map sin LFOs to `[0, amount]`. Atomic
  swap pattern + dealloc queue mirrors `AutomationSnapshot`.
- **MaskingAnalyzer (offline frequency-masking)** — `ToooT_Plugins/
  MaskingAnalyzer.swift` is an `actor` that consumes per-channel frozen
  PCM and produces ranked `[MaskingSuggestion]`. Hann-windowed FFT via
  `vDSP.FFT`, 10-band log-spaced binning matching `LinearPhaseEQ`,
  pair-wise mean-energy comparison with configurable threshold + cap.
  Confidence score 0…1. Pure offline — never touches RT thread.
- **StemSeparator scaffold** — `ToooT_Plugins/StemSeparator.swift` is the
  CoreML / Demucs integration scaffold. Streaming AVAudioFile I/O,
  7.8 s window with 1 s overlap-add crossfade, per-stem WAV writers,
  cooperative cancellation, MainActor progress callback. Model is loaded
  from the bundle (`Demucs_htdemucs.mlpackage`); init throws
  `Error.modelMissing` with a clear searched-path if absent.
- **MIDIGenerator scaffold** — `ToooT_Plugins/MIDIGenerator.swift` is the
  same shape: actor, model probe, autoregressive token sampler (softmax
  with temperature), Magenta "performance" vocabulary decoder that emits
  `[ClipMIDIEvent]` ready for a `.midi` arrangement clip.
- **Take-comping UI** — `ToooT_UI/CompingView.swift` renders stacked take
  rows with painted comp regions; horizontal drag paints a region
  active for the dragged span on whichever take row was clicked.
- **AUv3 native-UI embedding** — `ToooT_UI/AUv3PluginViewWindow.swift`
  ships `AUv3ViewCache` (caches `NSViewController` per plugin instance to
  skip XPC handshake on reopen), `AUv3HostedView`
  (`NSViewControllerRepresentable`), `AUv3PluginWindow` (sheet host with
  generic-parameter-list fallback when the plugin doesn't ship a custom
  UI). Uses the documented `requestViewController` path so v3 plugins
  remain out-of-process.
- **CollabSession foundation** — `ToooT_IO/CollabSession.swift` is the
  Network.framework P2P transport: `NWBrowser` Bonjour discovery on
  `_tooot._tcp.local.`, `NWListener` for structural sync (length-prefixed
  blob channel — Automerge applies once dep is vendored), UDP multicast
  for live `ParamPacket` parameter drags. Fixed-size 36-byte packet wire
  format encoded with one `withUnsafeBytes`, no per-call allocations.
- **DAW-Project XML exporter** — `ToooT_IO/DAWProjectExporter.swift`
  serialises `Arrangement` (with tracks, pattern/audio/MIDI clips,
  fades, gains, MIDI notes) to the Bitwig-led MIT-licensed open
  interchange format. Replaces AAF / OMF as the open path for handing
  sessions to other DAWs.
- **Audio + MIDI clip render-path consumption** — `Arrangement` now drives
  audio for every `ClipKind`, not just `.pattern`. Audio clips trigger a
  one-shot voice into the unified bank region at clip onset and silence the
  channel at clip end (`Arrangement.audioClipsStarting/Ending(forChannel:atBeat:)`).
  MIDI clips carry an embedded `[ClipMIDIEvent]` array (relative beat
  offsets, `noteOn`/`noteOff`, MIDI note + velocity + instrument) which the
  render path dispatches at row resolution via the existing voice trigger
  machinery (`Arrangement.midiEvents(forChannel:atBeat:)`). Pattern-clip
  override semantics unchanged. UAT 62 verifies onset, end, noteOn, noteOff
  for both kinds end-to-end.
- **`RTVoiceScheduler` — opt-in worker pool for realtime voice processing**
  — spawns N user-interactive `Thread`s coordinated via per-worker
  `DispatchSemaphore`s plus a single done-semaphore. When
  `EngineSharedState.realtimeMulticoreEnabled = 1`, the realtime render
  block partitions active voices across the pool, each writing into its
  thread-local scratch slot; voice processing + PDC + sidechain peak run
  in parallel, then the audio thread does a serial vDSP_vsma reduce into
  the master + bus accumulators. Defaults to off; flip the flag to opt in.
  UAT 63 covers the scheduler primitive (full dispatch coverage, slot
  ownership, prompt teardown, post-stop fallback).

### Changed
- **Tracker import** now reports unsupported IT and S3M songs before they reach the MOD reader. XM uses its own pattern parser.
- **Workspace and hosting** include Arrangement and Session Grid toolbar toggles, per-device hosted MIDI lists, bus delay compensation and DSP Rack bypass reasons. The [plugin guide](docs/PLUGINS.md) distinguishes live and offline processing.
- **Project saves** use MAD v4 for natural sample rates, retain split channel and order counts, and merge live plugin captures with editor data. See [round-trip limits](docs/MAD_FORMAT.md#round-trip-limits).

### Fixed
- **Live MIDI input** — The hosted-instrument callback now runs safely on
  CoreMIDI’s thread. A regression test sends input from a background thread
  to catch the crash that occurred on the first message during development.
- **Metronome missing from the concurrent offline render (D-10).**
  `renderOfflineConcurrent` — the path `AudioHost.exportAudio` drives for
  every plain bounce — had no metronome summing stage, while `renderOffline`
  and the realtime render block both had one, so "render with click"
  exports silently lost the click (and the flag parity UAT was about to
  assert did not exist). The stage now runs in the concurrent path at the
  same position as the serial path (after the bus-return sum, before the
  master-volume scaling), with the identical per-sample phase/decay
  trajectory; UAT §75 pins the flag on all three paths.
- **Session-grid launches quantized into unplayed patterns.** A launch
  quantized at a boundary inside a pattern the order list skips (order
  [0,1,3], bar-quantized at beat 30 → boundary 32 opens unplayed pattern 2)
  sat pending until a later played pattern's beats passed it — firing many
  bars late with `liveSinceBeat` anchored in the skipped span, so the clip
  started mid-loop, while the publish gate ticked every frame in the
  meantime. `SessionGrid.nextPlayableBoundary(after:quant:playableSpans:)`
  steps the boundary one quant interval per skipped span to the first
  boundary the playhead actually crosses (beat 48 here), and returns nil
  when no playable boundary remains below the highest played pattern's end
  — the launch is dropped then, matching the past-ceiling drop
  `Timeline.syncEngineToUI` already applies. The session view supplies the
  spans (pattern p covers [p·16, p·16+16), from the first `songLength`
  order entries, floored at 0 like the render's order lookup, with fallback
  pattern 0 joining when the list is shorter than songLength).

### Changed
- **UATRunner — section reorder + timeouts.** `§15` (60-second openmpt A/B
  fidelity test) now runs before the summary so its failures count toward
  the pass/fail tally, and the missing-reference-WAV path falls through
  instead of `exit(0)`. `§26` (AUv3 plugin discovery + hosting) runs last,
  bounded by a 15 s discovery timeout and a 30 s hosting timeout — so a
  cold `AVAudioUnitComponentManager` cache prints a skip-with-warning
  rather than gating the rest of the suite (was the v2.0.1 carry-over
  TODO).

## [2.0.1] — 2026-04-26

### Added
- **Spatial Audio editor — proper top-down view** — replaces the previous
  Metal mesh-shader pipeline (which silently failed on base M1 hardware
  and rendered as a black screen everywhere else due to clearColor.alpha
  = 0). New `MetalSpatialView` is pure SwiftUI Canvas: listener glyph
  with nose-pointing-front, concentric distance rings (1 / 2 / 4 / 8 m),
  cardinal Front/Back/L/R labels, 16 colored channel dots distributed
  at 2 m default radius (so first-launch users see content immediately
  instead of every dot piled at origin), drag-to-reposition, hover
  readout: "Ch N · x ?.? m  z ?.? m · vol ??%". Works on every
  macOS-supported GPU.
- **Three-pane Automation editor** — replaces the single-line legacy
  view. Sidebar lists every available target (master volume, tempo BPM,
  per-channel volume + pan for the first 8 channels, per-bus volume —
  plugin params auto-appendable) with a status dot per active lane and
  point counts. Gridded canvas with bar lines (every 4th brighter at
  bar boundaries), value markers at 25 / 50 / 75 %, edge labels, curve
  fills, selected-point ring, empty-state hint. Inspector strip below
  shows TIME / VALUE / INDEX of the selected point + Linear / S-Curve
  picker + Delete. Header has Clear-lane and +Point-at-midpoint
  shortcuts. Click empty space to insert; drag to move; click a point
  to select.
- **Generative panel rebuild** — was 4 buttons on a 1100-character line.
  Now a proper editor: 8 generators (Markov Melody / Euclidean Beat /
  L-System Arp / Harmony Layer / Bassline / Drum Pattern / Chord
  Progression / Variation), style picker (Techno / DnB / Ambient /
  Hip-Hop / Jazz / Breakbeat), 12 chromatic keys, 8 scales, intensity
  + complexity sliders with % readouts, target channel picker,
  variation count stepper. Generators actually use the controls —
  Bassline picks degrees from selected scale + key, Drum Pattern has
  style-specific layouts, Chord Prog plays I–V–vi–IV in the selected
  key. Status messages report what was generated ("Bassline in C
  minor", "Techno drum pattern").
- **UX polish** — welcome screen rewrite (drop "Mac Tracker for the
  Post-Human Era", add ⌘N / ⌘O / ⌘K / Space / ⌘. / ⌘Z keyboard
  shortcut card, drag-and-drop hint), HUD status with translucent
  material card + smooth slide-in/out animation, transport tooltips
  (Space / ⌘. / BPM / TPR), `showStatus` lifetime bumped 3 s → 5 s so
  users actually see messages.
- **Master linear-phase EQ in the master chain** — `LinearPhaseEQ`'s
  4096-point overlap-save FFT convolution is now instantiated by
  `AudioHost` and wired into `RenderBlockWrapper.masterEQBlock`. 10
  log-spaced bands (31 Hz – 16 kHz). `AudioHost.setMasterEQBand(_:dB:)`
  + `EngineSharedState.isMasterEQEnabled` for runtime control. Master
  chain order: EQ → stereo widen → reverb → safety limiter.
- **AUv3 plugin parameter automation** — `AudioHost.pluginParamRegistry`
  walks each loaded plugin's `parameterTree` and registers parameters
  under target IDs `plugin.<channel>.<slot>.<address>` (channel
  inserts), `plugin.<channel>.inst.<address>` (channel instruments),
  `plugin.bus.<bus>.<slot>.<address>` (bus inserts).
  `Timeline.syncEngineToUI` evaluates plugin-targeted automation lanes
  at UI tick rate and writes through `AUParameter.setValue`. Native
  engine params stay on the audio thread; plugin params live at UI
  rate where setValue is documented thread-safe.
- **Tempo automation** — new target ID `tempo.bpm` is honored by the
  audio thread's `applyTarget`. Lanes write directly to
  `state.pointee.bpm` at row boundaries, clamped to [20, 999].
- **Markers + time signatures** — `Marker` + `TimeSignatureChange` +
  `TimingMap` ship in `ToooT_Core`. `PlaybackState.timingMap` carries
  named cue points and a list of meter changes; `seekToMarker(named:)`
  jumps the playhead. Persisted in the `.mad` `TOOO` chunk via
  `exportAsPluginStateData`. Mid-song meter consumption by the render
  path is a follow-up.
- **Recording take lanes** — `RecordingTake` + `TakeLane` per channel,
  `RecordingMode { replace, overdub, loop }`. `commitTakeFromRecording`
  finalises the in-progress capture into the configured channel's
  stack honoring the mode. Replace clears prior takes; overdub / loop
  append latest-active. Codable for `.mad` persistence.
- **Arrangement engine consumption** — `SongSnapshot.arrangement`
  ships as an optional reference. When non-nil,
  `processTickSequencer`'s per-channel event lookup overrides the
  order-list path: a pattern clip on a track at `channelIndex N`
  routes the engine to play that pattern's events for channel N.
  Pattern-grid playback is the fallback when no clip is active. Honors
  track mute / solo. UAT 61 verifies. Pressing play on a populated
  ArrangementView now actually produces audible output. Audio (.audio)
  and MIDI (.midi) clip kinds are still pending.
- **Cold-launch profiling instrumentation** — `AudioHost.SetupTimings`
  exposes wall-clock per phase (engineBoot / internalDSPBoot /
  outputUnitBoot). UAT 57 measures and asserts < 250 ms steady-state.
  `AUv3HostManager` no longer auto-scans on init; Timeline kicks off
  `discoverPluginsAsync()` on a detached utility Task, removing the
  1–3 s `AVAudioUnitComponentManager` scan from cold launch's main
  thread.
- **AppIntents (Shortcuts.app)** — `OpenToooTProjectIntent` (file →
  open in app), `OpenLastAutosaveIntent`, `NewToooTProjectIntent`,
  plus `ToooTShortcutsProvider` so the intents surface in Spotlight
  and the Shortcuts gallery.
- **Crash-recovery prompt on launch** — `TrackerAppView` checks
  `AudioHost.recentAutosaves(maxAgeSeconds: 86_400)` on first appear;
  if anything is found, `CrashRecoveryPromptView` is shown as a sheet
  with restore-latest / dismiss actions. Engine work was already
  shipped in 2.0.0; this wires the UI half.
- **Render-path automation evaluator** — `AutomationSnapshot` is
  published atomically to `AudioRenderNode` and consumed at every row
  boundary. Supported target IDs: `ch.<N>.{volume,pan,send.<bus>}`,
  `bus.<B>.volume`, `master.volume`. Lock-free read/write mirrors the
  song-snapshot pattern. `Timeline.publishSnapshot` republishes
  whenever `PlaybackState` changes (UI Bezier lanes are converted to
  the Core lane format inline).
- **MAD metadata + thumbnail extractors** — `MADMetadataReader.read`
  returns title, format, pattern/channel/instrument counts, and
  instrument names from `.mad` and classic `.mod` files (other tracker
  formats return nil).
  `MADThumbnail.renderPNG` renders a tile-style preview of the
  first pattern via CoreGraphics + ImageIO. Pure Foundation — drops
  into a Quick Look `.appex` or Spotlight `.mdimporter` extension
  target unmodified. Recipes in `docs/MAD_QUICKLOOK_SPOTLIGHT.md`.
- **Cold-launch `os_signpost` instrumentation** — `AudioHost.setup`
  wraps an outer interval plus inner intervals on `EngineBoot`,
  `InternalDSPBoot`, `OutputUnitBoot`. `AUv3Host.scanLog` covers
  plugin discovery. Subsystem `com.apple.ProjectToooT` / category
  `ColdLaunch` for filtering in Instruments.app.
- **`exportAudio` switched to multi-core path** —
  `renderOfflineConcurrent` parallelizes voice processing across
  cores using a per-voice scratch pool. Parity with the serial path
  within the fp32 sum-reorder bound, verified by UAT 53.
- **UAT 53 rewritten** as a real serial-vs-concurrent parity test
  (16 simultaneous voices on saw samples; max diff < 1e-3). Replaces
  the previous silent-input no-op.
- **UAT 55** — automation snapshot lifecycle stress: 500 atomic swaps
  with a concurrent reader thread driving `renderOffline` calls;
  asserts every retired snapshot is released after
  `processDeallocations` drains.

### Fixed
- **Un-promotable session launches pinned the 30 Hz UI rebuild** —
  `Timeline.syncEngineToUI` published a full snapshot every tick while
  `SessionGrid.pendingLaunches` was non-empty, but a launch queued at or
  past the last beat the transport can reach (queued while stopped, or
  quantized past the song's end — the live render wraps to order 0 there)
  can never promote, so one such entry held the events-span snapshot
  memcpy at 30 Hz for the rest of the session. The publish trigger now
  also requires `state.isPlaying` (a frozen playhead cannot cross a
  boundary; queued launches survive pause), launches beyond the
  order-list-derived reachable ceiling are dropped each tick, and
  `Timeline.stop` clears the queue along with the playhead rewind.
- **Scratch-slot collision in `renderOfflineConcurrent`** —
  per-voice scratch slots were allocated as `idx % voiceThreadSlots`
  with `voiceThreadSlots = 8`. `concurrentPerform` doesn't pin
  iterations to threads, so any two voices with the same `idx % 8`
  could collide on the same `threadScratchL/R/Mono` buffers from
  different threads. Symptom: max abs diff of 0.054 between serial
  and concurrent render on a 16-voice test. Fix: `voiceThreadSlots =
  kMaxChannels` and `slot = idx` (no modulo). Memory cost ~20 MB
  allocated once at engine init. Material because v2.0.1's
  `exportAudio` switched to the concurrent path — anyone bouncing
  through it would have heard wrong output.
- **Undersized snapshot deallocation queues** — `automationDealloc`
  (capacity 64) and song `deallocationQueue` (capacity 128) silently
  dropped entries when `push` returned false, leaking the retained
  snapshot at each dropped pointer. Bumped both to 2048, comfortably
  absorbing realistic main-thread bursts.

### Changed
- **`renderResources.voiceThreadSlots`** is now `kMaxChannels` (was
  `8`) — sized for one slot per voice, no modulo aliasing.
- **UI Bezier automation types renamed** — `AutomationLane` /
  `AutomationPoint` in `ToooT_UI/Helpers.swift` are now
  `BezierAutomationLane` / `BezierAutomationPoint` to disambiguate
  from `ToooT_Core.AutomationLane` (render-path representation).
  `Timeline.publishSnapshot` continues to convert between them.
- **Homebrew cask** — `scripts/homebrew-tooot.rb` sha256 filled in
  for the v2.0.0 DMG.

### Documentation
- **`docs/FEATURE_ROADMAP.md`** — accuracy pass against actual code.
  Flipped 8 stale items to ✅ SHIPPED (#7 Automation, #10 Crash
  recovery, #11 Piano Roll CC, #12 MPE, #17 Scene automation, #23
  Video sync, #25 Keyboard shortcuts, #26 Undo browser); 4 to PARTIAL
  (#2, #8, #16, #30, #39). Refreshed pie chart counts and rewrote
  next-session priorities — the original top-five all shipped.
- **`docs/MAD_QUICKLOOK_SPOTLIGHT.md`** — recipes for wrapping
  `MADMetadataReader` and `MADThumbnail` in Quick Look `.appex` and
  Spotlight `.mdimporter` extension bundles via Xcode (SPM doesn't
  produce these bundle types directly).
- **`README.md`** — added AppIntents, multi-core export, render-path
  automation, MAD QL/Spotlight primitives, and macOS Native
  Integration sections; updated test count (100+ → 230+); removed
  broken CI badge; linked the new docs.

### Changed
- **Synthesis tier names** — pretentious sci-fi labels replaced with
  descriptive musical ones, with inline descriptions per choice:
  - `Carbon` → **Studio** (clean, precise, tracker-classic)
  - `Biological` → **Organic** (humanized timing, natural vibrato)
  - `Xenomorph` → **Generative** (stochastic / glitchy / experimental)
  PlaybackState fields renamed in lockstep:
  `carbonCorruption` → `studioCorruption`, `carbonGlitchRate` →
  `studioGlitchRate`, `bioArrhythmiaRate` → `organicTimingDrift`,
  `bioBreathiness` → `organicBreathiness`, `xenoFractalDim` →
  `generativeFractalDim`, `xenoVoidThreshold` →
  `generativeVoidThreshold`.

### Internal
- Cleaned all build warnings to zero: redundant `public` on
  KeyBindings extension static, unnecessary `nonisolated(unsafe)` on
  Sendable `OSLog` constants (AudioHost, AUv3Host), `var ok` →
  `let`, unused `songLength`, discardable result `_ =`,
  `CLAPHost.process` wrapped in nested `withUnsafeMutablePointer` to
  satisfy `[#TemporaryPointers]`.
- Cleanup: gitignore release artifacts (`dist/`, `*.dmg`, `*.dSYM`,
  `*.zip`); fix `var fadeClip` → `let fadeClip` warning in UATRunner.

## [2.0.0] — 2026-04-17

First major release. ~15 000 lines of new, tested code.

### Plugin hosting
- CLAP host (BSD-3, MIT-compatible) — real-time-safe, modern ABI.
  Discovery, load and real-time process ship; the extension surface is
  minimal (notes, transport and timing callbacks unimplemented — see
  `docs/PLUGINS.md`), and no specific vendor build is claimed tested.
- VST3 host — direct Steinberg SDK integration (no JUCE dependency).
- AUv3 host — per-channel insert chains (4 inserts + 1 instrument
  per channel) and bus inserts on the 4 aux buses.

### Mastering
- ITU-R BS.1770-4 LUFS metering (momentary / short-term / gated
  integrated).
- True-peak detection + look-ahead limiter AUv3.
- LUFS-normalized export to Spotify (−14) / Apple Music (−16) /
  YouTube (−14) / EBU R128 (−23) / Amazon Music.
- TPDF dither on bit-depth reduction.
- Multiband compressor (3-band Linkwitz-Riley) + linear-phase FFT EQ
  (4096-point) bundled.

### Composition
- Arrangement timeline view (Pro Tools / Logic paradigm).
- Session grid view (Ableton Live paradigm) with quantized clip
  launch.
- Piano Roll with CC lanes (velocity / mod / expression / pan /
  pitch bend).
- MIDI 2.0 MPE — per-note pitch bend + pressure parsed into the event
  model (the live render path consumes note-on / note-off today; see
  `docs/KNOWN-ISSUES.md` D-53).
- Arpeggiator — 6 modes with hold, octaves, gate probability.
- Music theory — 16 scales, 14 chord qualities, frequency-domain
  quantization.
- Scenes — capture / recall full mixer state.
- Automation lanes with 5 curve types + read/write/touch/latch/trim
  modes.

### Workflow
- ⌘K Command Palette with fuzzy match over every shipped command.
- Keyboard shortcut customization — ToooT / Pro Tools / Logic Pro
  presets.
- Undo history browser — 50-level stack, jump-to-step.
- Project auto-save every 60 s with crash-recovery prompt on
  relaunch.
- JavaScript scripting via JavaScriptCore.
- Text-to-speech via AVSpeechSynthesizer + `/usr/bin/say`.
- Starter content — 32 in-code synthesized instruments
  (`StarterContent.swift`; note: this catalogue is not wired into any
  runtime load path today — the shipped templates synthesize their own
  instruments instead).
- Template projects — Blank / Drum Starter / Ambient Pad /
  Techno Basic.
- MIDI panic (⌘.) — transport stop + all-notes-off.

### Engine + performance
- Variable sample rate — 44.1 / 48 / 88.2 / 96 / 192 kHz end-to-end.
- Multi-core offline render — `DispatchQueue.concurrentPerform` with
  per-thread scratch pool.
- Zero-allocation audio thread (Swift 6 strict concurrency).
- GPU DSP — 5-kernel Metal compute library.
- SOLA time-stretch + pitch-shift.
- Track freeze / stems / mastered export paths wired end-to-end.

### Quality
- UAT: 232 assertions / 0 failures.
- StressRunner: 11 integration scenarios / 0 failures.
- FuzzRunner for parser crash safety.

### Installation

```
brew tap mstits/tooot
brew install --cask tooot
```

Or download the DMG and drag to Applications. macOS 15+, Apple
Silicon (the minimum `Package.swift` declares).

[Unreleased]: https://github.com/mstits/Tooot/compare/v2.0.1...HEAD
[2.0.1]: https://github.com/mstits/Tooot/releases/tag/v2.0.1
[2.0.0]: https://github.com/mstits/Tooot/releases/tag/v2.0.0
