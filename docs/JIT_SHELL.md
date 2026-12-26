# ToooTShell JIT Reference

Open **JIT SHELL** in the toolbar. Return runs one entry. Use **SCRIPT BATCH ▸ RUN SCRIPT** for multiple lines. `help` prints a short reference. The full dispatcher is [executeLine](../Sources/ToooT_UI/JITConsoleView.swift).

Pattern writes use the selected instrument and current pattern. Rows are **0–63**. The pattern helper accepts **channels 1–255** and sends use **buses 1–4**. For example, `note 0 2 60` writes the first row on channel 2. Values up to 127 are MIDI note numbers in `note` and `fill`, larger values are frequencies in Hz.

## Command syntax

`command arg1 arg2 …` — space-separated. Put one command on each line.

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
| `undo` / `redo` | Step through captured edits. The history has a 50-entry ceiling and a byte budget. |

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
| `export` / `export master TARGET` | WAV export to your Music folder. After `master`, the target `spotify\|apple\|youtube\|ebu\|amazon` runs the mastering chain (LUFS normalize + TPDF dither). |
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

Macros and variables live in the interpreter. **RESET ALL** clears both. Keep a copy of important batches outside the console.

## Export examples

```text
export
export master spotify
```

Run one command at a time. Both use `Music/<SongTitle>.wav` under your home directory and may reuse the same filename. The parser reads the target from the second argument. **`export spotify` produces a raw bounce.** Check the file on disk after export. See [routing differences](PLUGINS.md#live-and-offline-routing).

| Target | Integrated LUFS goal | True peak ceiling (dBTP) |
|---|---:|---:|
| `spotify`, `youtube` | −14 | −1 |
| `apple` | −16 | −1 |
| `ebu` | −23 | −1 |
| `amazon` | −14 | −2 |

Peak headroom can limit how close the result gets to the loudness goal.

## Implementation

The interpreter runs on the main actor. Pattern edits call `refresh()` to invalidate the display and publish a snapshot. Transport commands post notifications scoped to the document host. Exports run asynchronously. JavaScript files use [ScriptHost](../Sources/ToooT_UI/Scripting.swift), which exposes `state` and `console.log`. UAT §25 covers shell macros.
