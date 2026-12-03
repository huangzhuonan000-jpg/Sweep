#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(pwd -P)
if [[ -L .build || -L dist ]]; then
    echo "Build output directories must not be symbolic links." >&2
    exit 1
fi
mkdir -p .build dist
stage=$(mktemp -d "$root/.build/sweep-package.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT

app="$stage/Sweep.app"
worker="$app/Contents/Helpers/SweepOperations"
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' scripts/Info.plist)
identity=${SWEEP_SIGN_IDENTITY:-}
if [[ -z "$identity" ]]; then
    identities=$(/usr/bin/security find-identity -v -p codesigning 2>/dev/null || true)
    identity=$(printf '%s\n' "$identities" | /usr/bin/awk '
        /"Developer ID Application:/ && !distribution { distribution = $2 }
        /"Apple Development:/ && !development { development = $2 }
        END { print distribution ? distribution : development }
    ')
    if [[ -z "$identity" ]]; then
        echo "No usable Apple signing identity found. Building with an ad-hoc signature."
        identity=-
    fi
fi

mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources" "$stage/AppIcon.iconset"
install -m 644 scripts/Info.plist "$app/Contents/Info.plist"

build=(/usr/bin/xcrun swift build -c release --arch arm64 --scratch-path "$stage/swift")
"${build[@]}" --product Sweep
products=$("${build[@]}" --show-bin-path)
install -m 755 "$products/Sweep" "$worker"
/usr/bin/codesign --force --sign "$identity" --timestamp=none --identifier "$bundle_id.operations" "$worker"
# Embed the hash of the final signed helper, including when it is signed ad hoc.
/usr/bin/shasum -a 256 "$worker" | /usr/bin/cut -d ' ' -f 1 | tr -d '\n' > "$stage/worker.sha256"
"${build[@]}" --product Sweep \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __sweep_digest -Xlinker "$stage/worker.sha256"
install -m 755 "$products/Sweep" "$app/Contents/MacOS/Sweep"

/usr/bin/xcrun swift scripts/draw-icon.swift assets/sweep-icon-master.png "$stage/AppIcon.iconset"
install -m 644 "$stage/AppIcon.iconset/icon_32x32@2x.png" "$app/Contents/Resources/Brand.png"
/usr/bin/iconutil -c icns "$stage/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
/usr/bin/codesign --force --sign "$identity" --timestamp=none "$app"
/usr/bin/codesign --verify --strict "$worker"
/usr/bin/codesign --verify --deep --strict "$app"
/usr/bin/lipo -verify_arch arm64 "$app/Contents/MacOS/Sweep"
/usr/bin/lipo -verify_arch arm64 "$worker"

# Atomically replace an earlier Sweep bundle after the new one passes verification.
/usr/bin/python3 - "$app" "$root/dist/Sweep.app" "$bundle_id" <<'PY'
import ctypes
import os
import plistlib
import sys
from pathlib import Path

source, destination = map(Path, sys.argv[1:3])
if destination.is_symlink():
    raise SystemExit("Output must not be a symbolic link.")
if not destination.exists():
    source.rename(destination)
else:
    info = destination / "Contents/Info.plist"
    if not info.is_file() or info.is_symlink() or info.parent.is_symlink():
        raise SystemExit("Output already exists and is not a Sweep bundle.")
    if plistlib.loads(info.read_bytes()).get("CFBundleIdentifier") != sys.argv[3]:
        raise SystemExit("Output already contains a different application.")
    rename_swap = 2
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.renamex_np(os.fsencode(source), os.fsencode(destination), rename_swap) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(destination))
PY
echo "Built dist/Sweep.app"
