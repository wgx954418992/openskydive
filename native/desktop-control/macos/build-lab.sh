#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."
export MACOSX_DEPLOYMENT_TARGET=14.0
export CARGO_TARGET_DIR="$PWD/target"
cargo build --locked --release -p myb-desktop-control --example cursor_lab --features lab
app="$CARGO_TARGET_DIR/Pointer Lab.app"
mkdir -p "$app/Contents/MacOS"
install -m 755 "$CARGO_TARGET_DIR/release/examples/cursor_lab" "$app/Contents/MacOS/PointerLab"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.mayoubang.desktop-control.lab</string>
    <key>CFBundleName</key><string>Pointer Lab</string>
    <key>CFBundleExecutable</key><string>PointerLab</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleLocalizations</key><array><string>zh-Hans</string><string>en</string></array>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
