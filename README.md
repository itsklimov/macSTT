<p align="center">
  <img src=".github/assets/itsstt.png" alt="itsSTT. You talk. Your Mac types." width="840">
</p>

# itsSTT: free voice typing for Mac

**You talk. Your Mac types.**

Press a key, say what you mean, press it again. Your words appear at the cursor, in whatever app you are in: a chat, an email, a document, a terminal.

The speech to text runs on your Mac. No account, no subscription, no cloud. Nothing you say leaves your computer.

**[Download itsSTT](https://github.com/itsklimov/itsstt/releases/latest/download/itsSTT.dmg)** for macOS 15 or newer

## Why you will like it

- **It is fast.** On an M2 Max, three and a half minutes of speech become text in 0.7 seconds.
- **It is private.** Your voice is never uploaded and never logged. After the first download of the speech model, it works without internet.
- **It works everywhere.** If you can type there, you can talk there.
- **It understands 25 languages.** Pick English for the best accuracy, or let it recognize 25 European languages by itself.
- **It starts when you press.** The recording begins and ends at the moment of the key press, even when your Mac is busy.
- **It stays out of the way.** Three letters in the menu bar, one small settings window, any key or mouse button as the shortcut.
- **It is free and open source.** Apache 2.0.

<p align="center">
  <img src=".github/assets/itsstt-settings.png" alt="itsSTT settings in light and dark appearance: shortcut, language, open at login, automatic updates" width="824">
</p>

## Start in a minute

1. [Download the DMG](https://github.com/itsklimov/itsstt/releases/latest/download/itsSTT.dmg) and move itsSTT to Applications.
2. Allow the microphone, so it can hear you, and Accessibility, so it can type for you.
3. Put the cursor anywhere, press `⌃⌥S`, talk, and press `⌃⌥S` again.

The speech model downloads by itself the first time. The wave in the settings window fills up while it does.

## Questions

**How do you say it?** "It's S-T-T." STT is short for speech to text, and that is all it does.

**Was this macSTT?** Yes. itsSTT is the new name of macSTT. Installed copies update to the new name by themselves and keep their permissions, settings, and speech model.

**Which model does it use?** NVIDIA Parakeet, through [FluidAudio](https://github.com/FluidInference/FluidAudio), on the Neural Engine.

**How does it update?** New versions download in the background and run the next time the app starts. Turn off `Update automatically` in the settings, and it asks first.

**What is stored on my Mac?** The speech models are in `~/Library/Application Support/itsSTT/Models`. Logs of the last six months are in `~/Library/Logs/itsSTT`. They hold timings, devices, and errors, never what you said.

## Build it yourself

You need macOS 15+ and Xcode 26+.

```bash
./run.sh       # build and run
swift test     # run the tests
```

`run.sh` signs the debug binary when `CODE_SIGN_IDENTITY` is set. `Open at login` needs a bundled app, so it is off in development builds.

To build a signed `build/itsSTT.app`, install [XcodeGen](https://github.com/yonaskolb/XcodeGen) and [Fastlane](https://fastlane.tools), set `DEVELOPMENT_TEAM`, and run `fastlane mac build`.

<details>
<summary>Release process</summary>

`fastlane mac release` bumps the version in `project.yml`, builds and notarizes the app, creates the DMG, publishes the GitHub release, and updates the Sparkle appcast on the `gh-pages` branch.

It needs `DEVELOPMENT_TEAM`, `FASTLANE_USER`, `APPLE_ID`, and `FASTLANE_APPLE_APPLICATION_SPECIFIC_PASSWORD`. Set `RELEASE_NOTES_FILE` to publish written notes instead of generated ones, and `SPARKLE_PUBLIC_ED_KEY` only to replace the public key in `fastlane/Fastfile`.

</details>

## License

Apache 2.0. See [LICENSE](LICENSE).
