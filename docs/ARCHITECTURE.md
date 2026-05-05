# ToooT Architecture

## Module graph

```mermaid
graph TD
    App[ProjectToooTApp<br/>executable<br/>File / Tools / Help menus]
    UI[ToooT_UI<br/>SwiftUI · Metal · AudioHost · Timeline<br/>+ Comping · AUv3 plugin window · Help tab · tooltips]
    Core[ToooT_Core<br/>AudioRenderNode · SynthVoice · EngineSharedState<br/>+ Modulation · RTVoiceScheduler<br/>+ Arrangement / Session / Take render-path]
    IO[ToooT_IO<br/>MADParser/Writer · MIDI2Manager · SpatialManager<br/>+ CollabSession · DAWProjectExporter]
    Plugins[ToooT_Plugins<br/>Reverb · StereoWide · MultibandComp · LinearPhaseEQ · TruePeakLimiter<br/>+ MaskingAnalyzer · StemSeparator · MIDIGenerator]
    VST3[ToooT_VST3<br/>Steinberg SDK · Obj-C++]
    CLAP[ToooT_CLAP<br/>BSD-3 plugin host]
    CLAPC[ToooT_CLAP_C<br/>C ABI + dlopen loader]

    App --> UI
    UI --> Core
    UI --> IO
    UI --> Plugins
    UI --> CLAP
    IO --> Core
    Plugins --> Core
    Plugins --> VST3
    CLAP --> CLAPC
```

| Module | Role |
|---|---|
| `ToooT_Core` | Zero-allocation render loop: `AudioRenderNode`, `SynthVoice`, `RenderResources` (incl. 128-slot pre-allocated `modBuffer`), three atomic snapshot bridges (`SongSnapshot` + `AutomationSnapshot` + `ModSnapshot`), `EngineSharedState`, `AtomicRingBuffer`, `UnifiedSampleBank` (with dynamic allocator + take cache), `MasterMeter` (LUFS / true-peak / phase correlation), `MusicTheory`, `Arpeggiator`, `Arrangement` (pattern + audio + MIDI clip render-path), `SessionGrid` (with engine-consumed live cells), `Modulation` (LFO / sidechain / envelope / MIDI CC → channel volume / pan / send / bus / master), `Automation`, `Scenes`, `Markers` + `TimingMap`, `RecordingTake` + `TakeLane` + `CompRegion` (with `cacheInBank`), `RTVoiceScheduler` (opt-in pthread parallel voice path), `Fuzzer`, `StabilityMonitor`. |
| `ToooT_IO` | Parsers / writers (`MADParser`, `MADWriter`, `FormatTranspiler`), `MIDI2Manager` (UMP in+out, MPE dispatch, clock), `SpatialManager` (PHASE), `MADMetadataReader` + `MADThumbnail` (Quick Look / Spotlight extractors — pure Foundation + CoreGraphics), `CollabSession` (`NWBrowser` Bonjour + `NWListener` structural + UDP `ParamPacket`), `DAWProjectExporter` (Bitwig MIT XML interchange). |
| `ToooT_Plugins` | Bundled DSP units: `ReverbPlugin`, `StereoWidePlugin`, `TruePeakLimiter`, `MultibandCompressor`, `LinearPhaseEQ`, `MasteringExport`, `AUv3HostManager` (lazy-scan via `discoverPluginsAsync`), `OfflineDSP` + `GPU_DSP`. Plus offline tool actors: `MaskingAnalyzer` (vDSP FFT + pair-wise spectral overlap), `StemSeparator` (Demucs CoreML streaming overlap-add), `MIDIGenerator` (transformer CoreML autoregressive sampler). |
| `ToooT_VST3` | Obj-C++ bridge that links directly against Steinberg's VST3 SDK. Gated behind `TOOOT_VST3_SDK_AVAILABLE`. |
| `ToooT_CLAP` / `ToooT_CLAP_C` | BSD-3-Clause CLAP host. `_C` carries the minimal ABI header + dlopen loader; the Swift side does discovery + instance management. |
| `ToooT_UI` | SwiftUI workbench, Metal pattern grid (120 Hz), Piano Roll with CC lanes, arrangement + session views, three-pane automation editor, comping canvas (drag-paint take regions), AUv3 plugin window (cached `NSViewController` via `requestViewController`), Help tab (17 sections + sidebar + search), tooltips across the workbench, spatial editor (Canvas, no Mesh shaders), generative panel, JIT shell, command palette (⌘K), undo-history browser, crash-recovery sheet, video sync, `AudioHost` (engine wiring + AUv3 parameter registry + plugin-state save/load + loaded-plugin enumerator), `Timeline` (30 Hz MainActor sync + plugin-param automation tick + arrangement / session-live / take-lane snapshot capture). |
| `ProjectToooTApp` | App entry, multi-window scene, MenuBarExtra screen recorder, File menu (Open / Export Master WAV / Export Stems / Export DAW-Project), Tools menu (Stem Separator / MIDI Generator / Masking Analyzer / Stereo-Wide / Reverb), Help menu (⌘? → ToooT Help / Keyboard Shortcuts / Troubleshooting), AppIntents (`OpenToooTProjectIntent`, `OpenLastAutosaveIntent`, `NewToooTProjectIntent`) + `ToooTShortcutsProvider`. |

