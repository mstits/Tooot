# Show HN draft

**Show HN – ToooT, a Swift 6 tracker for macOS with a programmable pattern editor**

[Source and build instructions](https://github.com/mstits/Tooot)

I’ve been building ToooT, a macOS tracker where you can edit the same pattern in a grid, a piano roll or a small command shell. Open Drum Starter, run `copy 2 5` and `fade 5 out`, and you can see and hear the change immediately.

One engineering problem was retiring song data while a CoreAudio callback might still be reading it. The UI publishes a replacement pointer and queues the old allocation with the current audio epoch. The main thread drains the queue as blocks finish. The [architecture notes](../ARCHITECTURE.md#snapshot-lifecycle) walk through the lifetime rules and their limits.

The latest work also imports MIDI files as whole songs. A tempo map becomes row positions at one project tempo. The importer reports notes that exceed the tracker’s capacity.

I’d welcome test cases for dense MIDI imports and feedback on the difference between monitoring and bouncing. Hosted instruments currently play live and are absent from offline WAVs. The [plugin guide](../PLUGINS.md) lists what each path runs.
