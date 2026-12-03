# Contributing to Sweep

Use an Apple Silicon Mac with an Xcode toolchain that includes Swift 6 and the macOS SDK. Run these commands from the repository root.

```sh
swift build
swift test
SWEEP_TEST_HEADLESS=1 swift test
```

The tests create temporary fixtures under `/private/tmp/sweep-test-*` for files, apps, and startup configurations. GUI integration checks use a logged-in macOS desktop session when available. The headless setting exercises kernel process matching with spawned fixture processes and simulates workspace registrations where needed. CI uses this setting.

To review the interface and confirmation lists without applying cleanup operations, build the app and open a separate instance in read-only mode.

```sh
SWEEP_SIGN_IDENTITY=- ./scripts/build-app.sh
open -n dist/Sweep.app --args --read-only
```

Keep cleanup and startup tests inside the fixture directories. Check that file moves still require confirmation and use the macOS Trash. Open a pull request describing the behavior that changed and the checks you ran. Keep both README versions in sync and use synthetic files and paths in reports or screenshots.

[中文使用指南](README.md) · [English guide](README.en.md)