## Thread model

Three threads are load-bearing:

| Thread | Actor / isolation | Rules |
|---|---|---|
| Audio I/O (CoreAudio) | `nonisolated` — entered via `renderBlock` | No heap allocation, no locking, no Swift ARC traffic, no `@MainActor` calls. Reads snapshot via a single `Atomic<UInt>` exchange. |
| UI | `@MainActor` | Never dereferences audio-thread pointers directly. Reads playback state via `EngineSharedState` snapshot fields written by the render thread (naturally atomic on arm64 aligned word stores). |
| Background | default actor | MIDI clock timer (`DispatchSource.userInteractive`), recording tap drain, async export, autosave. |

The single legal write path from UI to engine is `AudioRenderNode.swapSnapshot(_:SongSnapshot)`, which performs an atomic pointer exchange and queues the old snapshot for main-thread deallocation via `processDeallocations`.

## Render pipeline (per audio buffer)

```mermaid
flowchart TD
    A[AUInternalRenderBlock called] --> B[Load snapshots<br/>Atomic.load: song + automation + mod]
    B --> C[Drain MIDI event ringbuffer<br/>dispatch note-on/off to voices]
    C --> D{Per-tick loop<br/>while samples < frames}
    D -->|tick| E[processTickSequencer<br/>row advance · auto · mod · effects]
    E --> E1{currentTick == 0?}
    E1 -->|yes| F0[Priority chain:<br/>session live → arrangement → order list]
    E1 -->|yes| F1[applyAutomation<br/>master.volume / tempo.bpm /<br/>ch.N.volume·pan·send.B / bus.B.volume]
    E1 -->|yes| FM[evaluateModulation<br/>LFO / sidechain / env / CC<br/>→ stack on automation]
    E1 -->|yes| FA[Audio + MIDI clip dispatch<br/>arrangement + session live cells]
    E1 -->|yes| FT[Take comp region trigger<br/>region.startBeat in row window]
    E1 -->|yes| FE[Metronome trigger]
    F0 --> F3
    F1 --> F3
    FM --> F3
    FA --> F3
    FT --> F3
    FE --> F3
    F3[Build activeChannelIndices]
    E1 -->|no| F3
    F3 --> G[Per active channel:<br/>voice.process → scratchL/R/mono<br/>vDSP_vlint fast path / scalar Hermite]
    G -.->|optional| GS[RTVoiceScheduler<br/>parallel voice path]
    G --> H[Sidechain peak · PDC delay ·<br/>spatialPush → PHASE]
    GS --> H
    H --> I[vDSP_vsma into sumL/sumR ·<br/>aux bus accumulation per send]
    I --> J[Metronome tone sum]
    J --> D
    D -->|done| K[Per-bus AUv3 insert chains<br/>vsma processed bus into master]
    K --> L[masterVolume × 0.5]
    L --> M[Master EQ → Stereo Wide → Reverb]
    M --> N[Safety limiter or tanh soft-clip]
    N --> O[MasterMeter:<br/>LUFS · true-peak · phase correlation]
    O --> P[memcpy sumL/sumR → ioData]
```

`RenderBlockWrapper` (in `AudioHost.swift`) wraps `renderBlock` with per-channel AUv3 insert chains (4 per channel + 1 instrument slot), per-bus AUv3 insert chains (4 per bus), then the master internal-DSP chain (Linear-phase EQ → Stereo Wide → Reverb), then the safety limiter. Gates are: `state.isMasterEQEnabled` / `isStereoWideEnabled` / `isReverbEnabled` / `isMasterLimiterEnabled`.

## Snapshot lifecycle

Two parallel atomic snapshots ride the same pattern:

