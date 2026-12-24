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

Three parallel atomic snapshots ride the same pattern:

- **`SongSnapshot`** — events, instruments, order list, song length, envelope flags, optional `Arrangement`. Raw-pointer-heavy value type wrapped by `SnapshotBox`. `_snapshotPtr: Atomic<UInt>` holds the bitPattern of the current box.
- **`AutomationSnapshot`** — final class holding `[String: AutomationLane]`. Built by `Timeline.publishSnapshot` from `PlaybackState.automationLanes`; the publisher pre-compiles it into a `CompiledAutomationSnapshot` (allocation-free lane entries) before publishing. `_automationPtr: Atomic<UInt>` is its sibling.
- **`ModSnapshot`** — the modulation graph. Published by `swapModSnapshot`, read on the render thread the same no-retain way as automation; `_modPtr: Atomic<UInt>`.

The render thread reads all three WITHOUT a retain (`takeUnretainedValue`). Their cross-thread lifetime is not retain-counted — it is grace-guaranteed by the audio epoch `_audioEpoch` (`Atomic<UInt64>`):

- Render block ENTER: `_audioEpoch.add(1)` — strictly before the block's first snapshot load, so any block holding a retired snapshot has already published its (odd) epoch before a swap can read one.
- Render block EXIT (`defer`): `_audioEpoch.add(1, .releasing)` — every snapshot use in the block happened-before this store.
- Publisher (swap thread): exchange the atomic pointer, THEN load the epoch and stamp the retired snapshot with it (`SnapshotGraceEntry { raw, epoch, tries, isRawSlab }`, pushed onto the SPSC `snapshotDealloc` grace queue, capacity 2048). On overflow the retired snapshot deliberately leaks — it is never freed while possibly in use.
- MainActor drain (`processDeallocations`): release when the stamp is even (audio was between blocks at swap time) or the epoch has advanced past the stamp (`epochNow >= entry.epoch &+ 1` — the in-flight block ended). Unsatisfied entries re-queue with `tries` advanced, all aging in parallel; `kGraceMaxDrainPasses` (240, ~8 s at the 30 Hz Timeline drain cadence) bounds each entry's wait even if the audio thread hangs.

The legacy `deallocationQueue` (capacity 2048) survives only for ungraced raw-pointer frees (`queueRawDeallocation`) of pointers provably unreachable from the render thread. Event slabs the audio thread can still reach through a retired `SongSnapshot` go through `queueRawDeallocationGraced`: the caller (e.g. `TrackerUI.newDocument`) publishes the NEW snapshot first, then queues the old slab on the same thread, so the epoch stamp — read after that swap in program order — defers the `deallocate()` until the in-flight block's closing epoch store. The ungraced path freed on the next drain pass regardless of the epoch, a one-block use-after-free window on every project load.

Offline renders (export on a worker thread) run for minutes and outlive any grace window, so they take a real retain via a VALIDATED load→retain→re-load protocol (`retainedAutomationSnapshot` / `retainedModSnapshot`): a plain load→retain can race a swap + grace-release and retain freed memory, because the offline thread does not participate in the epoch. On a re-load mismatch the retain is undone and retried (up to `kRetainedSnapshotLoadAttempts` = 8); after the budget the offline pass proceeds WITHOUT the snapshot (nil = "no lanes"), degrading the export instead of risking a use-after-free.

`AudioHost.suspendLiveRenderForExport` complements the epoch for the IO proc: it raises the render wrapper's suspend gate (renders silence), stops the output unit, and the caller waits a 50 ms drain window so any in-flight IO-proc invocation returns before the offline pass takes over `RenderResources`; the returned closure (installed with `defer`) lowers the gate and restarts the unit only if it was running.

```mermaid
sequenceDiagram
    participant UI as UI thread
    participant SongAtom as _snapshotPtr<br/>(Atomic&lt;UInt&gt;)
    participant AutoAtom as _automationPtr<br/>(Atomic&lt;UInt&gt;)
    participant ModAtom as _modPtr<br/>(Atomic&lt;UInt&gt;)
    participant Grace as snapshotDealloc<br/>(SPSC grace queue)
    participant Audio as Audio thread

    Audio->>Audio: enter block · _audioEpoch.add(1) → odd
    Audio->>SongAtom: load(acquire) · takeUnretainedValue
    Audio->>AutoAtom: load(acquire) · takeUnretainedValue
    Audio->>ModAtom: load(acquire) · takeUnretainedValue
    Audio->>Audio: use snapshots (no retain)
    Audio->>Audio: exit block · defer _audioEpoch.add(1, .releasing) → even

    UI->>UI: PlaybackState changed
    UI->>UI: Build Song/Automation/Mod snapshots
    UI->>SongAtom: exchange(new)
    SongAtom-->>UI: old
    UI->>Grace: push(old · epoch read AFTER exchange)
    UI->>AutoAtom: exchange(new)
    UI->>Grace: push(old compiled · epoch)
    UI->>ModAtom: exchange(new)
    UI->>Grace: push(old · epoch)

    UI->>Grace: processDeallocations (MainActor)
    Note over Grace,Audio: release when stamp is even<br/>or epochNow >= epoch &+ 1<br/>else re-queue · tries + 1<br/>bound: 240 passes ≈ 8 s
```

