# Sweep

Sweep is a native macOS cleaner and app uninstaller. Review what takes up space, choose what to clean, and move confirmed files to the Trash. [简体中文](README.md)

The interface is built with SwiftUI, with C and Objective-C components for directory traversal, file identification, and process inspection.

## What it does

- **Disk check.** Review categories such as caches, old logs, and old installers in Downloads alongside their paths and estimated sizes. Browser web caches are opt-in.
- **App uninstall.** Pick an app from the list or drop a local `.app` from a supported location. Choose separately whether to remove the app itself and any files Sweep can verify belong to it. After saving your work, you can confirm quitting the app and forcibly stopping verified processes that remain running, including background helpers with no Dock icon.
- **Orphaned files.** Review possible leftovers from uninstalled apps and inspect their ownership and paths.
- **Large files.** See how large files are distributed in Downloads or unprotected areas of your home folder. Filter by size threshold and file type.
- **Startup items.** View personal and system-level third-party LaunchAgents and LaunchDaemons. Disable supported items by backing up their original configuration, then restore them in Sweep. Manage other login items in macOS System Settings.

## Requirements and build

Sweep runs on Apple Silicon Macs with macOS 14 or later. Building from source requires an Xcode toolchain with Swift 6, the macOS SDK, and Python 3. The app interface is currently in Simplified Chinese.

Run this command from the repository root. When it finishes, open `dist/Sweep.app` in Finder.

```sh
./scripts/build-app.sh
```

The script tries a valid local Developer ID Application or Apple Development signing identity and falls back to ad-hoc signing when neither is available. Set `SWEEP_SIGN_IDENTITY` to a certificate name or fingerprint, or force ad-hoc signing with the following command.

```sh
SWEEP_SIGN_IDENTITY=- ./scripts/build-app.sh
```

Features requiring administrator approval must run from the packaged `Sweep.app`. The build signs the helper and embeds its SHA-256 digest in the main executable. When macOS prompts for administrator credentials, Sweep verifies the helper's signature and digest. The helper supports ad-hoc signatures. The script produces a bundle for local use. Public distribution signing and Apple notarization are separate steps.

## Permissions

- **Full Disk Access.** To read protected locations such as app containers, add Sweep in **System Settings → Privacy & Security → Full Disk Access** and reopen it. Sweep marks items it cannot access.
- **Automation.** When a confirmed Trash move requires Finder's help, macOS may ask to let Sweep control Finder. Review this in **System Settings → Privacy & Security → Automation**.
- **App Management and administrator approval.** Protected third-party apps may require App Management permission. Changes to system-level third-party startup items and some file or process operations require separate administrator confirmation.

## Safety and disclaimer

Sweep lists files before cleaning or uninstalling. Once you confirm, macOS moves them to the Trash. While the files are still there, select them in Finder and choose **Put Back** to restore them. Save your work before stopping an app, and review system-level operations individually. Sweep protects core system files, Desktop, Documents, common browser login data, keys, Sweep itself, and external and network volumes.

To browse scans and confirmation lists in a separate read-only window, run the following from the repository root. This mode disables file moves, process termination, startup changes, and writes to Sweep's scan records.

```sh
open -n dist/Sweep.app --args --read-only
```

Scans, cleanup history, and startup backups stay on the Mac. User records are stored in `~/Library/Application Support/app.sweep.mac/`. History and scan snapshots may include local file paths. Sweep is provided as is under the MIT License. Review each list and back up important data, especially app data and system-level configuration.

## License

MIT, © 2026 Sweep contributors. [Full license](LICENSE)
