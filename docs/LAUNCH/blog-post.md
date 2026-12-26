# What happens between a tracker edit and the speakers?

I wanted to be able to edit a tracker pattern while it was playing, hear the result and save it as a song. That simple workflow raises three different questions. When does the audio thread see an edit? When can the old data go away? What exactly should a WAV contain?

## Following a single edit

In ToooT’s shell, `note 0 2 60` writes middle C to the first row of channel 2 with the selected instrument. The shell takes an undo snapshot and updates the event grid. `Timeline` publishes the replacement song data. The audio callback reads it at a buffer boundary. A change to a row that has already played will be audible the next time the sequencer reaches it.

The sequencer chooses a pattern row per channel. A live Session Grid pattern takes priority, then a pattern clip in the active arrangement, then the order list. Audio and MIDI clip events and recorded take regions have their own dispatch paths. The [row-selection diagram](../ARCHITECTURE.md#playback-priority-chain) shows where they meet.

## When can the old data go away?

Swapping a pointer lets a new callback find the replacement song. An earlier callback may still hold the previous pointer. ToooT increments an epoch counter on entry and exit. The publisher stamps retired objects after the exchange, and the main thread checks the epoch before reclaiming them. Loading a song follows the same ordering for the old event storage.

The queue has finite capacity and a retry limit. A stalled callback is an important edge case. Offline rendering needs a different lifetime strategy because it can run across many ordinary callback periods. The [snapshot notes](../ARCHITECTURE.md#snapshot-lifecycle) describe those trade-offs.

## A MIDI bug that passed the build

The hosted-instrument input handler was created inside a main-actor method. CoreMIDI called it on its own thread, and Swift trapped on the first message. The fix was to construct the callback in a nonisolated function. The regression test invokes it from a background thread. That detail matters more than a successful build when testing a callback.

The same distinction between producers matters for routing. A sequenced event identifies a tracker channel and a position inside the buffer. A mirrored physical input event arrives without that tracker address. The wrapper groups the resulting events into separate lists for each music device.

## What reaches the WAV?

The live audio host adds instrument output and bus effects after the engine has rendered its dry signal. Offline export calls the engine directly. That distinction explains how an engine comparison can pass while a hosted part disappears from the exported file.

The test harness uses the same synthetic project and block sizes on three paths. It compares the live engine with serial offline rendering and allows a small floating-point difference for concurrent summation. Separate tests check bus gain and the metronome and limiter switches. I still listen to the resulting file, especially when a session uses hosted plugins.

[Build ToooT](../../README.md#build-and-run) · [Compare the signal paths](../PLUGINS.md#live-and-offline-routing) · [Run the checks](../VERIFICATION.md)
