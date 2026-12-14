#!/bin/bash
# Builds build/MicMeter.app.
# To sign with a certificate: CODESIGN_IDENTITY="Apple Development: ..." ./build.sh
set -euo pipefail
cd "$(dirname "$0")"

APP="build/MicMeter.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
	Sources/*.swift -o "$APP/Contents/MacOS/MicMeter"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign "${CODESIGN_IDENTITY:--}" "$APP"

echo "built $APP"