- **`SongSnapshot`** — events, instruments, order list, song length, envelope flags, optional `Arrangement`. Raw-pointer-heavy value type wrapped by `SnapshotBox` so `Unmanaged` retain / release works. `_snapshotPtr: Atomic<UInt>` holds the bitPattern of the current box.
- **`AutomationSnapshot`** — final class holding `[String: AutomationLane]`. Built by `Timeline.publishSnapshot` from `PlaybackState.automationLanes` (UI-side `BezierAutomationLane` values converted inline). `_automationPtr: Atomic<UInt>` is its sibling.

All three ring buffers — `deallocationQueue`, `automationDealloc`, `modDealloc` (each capacity 2048) — drain only on the MainActor via `processDeallocations`. The 2048-slot capacity absorbs realistic main-thread bursts (UI drag at 60 Hz between 30 Hz Timeline drains accumulates ~2 entries; project load is a handful) with multiple orders of magnitude of headroom.

```mermaid
sequenceDiagram
    participant UI as UI thread
    participant SongAtom as _snapshotPtr<br/>(Atomic&lt;UInt&gt;)
    participant AutoAtom as _automationPtr<br/>(Atomic&lt;UInt&gt;)
    participant ModAtom as _modPtr<br/>(Atomic&lt;UInt&gt;)
    participant SongQ as deallocationQueue
    participant AutoQ as automationDealloc
    participant ModQ as modDealloc
    participant Audio as Audio thread

    UI->>UI: PlaybackState changed
    UI->>UI: Build SongSnapshot (events + arrangement + sessionLive + takeLanes)
    UI->>UI: Build AutomationSnapshot · ModSnapshot
    UI->>SongAtom: exchange(new)
    SongAtom-->>UI: old
    UI->>SongQ: push(old)
    UI->>AutoAtom: exchange(new)
    AutoAtom-->>UI: old
    UI->>AutoQ: push(old)
    UI->>ModAtom: exchange(new)
    ModAtom-->>UI: old
    UI->>ModQ: push(old)

    Audio->>SongAtom: load(acquire)
    Audio->>AutoAtom: load(acquire)
    Audio->>ModAtom: load(acquire)
    Audio->>Audio: retain song · use · release
    Audio->>Audio: takeUnretainedValue auto / mod · iterate lanes / slots

    UI->>SongQ: processDeallocations
    UI->>AutoQ: processDeallocations
    UI->>ModQ: processDeallocations
```

## Memory ownership

- `UnifiedSampleBank` owns one giant PCM slab (256 MiB default). Samples have no per-region retain count; `SampleRegion.offset+length` indexes the slab.
- `RenderResources` owns all render-thread scratch buffers (per-channel delay, voices, mixing sums, envelope scratch, per-thread voice scratch pool for the concurrent offline render). Allocated once, lives for the life of `AudioEngine`.
- `EngineSharedState` is a plain C struct of `Int32` / `Float`. The only cross-thread state. All writes from UI must go through `Atomic<T>` wrappers in the `Synchronization` framework.

## MIDI routing

```mermaid
flowchart LR
    Device[CoreMIDI device] --> Port[MIDIInputPortCreateWithProtocol<br/>._2_0 UMP]
    Port --> Dispatch[MIDI2Manager.dispatchUMP]
    Dispatch -->|per-note bend/pressure| Ring[AtomicRingBuffer TrackerEvent]
    Ring --> Drain[AudioRenderNode drains<br/>on each render block]

    Voice[SynthVoice trigger/noteOff] --> MidiOut[AudioRenderNode.midiOut]
    MidiOut --> Host[AudioHost wires to AudioEngine.midiManager]
    Host --> Send[MIDI2Manager sendNoteOn / sendUMPNoteOn]
    Send --> Dest[CoreMIDI destination]
```

The MIDI clock (`0xF8`, 24 ppqn) is driven by a `DispatchSource.userInteractive` timer in `MIDI2Manager.startClock(bpm:)`, not by the audio thread.

## PHASE spatial path

`AudioRenderNode.spatialPush` is invoked for channels 0–31 on every buffer with a mono sum of the channel's output. `AudioHost` routes this to `SpatialManager.pushAudio(channel:buffer:frames:)`, which copies into a pre-allocated `AVAudioPCMBuffer` pool and calls `PHASEPushStreamNode.scheduleBuffer`. PHASE applies the spatial mix and writes back to the system output — this is a parallel path, not in-line with the render bus.

Positions are stored on `PlaybackState.channelPositions: [Int: SIMD3<Float>]` (metres in PHASE world space) and updated from the UI via `SpatialManager.updateVoicePosition(channel:x:y:z:)`. The PHASE engine runs in `.automatic` update mode on its own scheduler.

