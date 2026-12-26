# Feature status and roadmap

This describes the source on `main` after the engine verification and MIDI import merges. [CHANGELOG](../CHANGELOG.md) tracks releases. The [verification guide](VERIFICATION.md) distinguishes automated coverage from hardware and plugin checks.

## Workspace

| Area | Available today | Remaining work or boundary |
|---|---|---|
| Tracker and piano roll | Shared pattern data, note editing, velocity and expression lanes, undo and redo | A pattern has 64 rows. Undo history is bounded by entry count and memory |
| Arrangement | Toolbar toggle, tracks, pattern clips and horizontal dragging. Playback supports pattern, audio and MIDI clips | Add Clip appends a four-beat pattern 0 clip to the first track. Connect editor changes directly to the active arrangement and add resize and source selection |
| Session Grid | Toolbar toggle, quantized launches, scene rows, column stops and Stop All | Empty cells create a four-beat pattern 0 clip. Expand assignment and verify grid restoration when switching projects |
| Recording | Take lanes, cached audio and comp regions in the Takes view | Verify long recording sessions and reopening take media before relying on archival saves |
| Composition | Templates, scale and chord tools, pattern generators, arpeggiation, scripts and speech | Shell transforms edit pattern data. A live MIDI effect chain would require separate routing |
| Workflow | Command palette, key bindings, help, undo history, autosave and crash recovery | Continue testing window isolation, accessibility, localization and keyboard navigation |

## Engine and interchange

| Area | Current implementation | Boundary |
|---|---|---|
| Sequencing | 256 engine channels, 100 stored patterns, up to 999 order positions | The shell’s pattern helper accepts channels 1–255 |
| MIDI | Standard MIDI File import, CoreMIDI input, UMP routing, per-note expression and hosted note dispatch | Import quantizes timing. Hosted note tracking has one pending note ID per channel |
| Mixer | Channel gain and pan, sends, four buses, bus latency compensation, mute and solo | Full-mix offline export uses its own masks. Group and VCA routing remain future work |
| Automation | Native lanes evaluated at row boundaries, modulation graph, mixer scenes, plugin parameter registry | Plugin parameters update at UI rate. Confirm recalled state in each editor |
| Rendering | Serial and concurrent offline paths, optional parallel voice scheduling, engine parity harness | Host processing differs from the offline engine. See [routing](PLUGINS.md#live-and-offline-routing) |
| Plugins | AU instruments, bus inserts, editors, slot descriptors and CLAP bridge | Channel effects bypassed, CLAP processes the running master, VST3 SDK absent |
| Metering and export | LUFS, true peak, correlation, WAV mix and stems, optional normalization and dither | Loudness targets depend on source and available headroom |
| Spatial and video | Spatial controls, PHASE path and video sync code | Verify device-specific behavior separately from stereo WAV output |
| Projects | [MAD v4](MAD_FORMAT.md), MOD and XM input, MIDI import, DAW-Project XML export | IT and S3M song loading, DAW-Project import and self-contained media packaging remain open |
| macOS | Document association, App Intents source, metadata and preview helpers | The SwiftPM bundle does not package Quick Look or Spotlight extensions. Intent discovery needs metadata extraction |

## Tools with prerequisites

**Tools ▸ Frequency-Masking Analyzer** currently passes an empty list. The underlying analyzer compares supplied PCM buffers in tests. The menu still needs channel audio from the project. **Stem Separator** and **Generate MIDI** look for `Demucs_htdemucs` and `MIDITransformer` respectively as `.mlpackage` or `.mlmodelc` resources. The checkout supplies the inference code. Compatible weights and matching input and output shapes are required. Importing MIDI, exporting channel stems and using the procedural generators work independently of those models.

`CollabSession` contains Bonjour discovery, structural messaging and parameter packets. Packet encoding tests cover part of that work. A shared editing workflow still needs user controls, conflict handling and multi-machine testing.

## Suggested next work

1. **Project recall.** Exercise Save, quit and reopen across all editors. Compare the active arrangement, session, scenes, automation and CC lanes with the serialized data. Include a 256-channel metadata fixture.
2. **Monitoring and export.** Decide how full-mix mute and solo should work, provide a clear warning about omitted hosted audio, and test hosted offline rendering before promising identical output.
3. **Plugin routing.** Add a pre-sum channel insert hook, improve hosted polyphonic note tracking and test CLAP state and latency on installed plugins.
4. **Reliability.** Make XCTest failures block CI, run longer stress and parser checks, and record optional hardware coverage separately.
5. **Interchange and distribution.** Verify DAW-Project media exchange, package Finder extensions and test intent discovery in a distributed build.

Longer-term ideas include AAF/OMF interchange, ARA integration, multichannel delivery, preset sharing, companion clients and further GPU processing. These are proposals without release dates.
