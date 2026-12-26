# Known limitations and resolved issues

## Current limitations

| Symptom | Explanation and next check |
|---|---|
| WAV differs from live playback | The full mix ignores live mute and solo, copies the click switch and skips hosted instruments and inserts. Compare [live and offline routing](PLUGINS.md#live-and-offline-routing). |
| An effect has an editor but no sound | Channel inserts are bypassed. Read the DSP Rack activation reason. A CLAP processor acts on the running master. |
| Saved clips appear in the editor but playback or XML differs | Arrangement view saves layout data separately from `PlaybackState.arrangement`. The DAW-Project exporter uses an empty arrangement if that property is absent. Verify the exported tracks. |
| Imported notes are missing | The importer reports starts beyond 100 patterns or with no free channel. See [MIDI import](TUTORIAL.md#open-a-midi-file). |
| The shell ignores a pattern write | Rows are 0–63. The shell pattern helper accepts channels 1–255 even though MAD v4 stores up to 256. |
| Masking analysis finds no channels | The Tools action passes an empty list. Exporting stems does not connect those files to the analyzer. |
| A model tool reports missing resources | See [model names and formats](FEATURE_ROADMAP.md#tools-with-prerequisites). Normal MIDI import and channel stem export require no weights. |
| Metadata for a 256-channel file is wrong | `MADMetadataReader` reads only byte 293. [The thumbnail reader](MAD_QUICKLOOK_SPOTLIGHT.md) also accounts for byte 291. |

See [verification](VERIFICATION.md) for probes that may skip. The sections below separate resolved routing bugs from remaining edge cases.

## Resolved issues

### Cross-window routing

- **D-90 (closed) — app-menu commands are no longer broadcast to every open
  document window.** Each document window now registers itself in
  `WindowDocumentRegistry` (window → `AudioHost.instanceID`) via the
  `WindowInstanceRegistrar` NSViewRepresentable in `TrackerAppView`'s root;
  `ProjectToooTApp`'s menu items and the app-scope palette defaults resolve
  the working window (key window, falling back to the palette sheet's parent
  and the main window) through the registry and post with `object` = that
  window's instance UUID. With no registered document window the posts keep
  `object: nil`, the legacy broadcast every window answers. Receivers
  (`TrackerUI.routedToThisWindow`, the `Timeline` ⌘S observer) filtered on
  instance equality with nil-as-broadcast.

- **D-90 (closed) — payload-carrying posts no longer broadcast either.** The
  notifications that carried their argument in `object` — leaving no room
  for the routing token — now carry it in `userInfo` instead, freeing
  `object` for the routing instance UUID: `OpenPluginDialog` ("pluginType"),
  `ShowHelp` ("helpTopic"), `LoadModFileURL` ("url"), and — same shape,
  found and fixed in the same pass — `LoadInstrumentFile` ("url"). All
  posters were converted: `ProjectToooTApp`'s menus and open/template panels
  (via `postToActiveDocument` / `openPluginDialog`, resolved through
  `WindowDocumentRegistry.keyWindowInstanceID()`), and the in-window posters
  in `TrackerWorkspace`, `PluginDialogs`, `JITConsoleView`, `TrackerUI`'s
  welcome screen and the palette's restore-autosave command (their own
  window's `AudioHost.instanceID`, or the registry lookup where no host
  handle exists). The `TrackerUI` receivers read the payload from `userInfo`
  behind a `routedToThisWindow` gate. Net behavior change, in line with
  D-90's intent: ⌘O / template picker / autosave restore / file imports now
  load into the working window only, not into every open document. No poster
  outside this convention remains, so the receivers need no legacy
  `object`-payload fallback.

- **Neural AI menu (closed) — the four Neural AI menu items now reach real
  machinery.** They used to post `NeuralGenerate` with the mode in `object`
  and nobody observed the name, so every click did nothing. They now follow
  the D-90 convention (mode in `userInfo`, `object` = the active window's
  `AudioHost.instanceID` via `postToActiveDocument`), and a receiver in
  `TrackerUI` gates on `routedToThisWindow` and maps each mode onto an
  existing deterministic tool, undoable through the pattern-scoped undo
  snapshot: **Bassline Suggestion** writes a scale-degree bassline
  (`ScaleKind.minor` intervals over root 36, one note every 4 rows) into
  the current pattern on the selected channel — the same generator family
  the generative panel's bassline uses; **Harmony Progression (Markov)**
  (renamed from "Harmony Analysis", which no code ever performed) trains
  the shared `MarkovTransitionMatrix` on the selected channel's notes and
  lays `NeuralHarmonizer.harmonize`'s four-chord progression across
  consecutive channels; **Drum Re-Phase** re-times the selected channel's
  existing notes onto a `EuclideanGenerator` (Bjorklund) grid, preserving
  their pitch/velocity/instrument (a no-op with a status hint on an empty
  channel); **Neural Pattern Gen** posts `RunMIDIGenerator` directly — the
  app's one real neural generator, the CoreML transformer behind Tools ▸
  Generate MIDI, which reports a missing model instead of failing silently.
  No fake AI was added; the items invoke the deterministic (or, for the
  transformer, genuinely neural) machinery the app already ships.

## Export, note tracking and undo edge cases

- **Full-mix export ignores the live mute/solo matrix — by design.**
  `exportAudio` builds its offline `EngineSharedState` with empty masks
  (comment in `EngineSharedState`), so a full-mix bounce includes muted
  channels. Freeze and stem export, by contrast, carry a per-pass solo mask
  (V27-1) so they isolate their target channel even against volume
  automation. Whether a full-mix bounce should honor the live matrix is a
  product semantic, not decidable from code; change it deliberately, not
  silently.

- **Hosted note-offs share one note-id slot per channel.** A hosted
  instrument's pending note-off is tracked in `res.hostedNoteIds[ch]` — one
  slot per channel, shared by the pattern path, the live-input path, and (as
  of the seam fix) the arrangement/session clip path. A genuinely
  overlapping two-note hosted part on one channel can release the wrong note
  number; a clip note of MIDI note 0 cannot be distinguished from the empty
  sentinel; and if the staging ring is full when a note-on fires, the id is
  recorded but the note never staged, so a later note-off releases a note
  the AU never received. All three are pre-existing conventions of the
  single-slot design, not regressions; a multi-slot note map is the fix if
  polyphonic hosted parts ever matter.

- **Pattern-scoped undo narrows mid-gesture coverage.** Undo captures on the
  editing hot paths are pattern-scoped (~393 KB grids, undo depth restored
  to the 50-entry ceiling) instead of whole-slab. If the current pattern
  changes between a drag's start and its later events (possible via keyboard
  navigation on multi-touch devices), writes landing in the new pattern are
  not covered by the gesture's single capture. Single-pointer macOS use is
  unaffected. CC-lane drags now capture too — velocity/pitch-bend as a
  pattern grid, mod-wheel/expression/pan as a `.ccLanes` entry covering that
  pattern's `ccLanes` dictionary keys.
