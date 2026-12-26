#!/bin/bash
set -euo pipefail

source_app="${1:?Expected signed SwiftDown.app}"
target="${2:?Expected installation path}"

check_bundle() {
    [[ -d "$1" && ! -L "$1" ]] &&
    [[ "$(plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist")" == com.personal.swiftdown ]] &&
    [[ -x "$1/Contents/MacOS/SwiftDown" && -x "$1/Contents/MacOS/swiftdown-native-host" ]]
}

check_bundle "$source_app" || { echo "Invalid SwiftDown source bundle" >&2; exit 1; }
if [[ -e "$target" || -L "$target" ]]; then
    check_bundle "$target" || { echo "Refusing to replace unrelated bundle at $target" >&2; exit 1; }
fi

# Copy to fresh inodes on the target volume. Chrome may still be using the old
# host over stdio, so never overwrite its mapped executable or signal its PID.
stage="$(mktemp -d "$(dirname "$target")/.SwiftDown.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
next="$stage/SwiftDown.app"
ditto "$source_app" "$next"
codesign --verify --deep --strict "$next"

swap() {
    swift - "$next" "$target" <<'SWIFT'
import Darwin
if renamex_np(CommandLine.arguments[1], CommandLine.arguments[2], UInt32(RENAME_SWAP)) != 0 {
    perror("SwiftDown bundle swap")
    exit(1)
}
SWIFT
}

if [[ -d "$target" ]]; then
    # A new native messaging connection always sees a complete app at the
    # manifest path, even if it arrives during the update.
    swap
    if ! codesign --verify --deep --strict "$target"; then
        swap || { trap - EXIT; echo "Previous app retained at $next" >&2; exit 1; }
        exit 1
    fi
else
    mv "$next" "$target"
fi
