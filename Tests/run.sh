#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET=14.0
export CARGO_TARGET_DIR="$PWD/target"
sdk="$PWD/target/vendor/WebRTC.xcframework/macos-x86_64_arm64"
if [ ! -d "$sdk/WebRTC.framework" ]; then ./build.sh; fi
test=Loopback
if [ "${1:-}" = "--window" ]; then test=Window; fi
cargo test --locked --workspace
cargo build --release --locked -p openskydive-control
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" -parse-as-library \
    -F "$sdk" -framework WebRTC -Xlinker -rpath -Xlinker "$sdk" \
    -import-objc-header native/control.h -L "$CARGO_TARGET_DIR/release" -lopenskydive_control -framework Carbon -framework ApplicationServices -framework QuartzCore \
    Sources/Diagnostics.swift Sources/LiveProtocol.swift Sources/PointerOverlay.swift Sources/DesktopTool.swift Sources/Video.swift Sources/Peer.swift Sources/Control.swift Tests/"$test".swift -o target/"$test"
target/"$test"
