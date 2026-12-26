# ToooT Architecture

## Module graph

Arrows point from a target to its direct dependency in [Package.swift](../Package.swift). The C and Objective-C++ targets isolate native plugin ABIs from the Swift app.

```mermaid
flowchart TD
    App[ProjectToooTApp] --> UI[ToooT_UI]
    UI --> IO[ToooT_IO]
    UI --> Core[ToooT_Core]
    UI --> Plugins[ToooT_Plugins]
    UI --> CLAP[ToooT_CLAP]
    IO --> Core
    Plugins --> Core
    Plugins --> VST[ToooT_VST3]
    CLAP --> C[ToooT_CLAP_C]
```

| Entry point | Responsibility |
|---|---|
| [ProjectToooTApp](../Sources/ProjectToooTApp/ProjectToooTApp.swift) | Windows, menus, commands and document routing |
| [TrackerWorkspace](../Sources/ToooT_UI/TrackerWorkspace.swift) and [TrackerUI](../Sources/ToooT_UI/TrackerUI.swift) | Tabs, arrangement and session toggles, file loading and tool actions |
| [PlaybackState](../Sources/ToooT_UI/PlaybackState.swift) and [Timeline](../Sources/ToooT_UI/Timeline.swift) | Per-document edits, undo, transport, snapshot publication, polling and save data |
| [AudioRenderNode](../Sources/ToooT_Core/AudioRenderNode.swift) | Sequencer, voice scheduling, mixing and offline rendering |
| [AudioHost](../Sources/ToooT_UI/AudioHost.swift) | CoreAudio callback, plugins, recording, export and autosave |
| [ToooT_IO](../Sources/ToooT_IO) | File codecs, MIDI, spatial output, interchange and collaboration primitives |
| [ToooT_Plugins](../Sources/ToooT_Plugins) | DSP, mastering, AU discovery and offline analysis and model tools |

`UATRunner` exercises the integrated app modules. `FuzzRunner` and `StressRunner` depend on Core and IO. `ToooT_CoreTests` also imports UI and Plugins. See [verification](VERIFICATION.md).

## Thread model

The main actor owns editor state. `Timeline.publishSnapshot` publishes song data, automation and modulation separately. Transport setters and mixer controls also update shared state. The UI polls at about 30 Hz, drains retired objects and applies plugin parameter changes. CoreMIDI delivers callbacks on its own thread. The audio callback uses preallocated buffers and bounded queues. Long exports suspend live output before reusing render resources.

## Render pipeline

```mermaid
flowchart TD
    Input["Enter epoch, load snapshots and drain MIDI"] --> Tick["Advance tick"]
    Tick --> Row{"New row?"}
    Row -->|yes| Dispatch["Apply automation, modulation and row events"]
    Row -->|no| Mix["Render voices and sends"]
    Dispatch --> Mix
    Mix -->|more frames| Tick
    Mix -->|block complete| Dry["Return dry mix and exit epoch"]
    Dry --> Host["Hosted slots and bus returns"]
    Host --> DSP["Master effects and device output"]
```

