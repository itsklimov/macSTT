## Fixed

- A crash that could happen when a recording stopped.
- Recordings shorter than one second were silently dropped. They are now transcribed.
- The end of a phrase could be cut off. About 90 ms was lost on every stop, now it is under 10 ms.
- The menu and Settings could show an outdated status, for example "Loading Models" after models were ready.
- Switching language during a model download could block dictation or bring back the old model.
- Changing the microphone while recording now retries instead of leaving a dead recording.
- Pressing the trigger while the previous recording was still being transcribed did nothing. It now starts a new recording.

## Faster

- The microphone starts capturing in about 0.1 s instead of 0.25 s.
- Permissions are no longer checked every two seconds in the background once they are granted.

## Privacy

- Recognized text is no longer written to the system log.

[View release on GitHub](https://github.com/itsklimov/macSTT/releases/tag/v0.1.14)
