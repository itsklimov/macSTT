## Recording follows your key press

- A recording starts and ends at the moment you press the trigger, even when the Mac is busy. If the Mac is slow to react, anything said after the second press is left out.
- The microphone opens about twice as fast: roughly 50 ms after the press instead of about 100 ms. It is still only in use while you record.
- The trigger no longer waits for the rest of the app, and feedback sounds no longer hold up the recording.

## More reliable

- A failed model download repeats on its own and continues where it stopped. Before, it needed a restart.
- If a microphone stops delivering sound, macSTT opens it again.
- An accidental double press no longer types a stray "Yeah" or "Mm-hmm". You hear the error sound whenever nothing was typed.
- Quitting waits for the current transcription to be typed.

## Logs you can go back to

- macSTT now keeps six months of history in `~/Library/Logs/macSTT`, one file per month. It records timings, devices, permissions, updates, and crashes, never what you said.

## Updated libraries

- FluidAudio 0.18.8, Sparkle 2.11.2 with its security fixes, and swift-log 1.18.0. KeyboardShortcuts is gone.

**Before you update:** the Multilingual model needs one small extra file, so the first start after this update needs an internet connection. It takes a few seconds.

[View release on GitHub](https://github.com/itsklimov/macSTT/releases/tag/v0.1.15)