`processTickSequencer` is shared by live and offline rendering. `RTVoiceScheduler` is an optional live voice path. The offline engine sums returns before master scaling. The live engine leaves the buses for `coreAudioRenderCallback` in the wrapper. The [plugin signal path](PLUGINS.md#live-and-offline-routing) shows the gain, delay and hosted processing boundaries.

```mermaid
flowchart TD
    Gate["Suspend live output"]
    Gate --> State["Prepare offline transport and reset tick phase"]
    State --> Full["Full mix, concurrent"]
    State --> One["Stem or freeze, serial"]
    Full -->|raw| Write["Write WAV"]
    Full --> Master["Measure, normalize and dither if requested"]
    Master --> Write
    One --> Target["Channel WAV or sample bank"]
    Write --> Resume["Restore live output"]
    Target --> Resume
```

The full mix starts with empty mute and solo masks and copies the metronome and limiter flags. The per-channel passes use a solo mask. The host wrapper's music devices and effects do not run in these passes.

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

`AudioHost.suspendLiveRenderForExport` complements the epoch for the IO proc: it raises the render wrapper's suspend gate (renders silence), stops the output unit, and the caller waits a drain window of two maximum audio slices plus 20 ms so any in-flight IO-proc invocation returns before the offline pass takes over `RenderResources`; the returned closure (installed with `defer`) lowers the gate and restarts the unit only if it was running.

```mermaid
sequenceDiagram
    participant UI as Publisher
    participant P as Snapshot pointers
    participant A as Audio block
    participant Q as Retired objects
    A->>A: Enter odd epoch
    A->>P: Borrow current snapshots
    UI->>P: Exchange one pointer
    P-->>UI: Previous pointer
    UI->>Q: Queue with epoch read after exchange
    UI->>Q: Defer while that block is active
    A->>A: Finish reads and exit to even epoch
    UI->>Q: Drain eligible entries
```

The diagram shows a swap during a block. The drain also releases an entry at its retry limit. Keep the callback bounded and test the stalled-reader case when changing this protocol.

## Memory ownership

- `UnifiedSampleBank` owns a PCM slab (32 million Float samples by default, split between parser and dynamic storage). Samples have no per-region retain count; `SampleRegion.offset+length` indexes the slab.
- `RenderResources` owns all render-thread scratch buffers (per-channel delay, voices, mixing sums, envelope scratch, per-thread voice scratch pool for the concurrent offline render). Allocated once, lives for the life of `AudioEngine`.
- `EngineSharedState` carries transport fields, flags, meter readings and audibility masks. Snapshot pointers and event queues have separate lifetime and synchronization rules.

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
flowchart TD
    Input["CoreMIDI sources"] --> Port["MIDI2Manager UMP dispatch"]
    Port --> Events["Engine event ring"]
    Events --> Route["Channel routing"]
    Sequencer["Pattern and clip events"] --> Route
    Route --> Internal["Internal voices"]
    Route --> Tagged["Hosted ring with channel and offset"]
    Input --> Mirror["Hosted MIDI mirror at offset zero"]
    Tagged --> Pool["Sort and group by device channel"]
    Mirror --> Pool
    Pool --> AU["AUv3 music devices"]
    Internal --> Out["MIDI output callback when connected"]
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
  both rings into a shared 256-entry pool. Engine events retain their
  tracker channel. Mirror events are copied once per music-device channel.
  The wrapper clamps offsets, sorts by time and links a separate list for
  each channel in `hostedMidiHeads`. Each device receives its own chain.
  Excess events drop. A single remembered note ID per channel limits
  overlapping notes. See [known limitations](KNOWN-ISSUES.md).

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
masks are zero (zero mask = everything audible), so the full mix ignores live masks. Freeze and stems set a per-pass solo mask.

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
flowchart TD
    Tick["Row boundary"] --> Session{"Live pattern on channel?"}
    Session -->|yes| Cell["Looped cell row"]
    Session -->|no| Track{"Active arrangement pattern?"}
    Track -->|yes| Clip["Row within clip"]
    Track -->|no| Order["Order list and current row"]
    Cell --> Read["Read channel event"]
    Clip --> Read
    Order --> Read
    Read --> Dispatch["Dispatch to channel"]
    Tick --> Extra["Audio and MIDI clip events"]
    Tick --> Takes["Comp region starts"]
    Extra --> Dispatch
    Takes --> Dispatch
```

`TrackerWorkspace` swaps the tab content for `ArrangementView` or `SessionGridView`. Session state is retained in `PlaybackState.sessionGrid`. `Timeline` advances pending launches and publishes live cells. The arrangement editor stores its own layout under `pluginStates["arrangement"]`. The engine and DAW-Project exporter read `PlaybackState.arrangement`, which the MIDI generation path sets separately. Saving layout data alone does not synchronize these properties.

## Plugin hosting

`AudioHost` publishes music-device and in-place processor slots to `RenderBlockWrapper`. Bus inserts run on the live return buffers. Channel effect slots can load but remain bypassed. See [slot activation, latency and persistence](PLUGINS.md).

### Plugin parameter automation

```mermaid
flowchart LR
    Lanes["Automation lanes"] --> UI["Timeline UI poll"]
    UI --> Match["Resolve plugin target"]
    Match --> Value["Evaluate and scale to parameter range"]
    Value --> AU["AUParameter.setValue"]
```

Native engine targets (`master.volume` / `tempo.bpm` / `ch.N.{volume,pan,send.B}` / `bus.B.volume`) are evaluated on the audio thread by `AudioRenderNode.applyAutomation` at every row boundary. Plugin parameters live at UI rate because `AUParameter.setValue` is thread-safe and walking a Swift `Dictionary` on the audio thread isn't.

## Tools and project data

```mermaid
flowchart TD
    MIDI["Generate MIDI with MIDITransformer"] --> Track["New 16-beat MIDI track"]
    Track --> Active["PlaybackState.arrangement"]
    Active --> Snapshot["Next song snapshot"]
    Active --> Export["DAW-Project XML"]
    Layout["Arrangement editor"] --> Bag["Staged layout in pluginStates"]
    Bag --> File["Next MAD save"]
    Audio["Selected audio file"] --> Demucs["Stem Separator with Demucs"]
    Demucs --> Stems["Separated audio files"]
    Menu["Masking menu"] --> Empty["Empty channel list"]
    Empty --> Status["No channels to compare"]
```

[TrackerUI](../Sources/ToooT_UI/TrackerUI.swift) coordinates these actions. `MaskingAnalyzer` accepts separate PCM buffers and ranks pairs by band energy. Its menu action currently calls `analyze(channels: [])`. Exporting stems does not populate that argument. [Model requirements](FEATURE_ROADMAP.md#tools-with-prerequisites) cover the two model-backed actions.

`DAWProjectExporter.write` creates `project.xml` and `metadata.xml`. An audio clip carries a source offset and length, a pattern clip carries an index and MIDI note events become duration-bearing notes. Check references and media separately. The writer does not package a project archive.

`CollabSession` implements networking primitives independently of the file writer. Bonjour discovery, structural messages and parameter packets are separate from merging concurrent document edits. The default package has no shared-document dependency.

## File format

The [MAD format reference](MAD_FORMAT.md) owns the byte layout and version gates. The following diagram shows who supplies each part of a save.

```mermaid
flowchart TD
    Host["Live AU state and slot manifest"] --> Bag["Timeline.buildStateBag"]
    Views["Editor payloads and retained keys"] --> Bag
    State["Scenes, automation and CC lanes"] --> Bag
    Bag --> Write["MADWriter"]
    Project["Title, orders, events, instruments and transport"] --> Write
    Write --> Disk["MAD v4 on disk"]
    Disk --> Parse["MADParser"]
    Parse --> Load["TrackerUI installs song and resets transport"]
    Parse --> Restore["AudioHost restores plugin slots"]
```

Live host data wins collisions with retained keys. The scene bank and nonempty automation and CC lanes contribute their current data. The loader clears edit history and the old instrument bank, installs the order list, applies available tempo fields, resets the playhead and publishes the replacement snapshot before retiring the old event slab. A decoded trailer entry can survive another save without appearing in the corresponding editor. Test both layers.
