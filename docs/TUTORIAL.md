# First session in ToooT

Build a short loop with the included kit, save an editable project, then compare the live mix with a WAV. If you have a MIDI file, start with [MIDI import](#open-a-midi-file) and skip the drum exercises.

## Start with a kit

Choose **File ▸ New Project from Template…** and select **Drum Starter**. Press **Space** to listen. The 128 BPM template creates its own sounds. In the pattern grid, look for kick hits on rows 0, 16, 32 and 48, a repeating hi-hat on channel 2 and snare hits on rows 16 and 48. The order list tells the engine which 64-row pattern to play next.

The same template is available from **JIT SHELL** with `template drum-starter`. Loading a template replaces the current song, so save existing work first.

## Edit a pattern

Use the piano roll to draw a note on a free channel. Switch to the tracker grid to see where it landed. For a repeating part, select **Kick** in the instrument list and open **JIT SHELL**. Run the following on an unused channel 4.

```text
fill 4 36 4
```

This places MIDI note 36 every fourth row using the selected instrument. It clears intervening events on that channel. Use `undo` to restore the pattern or `redo` to bring the edit back.

To vary the hats, run the following lines in **SCRIPT BATCH**. Listen before and after. The original hat gets a velocity variation. The copy on channel 5 fades across the pattern.

```text
humanize 2 0.15
copy 2 5
fade 5 out
```

Use the mixer to lower channel 5. Then try a send.

```text
send 5 1 0.3
busvol 1 0.6
```

Channel 5 now feeds bus 1 at 30% and the return level is 60%. A send adds a parallel signal, so an empty bus can still change the level. Use `lufs` and `peak` to inspect the mix. The [shell reference](JIT_SHELL.md) covers more transforms, scenes and scripts.

## Try the two toolbar views

**Arrangement** and **Session Grid** take over the workspace. Click the active toggle again to return to your previous tab.

- **Arrangement** opens with four empty tracks when no layout is saved. **Add Clip** appends a four-beat reference to pattern 0 on the first track. Drag horizontally to change its start. **Save to .mad** stages the layout for the next project save. Playback and DAW-Project export read a separate active arrangement, so check the result before using these edits in a mix.
- **Session Grid** starts with eight rows and eight columns. Click an empty cell to add a four-beat pattern 0 clip. During playback, choose **Now** for an immediate launch or pick a musical boundary. Click the populated cell. A live pattern takes priority over an arrangement pattern and the order list on its channel. Use **Stop All** to return to normal playback. Click **Save** to stage the layout.

## Open a MIDI file

Save your work first. Press **⌘O**, drag a `.mid` or `.midi` file into the app, or choose **I/O Plugs ▸ Import MIDI**. The import replaces the song. Press **Space** and listen across a pattern boundary.

ToooT creates simple instruments for parts and one-shot sounds for drums. It accounts for sustain and maps elapsed time onto one display tempo. Notes snap to a grid of four, eight or twelve rows per beat. Overlapping notes use separate channels.

Check the import status for the number of notes placed. If some “did not fit”, try a shorter section or fewer simultaneous parts. Note starts can exceed 100 patterns or run out of channels. Press **⌘S** to save a new `.mad` project. The original MIDI file stays separate.

## Save and verify

1. Stage any Arrangement or Session Grid edits with that view’s own save button.
2. Press **⌘S** and choose a `.mad` destination. This writes the project. The [format guide](MAD_FORMAT.md#round-trip-limits) describes precision and sample limits.
3. Reopen the file and check the order, tempo and instruments. For an important session, also verify the relevant editor data and plugin sound. The app can offer recent autosaves on launch after an interruption.

## Export and listen

Turn off the click if you do not want it in the export. **File ▸ Export Master WAV…** prompts for a destination and renders a raw mix. **File ▸ Export Stems…** writes individual channel WAVs to a folder.

For loudness processing, run this in **JIT SHELL**.

```text
export master spotify
```

Look for the song title followed by `.wav` in your Music folder. This targets −14 LUFS with a −1 dBTP ceiling and 16-bit TPDF dither. Peak headroom can limit the gain. The file can replace a previous export with the same title.

**Listen to the exported file.** The full mix ignores live mute and solo. Hosted instruments and the live plugin chain are absent. See [live and offline routing](PLUGINS.md#live-and-offline-routing) if a part is missing or sounds different.

## Explore further

- In **Automation**, add a point on a volume or tempo lane. Compare the result with a mixer scene saved using `scene save 1 verse` and recalled using `scene recall 1`.
- In **Takes**, select a channel with recorded takes and drag over a take to choose its active span.
- In **Spatial**, drag a channel around the listener. Check spatial output separately from the stereo export.
- Open **Help ▸ ToooT Help** for shortcuts and troubleshooting. [Known limitations](KNOWN-ISSUES.md) covers issues that can affect a session.
