# ToooT Tutorial — From Blank Project to First Song in 20 Minutes

You don't need to know tracker conventions, you don't need to know SwiftUI, and you don't need to import any samples. We'll build a full loop from the empty state and export it to WAV.

## 1. Launch + pick a starting point

Open ToooT. Choose **File ▸ New Project from Template…** and pick **Drum Starter** — it loads a 128 BPM project with a Euclidean 7/16 hi-hat, a four-on-the-floor kick, and a snare on beats 2 and 4. Press **Space** to hear it.

If you want to start from absolutely nothing, pick **Blank Project**. The rest of this tutorial assumes Drum Starter.

### Open a MIDI file

If you already have a song, save any edits in the current project first.
Press **⌘O** and select a `.mid` or `.midi` file, or use **I/O Plugs ▸ Import MIDI File**.
The file opens as a whole song and replaces the current patterns. Press **Space**
to listen. Press **⌘S** to keep your edits in a new `.mad` project.

ToooT assigns simple sounds to each part and uses one-shot samples for drums.
It fits notes to tracker rows and adjusts their placement to preserve elapsed
time across tempo changes. The transport displays one tempo for the song.

Check the import message for the number of notes placed. If it says some
“did not fit”, the song exceeded 100 patterns or ran out of channels for
overlapping notes and parts. Try importing a shorter section or fewer parts.

## 2. The kit is already there

The Drum Starter template synthesizes its own kit when it loads — **Kick** (instrument 1), **Hi-Hat** (instrument 2), **Snare** (instrument 3) — written straight into the UnifiedSampleBank. No sample files, no downloads. You can see the three instruments listed (and select them) in the sidebar's instrument inspector.

The same flow works from the shell if you prefer it — open the JIT shell with the **JIT SHELL** toolbar button and type:

```
template drum-starter
```

## 3. Paint some notes

Switch to the **Piano Roll** tab. On the left you'll see a keyboard; to the right the pattern grid with 64 columns (one bar of 16ths × 4 beats).

Click and drag across empty cells to paint notes. Start a drag on an existing note and it erases every cell you drag over instead. The expression strip below the grid has a segmented picker — Velocity / Mod (CC1) / Expression (CC11) / Pan (CC10) / Pitch Bend — drag in the lane to edit per-column values.

For a starter melody: paint middle C every 4 columns on a free channel (the transport's ORD / PAT / ROW readout keeps you oriented). It'll play in time with the drums.

## 4. Add bass

Switch to the **Sequencer** (tracker grid) tab and open the JIT shell with the **JIT SHELL** toolbar button. Select channel 4 (the next empty one) by clicking its strip in the **Mastering** mixer tab, then click instrument 1 (Kick) in the sidebar instrument inspector so the shell writes with it.

Type:

```
fill 4 36 4
```

`36` is MIDI note C2. `4` is the step — the shell places a note every 4 rows of the current pattern (and clears the rows in between). Press Space: the shell-written notes play with the selected instrument, so you hear the kick pitched down into the bass register. (The shell has no channel→instrument assignment command yet — notes always use the selected instrument. See `KNOWN-ISSUES.md`.)

## 5. Humanize

Straight sequences sound robotic. Humanize the hi-hat:

```
humanize 2 0.15
```

`0.15` = randomize each note's velocity by ±0.15. Listen again — it should breathe.

## 6. Move it around

The shell's transforms operate on whole channels of the current pattern:

```
transpose 2 1     # shift the hi-hat up a semitone
evolve 2 0.25     # 25% of notes jump ±1 semitone
copy 2 5          # duplicate the hi-hat to channel 5
fade 5 out        # velocity ramp across the pattern
```

Every mutating command snapshots the pattern first, so `undo` / `redo` covers them.

## 7. Mix it

Open the **Mastering** (mixer) tab. You'll see one strip per channel with a pan knob, a fader and M/S buttons. Turn the copy (channel 5) down to ~0.4 so it sits under the rest. The master fader and meter live in the same panel.

## 8. Add a bus send

Open JIT:

```
send 5 1 0.3
busvol 1 0.6
```

Sends 30% of channel 5's output into aux bus 1 at 60% bus volume. Bus 1 is one of four aux buses the engine mixes; AUv3 plugins can be hosted on bus insert chains at the engine level, but there is no browser UI to load them yet (see `KNOWN-ISSUES.md`).

## 9. Check levels

In any view, type `lufs` in the JIT shell:

```
LUFS-M: -17.3  LUFS-S: -18.2  LUFS-I: -19.1  TP: 0.412  Corr: +0.88
```

Integrated LUFS is currently too quiet for streaming. Target is Spotify's -14.

## 10. Export

```
export spotify
```

ToooT renders the whole project offline (concurrent across all CPU cores), runs it through the LUFS normalizer to exactly -14 LUFS with a -1 dBTP ceiling, applies TPDF dither to 16-bit, and writes `<SongTitle>.wav` to your Music folder.

That's it — a complete loop from blank to mastered WAV in 10 commands.

## Next steps

- **Save a scene** with `scene save 1 verse` so you can recall this mix later (`scene recall 1`).
- **Write a script** — drop a `.js` file in `~/Library/Application Support/ToooT/scripts/` and run it via `script myfile.js`. The scripting API exposes `state.bpm`, `state.setNote()`, `state.fillChannel()`, `state.setSend()`, and more.
- **Arrangement engine consumption** — the render path reads pattern, audio and MIDI clips when an arrangement is loaded, falling back to the pattern grid for channels with no active clip. The timeline editing surface isn't wired into the workbench yet (`KNOWN-ISSUES.md`).
- **Automation tab** — three-pane editor: pick a target from the sidebar (master volume, tempo BPM, per-channel volume / pan / send, per-bus volume, plugin params), click empty space to insert a point, drag to move, click a point to flip it Linear ↔ S-Curve. Tempo automation works mid-song.
- **Spatial tab** — top-down view: drag channel dots around the listener; angle pans, distance attenuates. Hover a dot for a live readout.
- **Generative tab** — pick a style (Techno / DnB / Ambient / Hip-Hop / Jazz / Breakbeat), key, scale; the 8 generators (Markov / Euclidean / L-System / Harmony / Bassline / Drum / Chord / Variation) honor those settings.
- **Record takes + comp** — record into a channel, then switch to the **Takes** tab and drag horizontally on a take row to paint that take active for the dragged span.
- **Speak with your DAW** — `say "start recording"` pipes through `AVSpeechSynthesizer`.
- **Trigger from Spotlight** — the AppIntents (Open Project / Open Last Autosave / New Project) appear in the Shortcuts gallery and Spotlight after the app has launched once.

For the full command reference, type `help` in the JIT shell (or read [JIT_SHELL.md](JIT_SHELL.md)).

For the roadmap + the DSP internals, see [ARCHITECTURE.md](ARCHITECTURE.md) and [FEATURE_ROADMAP.md](FEATURE_ROADMAP.md).
