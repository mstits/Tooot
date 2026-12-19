# Known Issues — post-fix residuals only

Every entry below survived a line-by-line re-read of the cited code after the
full 88-item triage wave landed: all originally listed defects (D-35 … D-101,
V4-4 … V30-1) were verified fixed in-tree — the engine mute/solo matrix, the
tick-phase/limiter/meter resets, the MPE dispatch, the hosted-instrument MIDI
handoff (engine feed, mask, dual-ring drain), the CLAP bundle refcounting, the
plugin load-result plumbing, the per-window notification routing, the undo
byte cap, the MAD v4 format work, the DSP fixes (limiter latency/release,
LUFS floor, reverb denormals + real parameters, EQ snapshot, rate-aware echo),
and every docs/claims and UAT correction.

**Zero known residuals remain.** The last open item — the payload-carrying
sub-case of D-90 — is closed; so is the final note below it, the dead
Neural AI menu posts, which now route to real machinery. The history below
records what each was and how it was fixed.

## Cross-window routing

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

## Post-closeout verification notes (known limitations, not defects)

These surfaced during the final cross-package seam audit and the verification
rounds that followed. Each is a deliberate convention or a bounded,
disclosed limitation rather than a broken promise; they are recorded here so
the next reader does not re-discover them as surprises.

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
