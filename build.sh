#!/bin/bash
# Builds a Release copy of the app at build/MicMeter.app.
# To sign with a certificate: CODESIGN_IDENTITY="Apple Development: ..." ./build.sh
# Leaves out the base entitlements, which let a debugger attach, as the App Store version does.
set -euo pipefail
cd "$(dirname "$0")"

xcodebuild -project MicMeter.xcodeproj -scheme MicMeter -configuration Release \
	-destination "generic/platform=macOS" -derivedDataPath build/DerivedData \
	CODE_SIGN_IDENTITY="${CODESIGN_IDENTITY:--}" \
	CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
	build -quiet

rm -rf build/MicMeter.app
cp -R build/DerivedData/Build/Products/Release/MicMeter.app build/MicMeter.app
echo "built build/MicMeter.app"
