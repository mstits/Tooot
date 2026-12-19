# Mistakes

Evidence log, newest first. Four fields per entry, with a bracketed tag for the
root-cause family. Once the file passes six entries, a script derives a tally
table at the top.

## 2026-12-19 [actor-isolation] App crashed on the first MIDI message

- **What happened:** The app died with SIGTRAP in
  `AudioHost.installHostedInstrumentMIDIMirror()` when a MIDI message arrived.
  The build and every suite had passed on b07ba4d.
- **Root cause:** The receive block was written inline in a method of a
  `@MainActor` class, so it inherited main-actor isolation. CoreMIDI calls it on
  its own thread, and the Swift 6 runtime traps. The compiler gives no warning.
- **Consequence:** Any MIDI input crashed the app during the listening check.
  The bug was only on the PR branch and never reached main.
- **Prevention:** Build blocks for CoreMIDI, CoreAudio and other system threads
  in a `nonisolated` function or mark them `@Sendable`, and test them from a
  background thread.

## 2026-12-19 [unverified-claim] Engine-verification branch pushed without a build

- **What happened:** 5c55ea2 (84 files) was opened as PR 1 without ever being
  compiled. Nine source files failed to build under Swift 6. Once those were
  fixed, UATRunner crashed in `writeSyntheticMOD` before its first assertion,
  because the buffer held only the 1084-byte header and the pattern cells were
  written past it. `MODFixture.swift` had the same bug. Two unit test files did
  not compile, and the `MADPersistenceTests.swift` error was already on main.
- **Root cause:** Reading the diff stood in for running the compiler. The first
  error in each module hid the later ones, so the estimate of one error was far
  too low. `swift test` failures were also ignored on main.
- **Consequence:** The PR could not be merged and needed a repair pass. Nothing
  broken reached main.
- **Prevention:** Run `swift build`, UATRunner and `swift test` on the exact
  commit before opening a PR or calling a fix verified.