The spatial editor (`MetalSpatialView`) is a pure SwiftUI Canvas top-down view: listener glyph at center, draggable channel dots distributed around them at 2 m default radius (so first-launch users see populated content). Earlier Mesh-shader pipeline was abandoned — it required Apple GPU family 7+ (silently failed on base M1) and rendered as a black screen.

## Playback priority chain

Each row tick resolves dispatch in a strict priority order — matches the Ableton "session overrides arrangement" rule. `SongSnapshot` carries three optional handles:

- `sessionLive: SessionLiveSnapshot?` — RT-safe immutable cells captured at publish time from `SessionGrid.livePlayback` + `liveSinceBeat`. Pattern cells override the row; audio/MIDI cells loop with per-loop trigger.
- `arrangement: Arrangement?` — pattern clips override the order list; audio + MIDI clips dispatch additively in a separate per-channel pass.
- `takeLanes: [TakeLaneSnapshot]?` — comp regions trigger a one-shot voice from the take's cached `bankOffset` / `bankLength` whenever the playhead crosses `region.startBeat`.

```mermaid
flowchart LR
    Tick[Row tick · processTickSequencer] --> S1{Session live cell<br/>on channel?}
    S1 -->|pattern cell| OverlayRow[cell.sourceIndex × 64<br/>+ row in loop]
    S1 -->|none| S2{Arrangement<br/>active pattern<br/>clip?}
    S2 -->|active clip| ClipRow[clip.sourceIndex × 64<br/>+ rowInClip]
    S2 -->|no clip| GridRow[orderList currentOrder × 64<br/>+ currentEngineRow]

    OverlayRow --> Events[snap.events at row × kMaxChannels + ch]
    ClipRow    --> Events
    GridRow    --> Events
    Events     --> Voice[trigger SynthVoice]

    Tick --> AudioMIDI[Arrangement.audioClipsStarting / midiEvents<br/>per channel]
    AudioMIDI --> Voice
    Tick --> Session2[SessionLive .audio / .midi cells<br/>per loop boundary]
    Session2 --> Voice
    Tick --> Takes[TakeLane comp regions<br/>region.startBeat in row window]
    Takes --> Voice
```

Tracker convention: 4 rows = 1 beat, 64 rows = 1 pattern, 16 beats per pattern. Pattern clips wrap modulo 64 so long clips loop. Audio cells trigger every loop; MIDI cells dispatch beat-aligned `ClipMIDIEvent`s. Honors `track.muted` / `track.soloed` and `cell.muted`.

Modulation (`ModSnapshot.evaluateModulation`) and metronome triggering both run inside `processTickSequencer` — shared between the realtime `renderBlock` and the offline `renderOffline` so exports honor the click and modulation lands identically in both paths.

## Plugin hosting

```mermaid
flowchart TD
    Host[AudioHost] --> AU[AUv3 per-channel<br/>4 inserts + 1 instrument]
    Host --> CLAP[CLAP per-channel<br/>dlopen → clap_entry → factory]
    Host --> VST3[VST3 direct Steinberg SDK<br/>gated by SDK_AVAILABLE]
    Host --> BUS[Aux-bus inserts<br/>4 slots × 4 buses]
    Host --> MASTER[Master internal DSP<br/>Linear-phase EQ → StereoWide → Reverb]
    Host --> REG[pluginParamRegistry<br/>plugin.&lt;ch&gt;.&lt;slot&gt;.&lt;addr&gt; → AUParameter]

    AU --> Wrapper[RenderBlockWrapper]
    CLAP --> Wrapper
    VST3 --> Wrapper
    BUS --> Wrapper
    MASTER --> Wrapper
    Wrapper --> Sum[Master sum]
    Sum --> Limiter[Safety limiter or soft-clip]
    Limiter --> Meter[MasterMeter LUFS · TP · phase]
    AU -.parameterTree.-> REG
    REG -.UI rate setValue.-> Audio[Audio thread]
```

