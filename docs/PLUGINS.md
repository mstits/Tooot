# Plugin hosting in ToooT

ToooT supports four plugin surfaces on macOS, ranked by completeness and licensing fit:

| Surface | Status | License | Module |
|---|---|---|---|
| AUv3 (effects + instruments) | ✅ Full — per-channel insert chains, 4 inserts + 1 instrument per channel, state + slot-manifest save/load, live MIDI to instruments | Apple system API | `ToooT_Plugins` + `ToooT_UI/AudioHost.swift` |
| Bundled vDSP effects (StereoWide, Reverb) | ✅ Full — always available as global inserts | MIT | `ToooT_Plugins` |
| CLAP (CLever Audio Plugin) | ✅ Discovery + load + realtime process wired end-to-end | BSD-3-Clause (MIT-compatible) | `ToooT_CLAP` + `ToooT_CLAP_C` |
| VST3 via direct Steinberg SDK | ⚠ Stubbed (SDK not vendored) — discovery works, load fails with a clear error | Proprietary (free to registered VST devs) | `ToooT_VST3` |

JUCE has been removed entirely — its GPL/commercial dual-license is incompatible with ToooT's MIT core, and we don't need JUCE's cross-platform abstractions on macOS-native code.

## Plugin signal path

```mermaid
flowchart LR
    Engine[AudioRenderNode<br/>produces scratchL/R<br/>per channel] --> ChIns[Per-channel inserts<br/>4 AUv3 slots + 1 instrument slot]
    ChIns --> Master[Master bus accumulator]
    ChIns -->|optional send| Bus[Aux bus L/R]
    Bus --> BusIns[Per-bus inserts<br/>4 AUv3 slots per bus]
    BusIns --> Master
    Master --> GlobalIns[Global inserts<br/>StereoWide → Reverb]
    GlobalIns --> Limiter[Master limiter<br/>+ LUFS metering]
    Limiter --> Output[ioData buffer]
```

The same `AUInternalRenderBlock` interface covers AUv3 natives, the CLAP shim (wrapped as an AU block), and the VST3 bridge (when SDK is vendored). All paths are byte-compatible — swap plugins between channels without hitting new code paths.

## AUv3

### Discovery

`AUv3HostManager.discoverPlugins()` wraps `AVAudioUnitComponentManager` and returns effects + instruments in a single list. The Pro Browser UI in `PluginDialogs.swift` filters by type and manufacturer.

### Loading

```swift
try await audioHost.loadPlugin(component: componentDesc, for: channelIndex)
```

This instantiates the plugin, allocates its render resources, and installs its `internalRenderBlock` into `RenderBlockWrapper` — either into the channel's instrument slot (when `componentType == kAudioUnitType_MusicDevice`) or into the next free insert slot (0..3).

### State persistence

`AudioHost.getPluginStates()` walks all loaded plugins and serializes `fullStateForDocument` as an XML plist, base64-encoded. `MADWriter` embeds this in the `TOOO` chunk. On load, `AudioHost.setPluginStates(_:)` restores state after `loadPlugin` has instantiated the unit.

#### Slot manifest (`"pluginManifest"` TOOO key)

Parameter state alone is dead data on a cold start: nothing has instantiated the AUs when `setPluginStates` runs, so the state has nothing to attach to. Every save therefore also carries a **slot manifest** under the reserved `"pluginManifest"` key of the same `[String: String]` TOOO mapping (base64 of a JSON array — the parser hands every non-`transport` key back as opaque `Data`, so no format change was needed). Each entry re-creates one slot:

```json
{
  "id": "<slot key as loaded, e.g. \"3_inst\" / \"3_2\" / \"bus0_1\">",
  "channel": 3,
  "kind": "auv3Effect" | "auv3Instrument" | "auv3Bus" | "vst3" | "clap",
  "componentType": 1634758804,          // AudioComponentDescription (AUv3 kinds)
  "componentSubType": 1397496166,
  "componentManufacturer": 1296653380,
  "vst3Path": "/Library/.../Foo.vst3",  // VST3 kind (reserved; not emitted yet)
  "clapBundlePath": "/Library/.../Foo.clap",
  "clapPluginID": "com.vendor.foo"
}
```

On load, `setPluginStates` applies saved state by id to any slot already loaded this session (fast path), then re-instantiates every manifest slot the session does NOT yet hold — AUv3 via `loadPlugin` / `loadBusPlugin`, CLAP via `loadCLAPPlugin` — and applies the saved state to the freshly created unit. VST3 slots are currently not manifested (`VST3Host` records no loaded path and the SDK gate makes loads fail anyway). The master AUv3s (StereoWide, ProReverb) are never manifested — `setup()` recreates them.

