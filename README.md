<p align="center">
  <img src=".github/assets/macstt-icon.png" alt="" width="128">
</p>

# macSTT

`macSTT` is a macOS-native speech-to-text app for dictation. It listens for a configured trigger, captures microphone audio, runs local speech-to-text, and types the final transcript at the current cursor location.

<p align="center">
  <img src=".github/assets/macstt-settings.png" alt="macSTT settings window in light and dark appearance" width="824">
</p>

## Why It Matters

- Native macOS app instead of a browser-based dictation flow
- Local model lifecycle with visible readiness and download state
- Release pipeline that builds, notarizes, signs, and publishes a DMG

## Download

[Download the latest macSTT release](https://github.com/itsklimov/macSTT/releases/latest/download/macSTT.dmg)

Released builds install as a standard `.app` bundle and update themselves with Sparkle:

- A new version is downloaded in the background and runs the next time the app starts. If an even newer one comes out first, it takes its place.
- With `Update automatically` turned off in Settings, the app asks at launch before it installs the new version.
- `Settings` and the menu show the current state and can check for, or restart into, an update at any time.

## Quick Start

1. Download the latest DMG and move `macSTT.app` to `/Applications`.
2. Launch the app and allow the microphone and Accessibility, which lets it type into other apps.
3. Choose your shortcut. Settings show when the speech model is downloaded.
4. Put the cursor in any app, press the shortcut, speak, and press it again. `macSTT` types the text.

## Development Requirements

- macOS 15+
- Xcode 26+
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
- [Fastlane](https://fastlane.tools): `brew install fastlane`

## Development

```bash
# Build and run (kills any running instance first)
./run.sh

# Build only
swift build

# Run tests
swift test
```

Development builds run via `swift run` rather than a bundled `.app`.

`run.sh` will optionally codesign the debug binary if `CODE_SIGN_IDENTITY` is set:

```bash
CODE_SIGN_IDENTITY="Apple Development: Your Name (TEAMID)" ./run.sh
```

`Open at login` requires a bundled `.app`; in dev mode the control is shown but disabled.

## Runtime Notes

- Settings and the menu show the one thing to do next, such as `Press ⌃⌥S and speak` or `Allow access to start`.
- Models are stored under `~/Library/Application Support/macSTT/Models`. A failed download repeats on its own and continues where it stopped.
- A recording starts and ends at the moment you press the trigger, even when the Mac is busy.
- Logs are kept for six months in `~/Library/Logs/macSTT`, one file per month. They hold timings, devices, and errors, never what you said.
- The app needs microphone permission for capture.
- The app needs Accessibility permission to type transcriptions into other apps.

## Build a Local App Bundle

```bash
# Generate Xcode project + build signed .app
fastlane mac build
```

Output: `build/macSTT.app`

This path requires a local `DEVELOPMENT_TEAM` and a matching Developer ID signing identity. Sparkle is disabled for this local build path by default.

## Release Process

```bash
# Bump patch version, build, notarize, create DMG, publish to GitHub
fastlane mac release
```

This flow bumps the version in `project.yml`, builds a signed `.app`, notarizes it with Apple, creates a DMG, publishes to GitHub Releases, and updates the Sparkle appcast on the `gh-pages` branch.

Official release credentials are only needed for this path:
`DEVELOPMENT_TEAM`, `FASTLANE_USER`, `APPLE_ID`, `FASTLANE_APPLE_APPLICATION_SPECIFIC_PASSWORD`

The official Sparkle public key is committed in `fastlane/Fastfile` because it is not secret and is embedded in every release build. Set `SPARKLE_PUBLIC_ED_KEY` only when intentionally overriding it. Set `RELEASE_NOTES_FILE` to publish curated GitHub release notes instead of generated notes.

## License

Apache 2.0. See [LICENSE](LICENSE).
