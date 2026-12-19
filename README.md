# EldaCall

A personal on-device voice call app for iPhone (iOS 18+).

- Ears: Haas-ja v1.5 (Core ML, int8), bundled with the app.
- Voice: Irodori-TTS v5 (Core ML). The model downloads in-app on first launch.
- The reference voice is **not** bundled and is not in this repository:
  it is registered once from the Files app on first launch.

Builds run on GitHub Actions (macOS runner): the workflow checks out the
Haas-ASR and irodori-tts-coreml forks next to this repository, converts the
Haas model, generates the Xcode project with XcodeGen, and publishes an
unsigned IPA to Releases. Sign the IPA (e.g. with Sideloadly) to install it.
