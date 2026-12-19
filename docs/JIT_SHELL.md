# ToooTShell JIT Reference

A floating console for code-driven composition. Open it with the **JIT SHELL** toolbar button. Commands mutate the current `PlaybackState` and reach the engine through `Timeline.publishSnapshot()` — changes take effect on the next audio buffer.

This document matches the parser in `Sources/ToooT_UI/JITConsoleView.swift` (function `executeLine`). Type `help` in the shell for the same reference.

## Command syntax

`command arg1 arg2 …` — space-separated. Channel / row / instrument arguments are 1-indexed where noted.

Top-level commands are separated by newlines, **not** by `;`. The `;` separator is only meaningful *inside a macro definition* (the stored body turns each `;` into a newline):

```
macro build = copy 1 2; fade 2 out
```

Then `build` runs `copy 1 2` and `fade 2 out`. There is no `tpr` command — ticks-per-row is set from the transport's TPR stepper.

## Core syntax

| Command | Effect |
|---|---|
| `$var = expr` | Define a variable (`NSExpression` arithmetic; `$x = 36 + 12`). |
| `loop N { cmds }` | Run the brace block `N` times. |
| `macro NAME = cmd1; cmd2` | Define a macro; invoke it by name. |
| `print …` | Echo text to the console. |
| `status` | Print BPM, voices, master volume, peak. |
| `undo` / `redo` | Step the 50-level undo stack. |

## Core commands

| Command | Effect |
|---|---|
| `bpm N` | Set global BPM (clamped to 32–255). `bpm` with no argument prints it. |
| `volume N` (alias `vol`) | Set master volume, 0.0–1.0. |
| `ch N vol V` / `ch N pan P` | Set channel volume (0–1) / pan (0–1). |
| `ch N mute` / `ch N unmute` / `ch N solo` | Channel toggles. |
| `fill CH NOTE STEP [ROWS]` | Place `NOTE` (MIDI number ≤ 127, else Hz) every `STEP` rows of the current pattern; other rows are cleared. Defaults to 64 rows. |
| `note ROW CH NOTE` | Write a single noteOn at `ROW`. |
| `clear` | Clear the console. `clear ch N` erases channel `N`'s events in the current pattern. |
| `copy SRC DST` | Duplicate all events from channel `SRC` to channel `DST`. |
| `reverse CH` | Reverse note order on channel `CH`. |
| `shuffle CH` | Randomize row order on channel `CH`. |
| `fade CH in\|out` | Linear velocity ramp down the pattern (clamped to 0.1 minimum). |
| `humanize CH AMT` | Randomize **velocity** by ±`AMT` (timing is not touched). |
| `evolve CH AMT` | Each note has probability `AMT` of moving ±1 semitone. |
| `transpose CH SEMI` | Shift every note's frequency by `SEMI` semitones. |
| `inst ID name NAME…` | Rename instrument `ID` (no other `inst` form exists). |
| `play` / `stop` | Toggle transport / stop. `pause` keeps the playhead; `resume` (alias `unpause`) continues from it. |

## Generative

| Command | Effect |
|---|---|
| `euclid CH PULSES STEPS NOTE` | Write a Euclidean rhythm of `PULSES` hits over `STEPS` steps (both capped at 64) using `NOTE` on channel `CH`. |
| `tidal CH "bd ~ sn hh"` | TidalCycles-style pattern string spread across the 64 rows. Tokens: `bd`/`sn`/`hh` drum hits, `~` rest, or a number (MIDI note ≤ 127, else Hz). Subsequences in brackets are **not** parsed. |
| `arp CH BASE STEP SEMI…` | Arpeggio on channel `CH`: starting from MIDI note `BASE`, write a note every `STEP` rows cycling through the semitone offsets `SEMI…` (e.g. `arp 1 60 2 0 4 7`). |

## Mixer, engine & I/O

| Command | Effect |
|---|---|
| `send CH BUS AMT` | Set the channel → bus send amount (0–1). |
| `busvol BUS V` | Set bus master level. |
| `panic` | MIDI panic — all notes off. |
| `autosave` | Write an autosave snapshot now. |
| `freeze CH` | Render channel `CH` to a sample and replace its events with a trigger. |
| `stems` | Export one WAV per active channel. |
| `export [TARGET]` | WAV export to your Music folder. Optional target `spotify\|apple\|youtube\|ebu\|amazon` runs the mastering chain (LUFS normalize + TPDF dither). |
| `stretch INST FACTOR` | SOLA time-stretch on the instrument's first region. |
| `pitch INST SEMIS` (alias `pitchshift`) | Pitch-shift the instrument's first region. |
| `template SLUG` | Load a built-in starter template: `blank`, `drum-starter`, `ambient-pad`, `techno-basic`. |

## Music theory

| Command | Effect |
|---|---|
| `scale NAME [ROOT-MIDI]` | Set the active scale (e.g. `major`, `minor`, `dorian`, `pentatonicMinor`, `blues`). No argument lists the valid names. |
| `quantize CH` | Snap every note on the channel to the active scale. |
| `chord ROW CH ROOT QUALITY` | Lay a chord (e.g. `major`, `minor`, `maj7`) across consecutive channels starting at `CH`. |

## Metering, scenes, scripting & TTS

| Command | Effect |
|---|---|
| `lufs` | Print K-weighted LUFS (M/S/I), true peak and correlation. |
| `peak` | Print sample peak + active voice count. |
| `scene save IDX [NAME]` / `scene recall IDX` / `scene list` | Capture / apply / list mixer-state scenes. |
| `script FILE.js` | Run a JS file from `~/Library/Application Support/ToooT/scripts/`. |
| `say "text"` (alias `talk`) | Speak text via `AVSpeechSynthesizer`. |
| `sayrender "text" INST` | Render speech via `say` to a WAV and load it into instrument `INST`. |

## Macros

Define reusable command blocks:

```
macro build = copy 1 2; fade 2 out; humanize 2 0.1
```

Run with:

```
build
```

Macros persist for the session. Future work: `macro save NAME` to persist to disk.

## Implementation

Lives in `Sources/ToooT_UI/JITConsoleView.swift`. Commands parse and execute directly against `PlaybackState` on the main actor. All mutations call `Timeline.publishSnapshot()` so the engine sees new events on the next buffer with no audio-thread churn. The console has no command-history navigation or tab completion — each entry runs on Return, and the SCRIPT BATCH pane runs a multi-line script on RUN SCRIPT.

Covered by UAT suite 25 (Advanced ToooTShell JIT Macros).
