#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/SwiftDown.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
INSTALL_PATH="/Applications/SwiftDown.app"
SUPPORT_DIR="$HOME/Library/Application Support/SwiftDown"
NATIVE_HOST_DIR="$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts"
FDM_MANIFEST="$NATIVE_HOST_DIR/org.freedownloadmanager.fdm5.cnh.json"
FDM_BACKUP="$SUPPORT_DIR/org.freedownloadmanager.fdm5.cnh.json.fdm-backup"

if [[ -z "${DEVELOPER_DIR:-}" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

echo "==> Preparing build directories..."
mkdir -p "$BUILD_DIR" "$MACOS_DIR" "$RESOURCES_DIR" "$SUPPORT_DIR"

echo "==> Generating AppIcon.icns..."
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET_DIR"
swift "$ROOT_DIR/Resources/generate_icon.swift" "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
rm -rf "$ICONSET_DIR"

echo "==> Copying Info.plist..."
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"

echo "==> Compiling SwiftDown.app..."
swiftc \
    -swift-version 5 \
    -O \
    -target arm64-apple-macosx14.0 \
    -framework AppKit \
    -framework SwiftUI \
    -framework Network \
    -framework UniformTypeIdentifiers \
    -framework Foundation \
    "$ROOT_DIR"/Sources/*.swift \
    -o "$MACOS_DIR/SwiftDown"

echo "==> Compiling FDM-compatible Chrome Native Messaging Host (swiftdown-native-host)..."
swiftc \
    -swift-version 5 \
    -O \
    -target arm64-apple-macosx14.0 \
    -framework Foundation \
    "$ROOT_DIR/NativeHost/main.swift" \
    -o "$MACOS_DIR/swiftdown-native-host"
chmod 755 "$MACOS_DIR/swiftdown-native-host"

MAC_TOOLS_ADHOC="${MAC_TOOLS_ADHOC:-${SWIFTDOWN_ADHOC:-0}}" \
    bash "$ROOT_DIR/sign-mac-app.sh" "$APP_BUNDLE" "$INSTALL_PATH" --helper swiftdown-native-host

echo "==> Installing to $INSTALL_PATH..."
"$ROOT_DIR/Scripts/install-bundle.sh" "$APP_BUNDLE" "$INSTALL_PATH"

echo "==> Wiring official Chrome FDM extension (org.freedownloadmanager.fdm5.cnh) to SwiftDown..."
mkdir -p "$NATIVE_HOST_DIR"
host_path="$INSTALL_PATH/Contents/MacOS/swiftdown-native-host"
if [[ -f "$FDM_MANIFEST" && "$(plutil -extract path raw "$FDM_MANIFEST" 2>/dev/null || true)" == "$host_path" ]]; then
    echo "==> Keeping existing SwiftDown native messaging manifest."
else
    if [[ -f "$FDM_MANIFEST" && ! -f "$FDM_BACKUP" ]]; then
        cp "$FDM_MANIFEST" "$FDM_BACKUP"
        echo "==> Backed up original FDM Native Host manifest to: $FDM_BACKUP"
    fi

    tmp_manifest="$(mktemp "$NATIVE_HOST_DIR/.swiftdown.XXXXXX")"
    trap 'rm -f "$tmp_manifest"' EXIT
    cat > "$tmp_manifest" <<EOF
{
  "allowed_origins": [
    "chrome-extension://ahmpjcflkgiildlgicmcieglgoilbfdp/",
    "chrome-extension://mdfcjfioplkdchnhcpcobaheocanedjg/"
  ],
  "description": "Free Download Manager (Handled by SwiftDown)",
  "name": "org.freedownloadmanager.fdm5.cnh",
  "path": "$host_path",
  "type": "stdio"
}
EOF
    mv -f "$tmp_manifest" "$FDM_MANIFEST"
    trap - EXIT
fi

if pgrep -x SwiftDown >/dev/null; then
    echo "==> Leaving SwiftDown running. The app will update on its next launch."
else
    open -g "$INSTALL_PATH" --args --background
fi
echo "==> Installed. Chrome will use the new host on its next native messaging connection."