## Memory ownership

- `UnifiedSampleBank` owns one giant PCM slab (256 MiB default). Samples have no per-region retain count; `SampleRegion.offset+length` indexes the slab.
- `RenderResources` owns all render-thread scratch buffers (per-channel delay, voices, mixing sums, envelope scratch, per-thread voice scratch pool for the concurrent offline render). Allocated once, lives for the life of `AudioEngine`.
- `EngineSharedState` is a plain C struct of `Int32` / `Float`. The only cross-thread state. All writes from UI must go through `Atomic<T>` wrappers in the `Synchronization` framework.

## MIDI file import

`TrackerUI` sends `.mid` and `.midi` files to `ToooT_IO/MIDIFileImporter.swift`.
The importer fills the active sample bank and returns a `MADDocument` with
patterns and an order list. The caller owns the event buffer. The UI clears
the document URL so the first save prompts for a project destination.

- `BeatClock` maps ticks to elapsed time at a single song tempo. `Grid.best`
  starts at four rows per beat and considers eight or twelve if they improve
  note placement and the song still fits in 100 patterns of 64 rows.
- Each part reserves consecutive tracker channels. Overlapping notes use
  separate channels. A new note at the previous note’s end replaces the
  explicit note-off on that row.
- `Result.noteCount` counts placed notes. `Result.droppedNotes` counts starts
  outside the grid or without a free channel. The UI reports both on import
  when notes were dropped.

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

## Per-window command routing

App-menu and app-scope command-palette actions act on ONE document window.
`ProjectToooTApp.postToActiveDocument(_:userInfo:)` resolves the target
through `WindowDocumentRegistry.keyWindowInstanceID()` — key window first,
then the key sheet's parent (the ⌘K palette keeps key status on its own
window), then the main window — and posts with `object` = that window's
`AudioHost.instanceID`. With no registered document window the post keeps
`object: nil`, the legacy global broadcast every window answers. Payloads
ride in `userInfo` ("url", "pluginType", "helpTopic", the Neural AI menu's
"mode") so `object` stays free for the routing token.

