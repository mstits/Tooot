# ToooT · A tracker and audio workstation for macOS

Edit a song as rows of notes, draw it in the piano roll, or build patterns with commands. ToooT combines a Swift 6 tracker engine with a SwiftUI workspace, CoreAudio playback and offline WAV export. The project is [MIT licensed](LICENSE).

[First song](docs/TUTORIAL.md) · [Feature status](docs/FEATURE_ROADMAP.md) · [Architecture](docs/ARCHITECTURE.md) · [Known limitations](docs/KNOWN-ISSUES.md) · [Changelog](CHANGELOG.md)

![ToooT workspace](docs/assets/hero.png)

## Build and run

Use a Mac running macOS 15 or later with full Xcode 16 or later selected. The CI build targets Apple Silicon. The SwiftUI macros require the Xcode toolchain. The package has no external Swift package dependencies.

```bash
git clone https://github.com/mstits/Tooot.git
cd Tooot
swift build
DEBUG=1 ./bundle.sh
open ToooT.app
```

For a release build, run `swift build -c release` followed by `./bundle.sh`. Build first because the script can reuse an existing binary. It creates an ad hoc signed app in the checkout and declares the `.mad` document type. The bundle version is still 2.0.1. See [Unreleased](CHANGELOG.md#unreleased) for changes on `main` since that tag.

## First session

1. Choose **File ▸ New Project from Template… ▸ Drum Starter** and press **Space**. Alternatively, press **⌘O** to open a MIDI song. Save any current edits before switching songs.
2. Open the pattern grid or piano roll. Both edit the same 64-row patterns. The order list determines which patterns play and when they repeat.
3. Try **Arrangement** or **Session Grid** in the top toolbar. Click the highlighted button again to return to the tabs. Use each view’s own save button before **⌘S** to include its layout in the project.
4. Save a `.mad` project with **⌘S**. Use **File ▸ Export Master WAV…** for audio. Audition the WAV before sharing it.

**Check your bounce.** Full-mix export ignores live mute and solo masks, follows the metronome switch and skips the live host wrapper. Hosted instruments can be silent in the WAV. [Compare live and offline routing](docs/PLUGINS.md#live-and-offline-routing).

## How playback works

```mermaid
flowchart TD
    Grid["Tracker and piano roll"] --> Patterns["64-row patterns"]
    Shell["JIT shell"] --> Patterns
    File["MIDI import"] --> Patterns
    Patterns --> Order["Pattern order list"]
    Order --> Row["Select a row per channel"]
    Arr["Active arrangement pattern"] -->|overrides order| Row
    Live["Live session pattern"] -->|highest priority| Row
    Row --> Voices["Sequencer and voices"]
    Clips["Audio clips, MIDI events and takes"] --> Voices
    Voices --> Host["Live CoreAudio host"]
    Voices --> Offline["Offline engine"]
    Host --> Speakers["Device output"]
    Offline --> WAV["Master WAV or stems"]
```

Each window owns its editing state. `Timeline` publishes snapshots for the engine, which advances by ticks and evaluates native automation at row boundaries. The live host mixes hosted instruments and bus effects. The offline renderer works directly from the engine. [Follow a buffer through the system](docs/ARCHITECTURE.md#render-pipeline).

## What you can do

| Workflow | Where to start | Scope |
|---|---|---|
| Compose | [Tutorial](docs/TUTORIAL.md) | Templates, tracker, piano roll, generative tools, arrangement and quantized cell launches |
| Automate edits | [JIT shell](docs/JIT_SHELL.md) | Pattern transforms, macros, scenes, mixer commands and JavaScript files |
| Edit and mix | [Feature status](docs/FEATURE_ROADMAP.md) | Sample and envelope editing, takes, comp regions, four aux buses, automation, modulation and spatial controls |
| Host plugins | [Plugin guide](docs/PLUGINS.md) | AUv3 instruments and bus processing, limited CLAP processing, SDK-gated VST3 |
| Save and recover | [Project format](docs/MAD_FORMAT.md) | Native version 4 files, instrument samples, transport, optional project state and autosaves |
| Integrate with Finder | [Quick Look and Spotlight](docs/MAD_QUICKLOOK_SPOTLIGHT.md) | Metadata and thumbnail helpers. The extension bundles are separate work |

## Files and tools

```mermaid
flowchart LR
    MIDI["MID or MIDI"] --> Import["MIDIFileImporter"]
    Import --> Song["Song in memory"]
    MOD["MOD"] --> Parser["MADParser"]
    MAD["MAD project"] --> Parser
    Parser --> Song
    XM["XM"] --> Transpile["FormatTranspiler"]
    Transpile --> Song
    Song --> Writer["MADWriter"]
    Writer --> Saved["MAD v4"]
    Song --> Render["Offline render"]
    Render --> Audio["WAV files"]
    Active["Active arrangement"] --> XML["DAW-Project XML directory"]
```

- **MIDI import** builds a playable song with generated sounds, sustain handling and one display tempo. [Timing and capacity limits](docs/TUTORIAL.md#open-a-midi-file) explain why some notes can move or be omitted. IT and S3M song loading are unsupported.
- **Tools** includes a masking analyzer entry, but it currently receives no channel audio. Stem separation and MIDI generation require compatible Core ML models. They are separate from channel stem export and MIDI file import.
- **DAW-Project export** writes `project.xml` and `metadata.xml` to a directory. It uses the active arrangement. Keep the native project for reopening in ToooT.

## Testing

```bash
swift build
swift test
"$(swift build --show-bin-path)/UATRunner"
```

[Verification guide](docs/VERIFICATION.md) covers targeted tests, manual checks, skips, CI, fuzzing and stress runs. [Architecture](docs/ARCHITECTURE.md) maps the package targets, snapshot ownership, MIDI, rendering and file I/O. [Engineering notes](MISTAKES.md) record regressions and how to catch them.
