#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

swift build -c release
BIN=".build/release/LocalAI"
APP="LocalAI.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/LocalAI"
# Layered Icon Composer icon: Assets.car plus a fallback AppIcon.icns. Needs full Xcode 26+.
# Full paths, because its background helper can still be in the folder of an earlier build.
ICON_LOG="$PWD/.build/AppIcon.log"
if ! xcrun actool "$PWD/AppIcon.icon" --compile "$PWD/$APP/Contents/Resources" --app-icon AppIcon \
    --platform macosx --minimum-deployment-target 26.0 \
    --output-partial-info-plist "$PWD/.build/AppIcon-partial.plist" --errors --warnings --notices >"$ICON_LOG" 2>&1 \
    || [ ! -f "$APP/Contents/Resources/Assets.car" ]; then
    cat "$ICON_LOG" >&2
    echo "The app icon couldn't be built, so there is no usable app. Check that Xcode 26 or later is installed and selected, then run this again." >&2
    exit 1
fi

cat << 'PLIST' > "$APP/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>LocalAI</string>
    <key>CFBundleIdentifier</key>
    <string>com.localai.menubar</string>
    <key>CFBundleName</key>
    <string>Local AI</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.3.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
PLIST

# What the app needs to install and run models by itself. uv downloads Python and the listed packages.
UV_URL="https://files.pythonhosted.org/packages/f3/a7/a8d7b074798c7fb3b26b37584b8fe2e29df2ccdc24ce7902caab2a53edbf/uv-0.13.9-py3-none-macosx_11_0_arm64.whl"
UV_SHA="66c512266d633bef48384a1f53003f41f2a8e7b36fe6e7fbfd3e0fd52d96fa63"
UV_WHEEL=".build/uv-0.13.9.whl"
ENGINE="$APP/Contents/Resources/engine"
[ -f "$UV_WHEEL" ] || { curl -fsSL --retry 3 -o "$UV_WHEEL.part" "$UV_URL" && mv "$UV_WHEEL.part" "$UV_WHEEL"; }
if ! echo "$UV_SHA  $UV_WHEEL" | shasum -a 256 -c - >/dev/null; then
    rm -f "$UV_WHEEL"
    echo "The uv download doesn't match its checksum. Run this again; if it repeats, don't ship the build." >&2
    exit 1
fi
mkdir -p "$ENGINE"
unzip -qjo "$UV_WHEEL" '*/scripts/uv' '*/licenses/*' -d "$ENGINE"
chmod +x "$ENGINE/uv"
cp ../app/mlx_server.py ../app/jobs_server.py engine-requirements.txt "$ENGINE/"

codesign --force --deep --sign - "$APP"
echo "Built $(pwd)/$APP"