Document windows register themselves through `WindowInstanceRegistrar`
(TrackerUI.swift), a zero-size `NSViewRepresentable` planted in
`TrackerAppView`'s root whose NSView hands the window to
`WindowDocumentRegistry.register` in `viewDidMoveToWindow`; the registry
drops the entry on `NSWindow.willCloseNotification`. Receivers gate with
`TrackerUI.routedToThisWindow`: a `UUID` object must match the window's own
`host?.instanceID`, while a nil-object post is accepted by every window.
In-window posters that already know their instance (JIT shell commands,
welcome-screen buttons, the palette's restore-autosave) post with their own
window's instanceID directly.

## Hosted-instrument MIDI handoff (D-35)

CoreMIDI invokes the hosted-instrument input callback on its own thread.
`AudioHost.hostedMIDIReceiveBlock(ring:)` builds the callback in a
`nonisolated` context so it can enqueue events without inheriting the host’s
main-actor isolation. Moving the closure inline into the installer can trigger
a Swift runtime trap on first input. `HostedMIDIReceiveTests` exercises this
callback off the main thread.

An AUv3 instrument slot replaces the engine's internal voice for its
channel end to end:

- **Mask** — `AudioHost.publishInstrumentSlot(ch:block:kind:)` writes
  `renderResources.hostedInstrumentChannels[ch] = 1` exactly when the slot
  kind is `.musicDevice`; any other kind, and an emptied slot, restore the
  internal voice. The (block, kind) pair publishes as one immutable
  `InstrumentSlotTable` swapped through a single atomic pointer word
  (generations pinned append-only), so the IO thread can never pair an old
  block with a new kind.
- **Ring** — on a hosted channel the tick sequencer skips the voice
  trigger and pushes `HostedMIDIEvent(status: 0x90|(ch & 0x0F), d1: note
  derived from value1's A440 frequency, d2: velocity·127, sampleOffset: the
  tick's offset within the current output block)` into
  `AudioRenderNode.hostedMIDI` (SPSC, capacity 1024, silent drop when
  full); the note is remembered in `res.hostedNoteIds[ch]` so the note-off
  releases the HOSTED note (`0x80|(ch & 0x0F)` with that id — tracker
  note-off rows usually carry no note byte — then the slot zeroes). Live
  physical-MIDI events arriving through the engine's event ring on a
  hosted channel route to the same ring instead of triggering internal
  voices.
- **Drain** — `AudioHost` binds `wrapper.engineHostedMIDI = node.hostedMIDI`
  once at setup, before the output unit starts. The CoreMIDI mirror client
  (its own client + MIDI 1.0 input port) stages live MIDI into
  `wrapper.hostedMidiRing` at offset 0 — its delivery thread has no
  sub-block clock. Each block the IO thread, the single consumer, drains
  BOTH rings into the pre-allocated `midiEventPool` (256 entries), clamps
  `sampleOffset` into the block, stable-sorts the chain by event time, and
  hands it to every hosted instrument block as `renderEvents`. Events past
  the pool capacity drop for that block (same overflow policy as the
  engine's event ring).
- **Offline fallback** — the offline render paths call
  `processTickSequencer` with `hostedRing: nil`: hosted channels stage no
  events and trigger no internal voice, so a hosted AUv3 instrument is
  silent in offline bounces (exports run outside the host wrapper that
  owns the hosted render blocks; engine-internal voices render normally).

## Mute/solo matrix (V27-0)

`AudioRenderNode.publishMuteSolo(mutes:solos:)` runs on the UI thread
whenever a channel's mute or solo changes and folds the per-channel arrays
into `EngineSharedState.channelMuteMask` / `channelSoloMask` /
`anyChannelSolo` (plain aligned stores — the same benign-race class as the
other single-writer shared-state fields). Every render path — realtime
serial, RTVoiceScheduler parallel reduce, and offline — reads
`state.isChannelAudible(ch)` at the MIX stage, after the channel volume is
read, and zeroes the mix gain when false. Gating at the mix stage means an
automation lane cannot resurrect a muted channel within one row, while the
voice itself keeps processing so un-muting resumes mid-note.

Semantics: `mutes[ch] != 0` silences channel ch; when any channel is
soloed (`anyChannelSolo != 0`) ONLY soloed channels sound, regardless of
their mute bits. Offline exports build a fresh `EngineSharedState` whose
masks are zero (zero mask = everything audible), so bounces ignore the
live matrix and render what a frozen export should.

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
| 4 | 32 | Song title (UTF-8 zero-padded in versions ≥ 2; ASCII in 0/1) |
| 36 | 256 | Reserved padding (byte 290 = order-count high 8 bits in version-2 files; byte 291 = channel-count high 8 bits in version-3 files) |
| 292 | 1 | `numPatterns` |
| 293 | 1 | `numChannels` low 8 bits (high 8 bits ride byte 291 in version-3 files) |
| 294 | 1 | `formatVersion` (0/1 = legacy, 2/3/4 = current feature levels) |
| 295 | 1 | `numInstruments` |
| 296 | 1 | Order-list count, low 8 bits (version 2; zero in legacy files, which derive the count as last-nonzero-entry + 1) |
| 297 | 999 | Order list (UInt8 per position) |
| 1296 (`0x510`) | `numPat * 64 * numChn * 5` | Pattern cells (note, inst, vol, effect, param) |
| after patterns | `numInstruments * 232` | Instrument headers |
| after headers | variable | Int16 PCM sample data |
| after samples | optional | `TOOO` chunk: `[4b tag][4b LE len][JSON merged blob]` |

Version-4 adds the natural sample rate (Float32 LE) in instrument-header
bytes 48..51. The full per-version feature list and byte-level contracts are
normative in `docs/MAD_FORMAT.md`; the version-3 decisions worth knowing at
architecture level:

- **Fine pitch (`0xF0`)** — a note cell whose effect command is `0xF0`
  carries sub-semitone cents (Int8, −127…+127) in the parameter byte,
  applied as `2^(cents/1200)` on load. The marker needs its own command
  byte (command `0x00` with a nonzero parameter is a real arpeggio), so a
  note that also carries a real effect quantizes to the semitone, and
  frequencies outside note bytes `1..127` clamp and lose the marker.
- **UTF-8 titles and instrument names** — version ≥ 2 stores them as UTF-8,
  truncated on a Character boundary; legacy ASCII reads unchanged.
- **Strict vs partial load** — the pattern-data and instrument-header
  sections are structural: a section cut short by EOF throws
  `MADParseError.malformed`. Sample PCM clamps to EOF (a cut tail truncates
  that sample) and a missing `TOOO` trailer simply means no plugin states.
  The trailer decodes per key, so one malformed entry drops alone.
- **Channel-cap semantics** — version 3 stores the 256-channel count as a
  16-bit LE value across bytes 293 (low) + 291 (high); readers reject a
  count outside `1…256`. Order-list entries clamp to `0...99` at parse (the
  event slab and row map hold 100 patterns) and the pattern count is capped
  at 100 on both write and read.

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

Instrument header (232 bytes): 32-byte name, sample length (LE 32-bit), loop start/length, finetune nibble at byte 44 only (MAD-extended, two's complement — MAD has no MOD-style byte-24 duplicate; that offset sits inside the name field and truncated names), stereo flag, loop type, natural sample rate in bytes 48..51 (version 4).

## Invariants (never violate)

See `memory/lessons_learned.md` for L21–L35. Short version: UI never writes BPM during playback; playhead reads `sharedState.playheadPosition` only; oscillating effects never mutate base properties; `masterVol = 0.5` in both render paths; `vDSP_vlint` OOB guard = `(N-1)/F`; shared `processTickSequencer` for realtime + offline; waveform correlation ≥ 0.99 is the test-pass bar (not mere non-silence).
