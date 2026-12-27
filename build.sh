#!/bin/sh
set -eu
cd "$(dirname "$0")"
arch=$(uname -m)
output="${OPENSKY_OUTPUT_DIR:-$PWD/target}"
app="$output/OpenSkydive.app"
contents="$app/Contents"
vendor="$PWD/target/vendor"
version=150.0.0
expected=f9890492b0016e4c88ab20f07867b8b420054caedc8a692b2ec6ac041f3cf6b2
cached="$HOME/Library/Caches/org.swift.swiftpm/artifacts/https___github_com_stasel_WebRTC_releases_download_150_0_0_WebRTC_M150_xcframework_zip"
archive="$vendor/WebRTC-M150.xcframework.zip"
mkdir -p "$vendor" "$contents/MacOS" "$contents/Frameworks" "$contents/Resources"
if [ -f "$cached" ]; then
    archive="$cached"
elif [ ! -f "$archive" ]; then
    curl -fsSL --retry 2 "https://github.com/stasel/WebRTC/releases/download/$version/WebRTC-M150.xcframework.zip" -o "$archive.part"
    mv "$archive.part" "$archive"
fi
test "$(shasum -a 256 "$archive" | cut -d' ' -f1)" = "$expected" || { echo "Unexpected WebRTC checksum" >&2; exit 1; }
unzip -oq "$archive" 'WebRTC.xcframework/macos-x86_64_arm64/*' 'WebRTC.xcframework/LICENSE' -d "$vendor"
sdk="$vendor/WebRTC.xcframework/macos-x86_64_arm64"
cp "$vendor/WebRTC.xcframework/LICENSE" "$contents/Resources/WebRTC-LICENSE"
cp LICENSE "$contents/Resources/OpenSkydive-LICENSE"
ditto "$sdk/WebRTC.framework" "$contents/Frameworks/WebRTC.framework"
cp Resources/Info.plist "$contents/Info.plist"
cp Resources/OpenSkydive.icns "$contents/Resources/"
for bundle in Resources/*.lproj; do ditto "$bundle" "$contents/Resources/$(basename "$bundle")"; done
export MACOSX_DEPLOYMENT_TARGET=14.0
export CARGO_TARGET_DIR="$PWD/target"
cargo build --locked --release -p openskydive-control
xcrun swiftc -swift-version 5 -target "$arch-apple-macos14.0" -parse-as-library -O \
    -F "$sdk" -framework WebRTC -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' \
    -import-objc-header native/control.h -L "$CARGO_TARGET_DIR/release" -lopenskydive_control -framework Carbon -framework ApplicationServices -framework QuartzCore \
    Sources/*.swift -o "$contents/MacOS/OpenSkydive"
codesign --force -s - "$contents/Frameworks/WebRTC.framework"
codesign --force -s - "$app"
codesign --verify --deep --strict "$app"
ditto -c -k --keepParent "$app" "$output/OpenSkydive-macOS-$arch.zip"
printf '%s\n' "$app"