Because the manifest rides the state bag, the load path (`TrackerUI.loadSong`) strips `"pluginManifest"` out of `doc.pluginStates` before storing it in `playbackState.pluginStates` — otherwise the next save's state-bag merge (`Timeline.buildStateBag`: `state.pluginStates` wins over fresh host states) would resurrect the file's stale manifest.

### Live MIDI for hosted instruments

Hosted AUv3 instruments receive live MIDI through a dedicated mirror input port (see `AudioHost.installHostedInstrumentMIDIMirror`). The engine's `eventBuffer` is a single-consumer ring owned by the render thread, so the host taps the same hardware sources with a second CoreMIDI port (MIDI 1.0 protocol — delivery arrives as legacy-message UMPs) and stages raw note-on / note-off / CC bytes into a lock-free ring. Once per render block the CoreAudio wrapper drains that ring into a pre-allocated `AURenderEvent` pool, links it into a chain, and passes it as the `renderEvents` argument of every instrument's internal render block (all events carry the block's first sample time, i.e. "fire at the top of this block"; capacity 256, drop-on-full).

Hosted instruments are routed as channel sources: their output is summed through the owning channel's fader volume (which includes mute), its linear pan (`gainL = vol·(1-pan)`, `gainR = vol·pan` — the engine voice convention), and its aux sends, instead of being summed at unity straight into the master.

**Still engine-side (pending `ToooT_Core` contract):** sequencer-driven notes for hosted instruments require the per-channel pre-sum hook (`ChannelInsertSnapshot` + `AudioRenderNode.swapChannelInserts(_:)`) so the engine can hand the slot's events to the hosted instrument instead of its internal voice, per row, with sample offsets. Until that lands, hosted instruments play live MIDI only; pattern rows still drive the internal voices.

### Bus return mastering parity

The realtime wrapper sums aux-bus returns into the master through the same master stage the offline render applies: bus return gain is scaled by `masterVolume × 0.5` (the engine's channel-sum factor — bus returns used to bypass masterVolume entirely), and when the master limiter is disabled the wrapper applies the same tanh soft-clip to the bus returns that the offline path applies to the combined sum. The residual difference (offline clips the combined sum once, live clips the channel sum and the bus returns separately) is inherent to the wrapper running post-sum and disappears with the engine-side pre-sum hook above.

### CLAP host surface (pending work in `ToooT_CLAP`)

The current CLAP shim passes audio but answers almost nothing a real plugin asks: `get_extension` returns nil, input events are empty, output events are rejected, `transport` is nil, and `steady_time` is a constant 0 — so plugins like Surge XT degrade to silent passthrough. The completion order (all inside `CLAPPluginInstance` + `clap_min.h`):

1. **thread-check first** — `clap_host_thread_check` (`is_main_thread` / `is_audio_thread`); every other extension's callbacks can arrive on any thread.
2. **MIDI input event queue** — fixed-capacity SPSC staging (pre-allocated event slots, ~512) written by the host from MIDI input / tracker rows; `clap_input_events_t.size/get` read from it at `process()` time, sorted by `header.time`, `CLAP_EVENT_IS_LIVE` for hardware MIDI. Note events are converted from `TrackerEvent` the same way the engine does (frequency → note number, `value2·127` velocity).
3. **Transport** — `clap_event_transport` built from `EngineSharedState`: `tempo` (+`TEMPO_VALID`), `IS_PLAYING` from `isPlaying`, beat position from the project playhead, `HAS_TIMELINE` only when an arrangement exists, 4/4 time signature until the shared state grows a signature field.
4. **Steady time** — a monotonic `UInt64` counter owned by the CLAP instance's RT path (derived from the engine's `samplesProcessed`), replacing the constant 0.
5. **Parameters** — `clap_plugin_params` / `clap_host_params`: one queued-change path for UI, automation lanes and the mod DAG (`queueParamChange(paramID:value:gesture:)` drained at the next `process()`, gesture begin/end pairing enforced at the queue level); `value <-> normalized` conversion against each param's `min/max`; output `PARAM_VALUE` events update the host's cached mirror and feed the modulation DAG's `.midiCC` source; host params registered into `AudioHost.pluginParamRegistry` as `plugin.<channel>.clap.<paramID>`.
6. **audio-ports + latency** — reject >2-channel plugins; publish reported latency through `AudioRenderNode.setChannelLatency` once CLAP is routed per-channel.
7. **state** — `clap_ostream/istream` over a `Data` buffer; save under key `"<channel>_clap"`, restore in `setPluginStates` before `start_processing`; `mark_dirty` feeds the autosave dirty flag.
8. **GUI** — `clap_plugin_gui` with the `"cocoa"` API, embedded via `NSViewRepresentable`. Last.

Until items 2–5 land, CLAP plugins get MIDI only when `ToooT_CLAP` exposes the queue the host can push into.

### Per-channel limits

- 4 insert effects per channel (`RenderBlockWrapper.pluginBlocks[ch*4 + n]`)
- 1 instrument per channel (`RenderBlockWrapper.instrumentBlocks[ch]`)

Loading a 5th insert on a channel is a no-op. Loading a second instrument replaces the first.

## CLAP

**CLAP** ([cleveraudio.org](https://cleveraudio.org)) is a modern, BSD-3-Clause-licensed plugin format designed from the ground up for real-time safety. It is MIT-compatible and has no licensing gate.

### Why we ship it

- Permissive license — no JUCE-style GPL contamination, no Steinberg registration.
- Real-time safe ABI — no locks, no allocations in the render callback, ring-buffer event delivery.
- Commercial vendor adoption: u-he (Diva, Repro, Bazille, Hive), FabFilter (Pro-Q, Pro-C, Saturn), Arturia (Pigments, V Collection), Surge XT, Vital, Dexed, TAL-NoiseMaker.
- Host adoption: Bitwig, Reaper, Ardour, FL Studio, Studio One, Waveform, MuLab.

### Discovery + load

```swift
let clap = CLAPHostManager()             // scans /Library/Audio/Plug-Ins/CLAP + ~/...
let info = clap.availablePlugins.first!
audioHost.loadCLAPPlugin(info: info, for: channelIndex)
```

Under the hood: `tooot_clap_bundle_open` dlopens the bundle's macOS executable, resolves the `clap_entry` symbol, queries the factory via `CLAP_PLUGIN_FACTORY_ID`, and `create_plugin` gives us a `clap_plugin_t *`. `init` + `activate(sr, minFrames, maxFrames)` + `start_processing` get us to a ready-to-render plugin. The channel's instrument slot receives a render block that calls `plugin.process()` with `clap_audio_buffer_t` views of ToooT's L/R render buffers.

### Vendoring the full SDK

`Sources/ToooT_CLAP_C/include/clap_min.h` is a minimal BSD-3 subset vendored to avoid a git submodule. If you want the full CLAP 1.2+ spec (extensions for params, presets, MIDI 2.0, draft interfaces):

```bash
git submodule add https://github.com/free-audio/clap Sources/ToooT_CLAP_C/clap-sdk
```

Then point `cSettings: [.headerSearchPath("clap-sdk/include")]` in `Package.swift` and delete `clap_min.h`. The vendored subset matches upstream struct layouts, so no Swift code changes needed.

## VST3

`VST3Host` is an Obj-C++ bridge that links **directly against the Steinberg VST3 SDK** — no JUCE. It gates on `TOOOT_VST3_SDK_AVAILABLE` at compile time:

| SDK available | `+sdkAvailable` | `loadPluginAtPath:error:` | Behaviour |
|---|---|---|---|
| No (default) | `NO` | Returns `NO`, sets error | Plugin is inert, render block is never installed |
| Yes (SDK vendored) | `YES` | Runs real VST3::Hosting path | Plugin loads and processes audio |

The bridge refuses to wire the audio path unless `sdkAvailable && isLoaded`, so a failed VST3 load cannot replace a working AUv3 instrument slot with an inert passthrough.

### Licensing

Steinberg's VST3 SDK is **dual-licensed**: GPLv3, or the **Steinberg VST 3 SDK License Agreement** (proprietary). The proprietary license is **free to registered VST developers** — the same path Bitwig, Renoise, and plenty of closed-source hosts take. Register at [steinberg.net/developers](https://www.steinberg.net/developers/) to get a VST developer ID, then accept the SDK License Agreement.

Because ToooT is MIT-licensed, linking the SDK under its GPL option would require re-licensing the linking module as GPL. We take the proprietary path instead: the SDK is linked under Steinberg's free developer license, and `ToooT_VST3/` stays MIT on our side.

### Enabling VST3

1. Register at Steinberg and download the VST3 SDK.
2. Vendor into `Sources/ToooT_VST3/VST3_SDK/` (matches `Package.swift` header search path).
3. Add `-DTOOOT_VST3_SDK_AVAILABLE=1` to the target's `cxxSettings`.
4. Replace the `TOOOT_VST3_SDK_ACTIVE` blocks in `VST3Host.mm` with actual `VST3::Hosting::Module::create` / `IAudioProcessor::process` calls.

Until then, CLAP and AUv3 cover every modern commercial plugin vendor meanwhile: every major VST3 ships an AU build too, and the CLAP ecosystem is the fastest-growing plugin format among vendors who care about real-time safety.

## Licensing summary

- **AUv3**: Apple system — no external license required.
- **Bundled vDSP effects**: MIT, part of ToooT's core.
- **CLAP**: BSD-3-Clause. Compatible with MIT. Vendored.
- **VST3**: Steinberg proprietary (free for registered devs). Compatible with MIT when linked under the free developer license. Not vendored.
- **JUCE**: Removed. GPL/commercial dual license would contaminate ToooT's MIT. See Steinberg-direct integration above.