- **AUv3 inserts**: `AudioHost.loadPlugin(component:for:)` instantiates an `AUAudioUnit`, takes its `internalRenderBlock`, stores it in `RenderBlockWrapper.pluginBlocks[ch*4 + slot]`. Up to 4 inserts per channel + 1 instrument. The per-channel loop in `coreAudioRenderCallback` walks these in order. Every loaded plugin's `parameterTree.allParameters` is auto-registered into `pluginParamRegistry` under `plugin.<channel>.<slot>.<address>`.
- **Bus inserts**: Same pattern but on bus outputs — `busInsertBlocks[bus * 4 + slot]`. Bus buffers are wrapped in pre-allocated `AudioBufferList`s (mData points at `res.busL[b]` / `res.busR[b]` — stable for the lifetime of `RenderResources`). Registered under `plugin.bus.<bus>.<slot>.<address>`.
- **Master internal DSP**: `LinearPhaseEQ`, `StereoWidePlugin`, `ReverbPlugin` are `ToooTBaseEffect` subclasses kept alive on `AudioHost`. Their render blocks are gated by `state.isMasterEQEnabled` / `isStereoWideEnabled` / `isReverbEnabled` and run in that order on the master sum.
- **Mastering AUv3 effects**: `TruePeakLimiter`, `MultibandCompressor` are also `ToooTBaseEffect` subclasses available as channel/bus inserts.
- **CLAP**: `CLAPHostManager` enumerates `.clap` bundles; `CLAPPluginInstance` manages lifecycle (`init` → `activate` → `start_processing` → `process` → `stop_processing` → `deactivate` → `destroy`).
- **VST3**: `VST3Host` gates everything behind `TOOOT_VST3_SDK_AVAILABLE`. Without the SDK, `loadPluginAtPath:` fails, `sdkAvailable` returns `NO`, and `AudioHost.loadVST3Plugin` refuses to install the render block — guaranteeing a stub VST3 never silently replaces a working AUv3 instrument.

### Plugin parameter automation

```mermaid
flowchart LR
    State[PlaybackState.automationLanes<br/>BezierAutomationLane] --> TL[Timeline.syncEngineToUI<br/>30 Hz]
    TL --> Filter[Filter targets starting with plugin.]
    Filter --> Eval[lane.evaluate at beat<br/>scaled to AUParameter min..max]
    Eval --> Set[AUParameter.setValue<br/>thread-safe]
    Set --> Plug[Hosted AUv3 plugin]
```

Native engine targets (`master.volume` / `tempo.bpm` / `ch.N.{volume,pan,send.B}` / `bus.B.volume`) are evaluated on the audio thread by `AudioRenderNode.applyAutomation` at every row boundary. Plugin parameters live at UI rate because `AUParameter.setValue` is thread-safe and walking a Swift `Dictionary` on the audio thread isn't.

## File format

`.mad` is a chunked little-endian file:

| Offset | Size | Content |
|---|---|---|
| 0 | 4 | `MADK` / `MADG` / `Tooo` signature |
| 4 | 32 | Song title (ASCII, zero-padded) |
| 296 | 1 | `numPatterns` |
| 297 | 1 | `numChannels` |
| 299 | 1 | `numInstruments` |
| 302 | 999 | Order list (UInt8 per position) |
| 1301 | `numPat * 64 * numChn * 5` | Pattern cells (note, inst, vol, effect, param) |
| after patterns | `numInstruments * 232` | Instrument headers |
| after headers | variable | Int16 PCM sample data |
| after samples | optional | `TOOO` chunk: `[4b tag][4b LE len][JSON merged blob]` |

The `TOOO` chunk merges everything that doesn't fit into the linear pattern + sample layout:

| Key | Producer | Contents |
|---|---|---|
| plugin states | `AudioHost.getPluginStates` | Per-AUv3 / VST3 / CLAP fullState as base64 |
| `arrangement` | `Arrangement.exportAsPluginStateData` | Tracks, clips (start/duration/fade/gain/source), bpm, time-sig, loop |
| `sessionGrid` | `SessionGrid.exportAsPluginStateData` | Cells with clip references |
| `automation` | `AutomationBank.exportAsPluginStateData` | Lanes by targetID |
| `scenes` | `SceneBank.exportAsPluginStateData` | Mixer state snapshots |
| `timingMap` | `TimingMap.exportAsPluginStateData` | Markers + time-signature changes |
| ccLanes (MIDI CC) | `PlaybackState.ccLanes` merge | Per-pattern/channel/CC value maps |

Instrument header (232 bytes): 32-byte name, sample length (LE 32-bit), loop start/length, finetune nibble at byte 24 (MOD-compatible) and byte 44 (MAD-extended, two's complement), stereo flag, loop type.

## Invariants (never violate)

See `memory/lessons_learned.md` for L21–L35. Short version: UI never writes BPM during playback; playhead reads `sharedState.playheadPosition` only; oscillating effects never mutate base properties; `masterVol = 0.5` in both render paths; `vDSP_vlint` OOB guard = `(N-1)/F`; shared `processTickSequencer` for realtime + offline; waveform correlation ≥ 0.99 is the test-pass bar (not mere non-silence).
