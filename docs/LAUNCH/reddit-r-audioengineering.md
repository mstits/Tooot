# r/audioengineering draft

**ToooT, an open-source macOS tracker with LUFS metering and a render comparison suite**

I’m working on [ToooT](https://github.com/mstits/Tooot), a Swift 6 tracker with a piano roll, sends, a session grid and offline WAV export. I’d like feedback from people who compare the mix they monitor against the files they deliver.

The engine measures loudness, true peak and stereo correlation. File ▸ Export Master WAV writes a raw mix. The shell command `export master spotify` adds a −14 LUFS goal, a −1 dBTP ceiling and dither. The peak limit can keep the result below the loudness goal.

There are important differences between the two paths. Live playback includes hosted instruments and bus effects. The offline engine omits those processors, uses its own mute and solo masks and follows the click switch. I’ve documented the [routing](../PLUGINS.md#live-and-offline-routing) and the [engine comparison tests](../VERIFICATION.md).

If you try it, I’d especially appreciate a report with the sample rate, which inserts were active, and whether you heard the difference on internal sounds or hosted instruments.
