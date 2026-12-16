#!/bin/bash
# Builds a Release copy of the app at build/MicMeter.app.
# To sign with a certificate: CODESIGN_IDENTITY="Apple Development: ..." ./build.sh
set -euo pipefail
cd "$(dirname "$0")"

xcodebuild -project MicMeter.xcodeproj -scheme MicMeter -configuration Release \
	-destination "generic/platform=macOS" -derivedDataPath build/DerivedData \
	CODE_SIGN_IDENTITY="${CODESIGN_IDENTITY:--}" \
	build -quiet

rm -rf build/MicMeter.app
cp -R build/DerivedData/Build/Products/Release/MicMeter.app build/MicMeter.app
echo "built build/MicMeter.app"
