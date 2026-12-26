# Verifying a ToooT checkout

Run these commands from the repository root with the [build prerequisites](../README.md#build-and-run). Record the commit, toolchain, failures and skips together. Plugin discovery and optional assets change the number of assertions.

```bash
git rev-parse --short HEAD
swift --version
swift build
swift test
BIN="$(swift build --show-bin-path)"
"$BIN/UATRunner"
```

Read the XCTest suite summary even if the separate Swift Testing footer lists zero tests. Check the UAT summary and each `SKIPPED` line. A skipped probe supplies no evidence about that configuration.

## Pick checks by change

| Change | Automated check | Manual check |
|---|---|---|
| Standard MIDI files | `swift test --filter MIDIFileImportTests` | Open a multitrack file with sustain and tempo changes. Check note count, duration and playback past row 63. Save and reopen. |
| Live MIDI | `swift test --filter HostedMIDIReceiveTests` | Send a first note and release from a device with the app running. Check for stuck notes and verify two hosted channels receive their own pattern events. |
| Persistence | UAT §18 and §71 | Save under a new name, close the app, reopen and compare order, tempo, instruments and actual editor state. Check the plugin list separately from its sound. |
| Rendering | UAT §§74–77 | Compare an internal instrument live and offline. Toggle the click and limiter independently. Test a bus return and inspect the WAV. |
| Document routing | Manual check | Open two windows. Give each window a distinct title. Use Open, Save and a tool from the active window. Confirm the other project stays unchanged. |

The parity harness compares a deterministic engine fixture with matching block sizes. It checks exact agreement for the controlled live-engine and serial case, a `1e-3` maximum absolute difference bound for concurrent summation, master flags and bus-return gain. It bypasses the live plugin wrapper. See [routing differences](PLUGINS.md#live-and-offline-routing).

The startup probe compares average engine and DSP setup time after warm-up with a 250 ms limit. If it fails, preserve the first measurement and repeat on an idle machine. Record both readings and investigate repeatable regressions.

## Optional coverage

- A missing Metal pipeline, absent CLAP plugins or an unconfigured VST3 SDK can skip environment-specific assertions. System Audio Unit discovery and hosting can time out independently.
- To enable the reference comparison, run `TOOOT_AB_REFERENCE=/absolute/path/to/fixture.mod.wav "$BIN/UATRunner"` with a matching stereo 44.1 kHz float reference. The runner strips the final `.wav` to locate the adjacent `fixture.mod`. Check the runner output to confirm the comparison ran.
- Run `"$BIN/FuzzRunner" 1000` for randomized parser input. Run `"$BIN/StressRunner"` separately for sustained rendering and resource checks. Neither is part of the default CI job.

## What CI enforces

The [macOS workflow](../.github/workflows/ci.yml) runs on pushes and pull requests to `main`. It checks the build log for concurrency warnings and requires at least 100 UAT passes with zero failures. Its XCTest step allows failure. Check `swift test` independently before describing a change as verified.
