# Plugin hosting

Start in the plugin browser, then open **DSP Rack**. Check the activation message for each slot. A unit can load, expose an editor and save settings while its audio path remains bypassed. The rack lists the reason for each inactive AU.

## Live and offline routing

| Source or processor | Live playback | Offline master WAV |
|---|---|---|
| Engine voices | Channel mix and sends | Engine mix and sends |
| Hosted AUv3 instrument | Replaces the internal voice on its channel | Silent on hosted channels |
| AUv3 channel effect | Up to four slots stored per channel, currently bypassed | Bypassed |
| Aux bus | Up to four AU inserts on each of four buses, with latency compensation | Return level applied without hosted inserts |
| CLAP | In-place processing on the master at the slot’s turn | Skipped |
| VST3 | SDK absent from the default checkout | Skipped |
| Host EQ, width and reverb | Optional effects before the final host limiter | Host chain skipped |
| Metronome and engine limiter switch | Controlled from the project | Copied into the offline engine state |
| Mute and solo | Applied at mix time | Full mix starts with empty masks. Stems and freeze isolate one channel |

```mermaid
flowchart TD
    Core["AudioRenderNode"] --> Dry["Engine dry mix"]
    Core --> Sends["Four aux buffers"]
    AU["AUv3 music device"] --> Scratch["Channel gain, pan and audibility"]
    Scratch --> Dry
    Scratch --> Sends
    Dry --> Slots["Dry mix after hosted slot loop"]
    CLAP["CLAP in-place processing"] -.-> Slots
    Slots --> Delay["Delay by maximum bus latency"]
    Sends --> FX["Bus insert chains"]
    FX --> Residual["Residual delay and return gain"]
    Delay --> Mix["Combined live mix"]
    Residual --> Mix
    Mix --> Master["EQ, stereo width, reverb"]
    Master --> Out["Safety limiter if enabled"]
```

The wrapper visits slots in channel order. A CLAP processor affects the accumulated mix at that point, including earlier instruments. It occupies the same slot as an instrument, so loading it can displace a music device. Check the previous slot before replacing it.

The engine has already scaled its live dry output by `masterVolume × 0.5`. The host applies the same gain to instrument output and returns. With the limiter off, separate live soft clips can differ from clipping the combined offline sum. The offline master uses `renderOfflineConcurrent`. Stems and freeze use `renderOffline`. Neither calls the live wrapper.

## AUv3

`AUv3HostManager` discovers effects and instruments through `AVAudioUnitComponentManager`. `AudioHost.loadPlugin` instantiates the unit. The rack can request its native view when available. `channelInsertChainsAreConsumed` is false because the engine has no per-channel insert hook before summation. `loadBusPlugin` and manifest restoration can populate bus chains. The browser does not expose a bus destination.

### MIDI and automation

The engine tags sequenced events with their tracker channel and sample offset. The dedicated CoreMIDI mirror fans physical input out to hosted music devices. The host builds a time-ordered event list per device channel from a shared 256-entry pool. [MIDI routing](ARCHITECTURE.md#midi-routing) details overflow and note tracking.

The UI evaluates plugin automation at about 30 Hz. Target keys use zero-based host indices and the Audio Unit parameter address.

| Slot | Automation target |
|---|---|
| Channel effect | `plugin.<channel>.<slot>.<address>` |
| Instrument | `plugin.<channel>.inst.<address>` |
| Bus | `plugin.bus.<bus>.<slot>.<address>` |

## Saving and reopening

`AudioHost.getPluginStates()` captures available AU `fullStateForDocument` property lists. A separate `pluginManifest` entry holds a JSON array of slot descriptors. The [TOOO trailer](MAD_FORMAT.md#optional-plugin-state-trailer) stores both as base64 data. Example of one decoded descriptor with illustrative component identifiers:

```json
{
  "id": "3_inst",
  "channel": 3,
  "kind": "auv3Instrument",
  "componentType": 1635085685,
  "componentSubType": 1397496166,
  "componentManufacturer": 1296653380
}
```

- AU descriptors use `auv3Instrument`, `auv3Effect` or `auv3Bus` and the component type, subtype and manufacturer. Slot IDs include `3_inst`, `3_2` and `bus0_1`. Setup recreates the fixed `StereoWide` and `ProReverb` units.
- `setPluginStates` first applies data to loaded slots, then attempts to recreate missing units from the manifest. Installed components must match. `TrackerUI` gives the manifest to the host and removes it from the retained project dictionary. Fresh host captures win collisions when saving.
- CLAP descriptors use `clapBundlePath` and `clapPluginID` for rediscovery. Independent plugin state restoration is incomplete. VST3 slots are omitted from the manifest.

## Native bridges

[ToooT_CLAP_C](../Sources/ToooT_CLAP_C) loads bundles and resolves the CLAP entry point. [ToooT_CLAP](../Sources/ToooT_CLAP) manages discovery and instance lifetime. The host does not read CLAP latency for compensation.

[ToooT_VST3](../Sources/ToooT_VST3) is an Objective-C++ bridge. The default package has no vendored SDK. Finding a bundle does not enable processing. The host checks SDK availability and load success before publishing a slot. A build with `TOOOT_VST3_SDK_AVAILABLE` would require separate SDK integration and verification.

For changes, test loading, replacing and removing a slot, then reopen a saved project in a fresh process. Verify the sound and bypass indicators as well as the editor. See [verification](VERIFICATION.md).
