# Sweep

A native macOS cleaner and app uninstaller. Review what takes up space before choosing which files to move to the Trash. The interface uses SwiftUI, with C and Objective-C components for directory traversal, file identification, and process inspection. [简体中文](README.md)

[![Download source ZIP](https://img.shields.io/badge/Download-Source%20ZIP-0071E3?logo=github)](https://github.com/huangzhuonan000-jpg/Sweep/archive/refs/heads/main.zip) [![CI](https://github.com/huangzhuonan000-jpg/Sweep/actions/workflows/ci.yml/badge.svg)](https://github.com/huangzhuonan000-jpg/Sweep/actions/workflows/ci.yml) ![macOS 14+](https://img.shields.io/badge/macOS-14%2B-495466) ![Apple Silicon](https://img.shields.io/badge/Apple-Silicon-495466) [![MIT](https://img.shields.io/badge/License-MIT-247747)](LICENSE)

## Screenshots

The app interface is in Simplified Chinese. These screenshots use Sweep’s actual interface components with synthetic demo data.

[![Disk check showing capacity, recommended reclaimable space, caches to review, and protection groups](docs/images/health-overview.png)](docs/images/health-overview.png)

**Disk check.** The green section shows recommended cleanup items. Browser web caches and old installers in the amber section need individual review.

| App uninstall | Large files |
| --- | --- |
| [![The app list shows running process counts and the related-file detail shows a locked item and uninstall controls](docs/images/app-uninstall.png)](docs/images/app-uninstall.png) | [![Large-file view showing size by category, scan scope, size threshold, and selectable files](docs/images/large-files.png)](docs/images/large-files.png) |
| Review running status, verified related files, and locked items before choosing what goes to the Trash. The image shows the list and detail sheet side by side for readability. | Filter by size, scope, and type to see which files take up the most space. |

## Safe cleanup workflow

```mermaid
flowchart LR
    A["Scan and verify ownership"] --> B["Apply safety checks<br/>Lock system files, documents, and credentials"]
    B --> C["Confirm the items individually"]
    C --> D["Move to Trash with macOS<br/>Put Back before emptying the Trash"]
```

## Features and safety boundaries

| Module | What it does | Safety boundary |
| --- | --- | --- |
| Disk check | Browse caches, old logs, and old installers in Downloads by category. Preview paths and estimated reclaimable space. | Browser web caches are opt-in. Login data and bookmarks are protected. |
| App uninstall | Choose an app from the list or drop a local `.app` from a supported location. Select the app itself and verified app data separately. | Save your work before confirming a quit or forcing verified processes to stop, including background helpers with no Dock icon. |
| Orphaned files | Review possible leftovers from uninstalled apps. | Check each path and its ownership. Shared files and files whose ownership cannot be verified are kept. |
| Large files | Filter by size and type in Downloads or unprotected areas of your home folder. | Check which files you still need and verify backups before moving anything. |
| Startup items | View personal and system-level third-party LaunchAgents and LaunchDaemons. Back up the original configuration to disable an item, then restore it in Sweep. | System-level changes require administrator confirmation. Use macOS System Settings for other login items. |
| Read-only preview | Use `--read-only` to browse scan results and confirmation lists. | File moves, process termination, startup changes, and writes to scan records are disabled. |

## Requirements and build

Sweep runs on Apple Silicon Macs with macOS 14 or later. Building from source requires an Xcode toolchain with Swift 6, the macOS SDK, and Python 3.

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
