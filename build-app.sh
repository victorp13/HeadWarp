#!/bin/bash
# Builds HeadWarp.app in ./build and signs it.
set -euo pipefail
cd "$(dirname "$0")"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
swift build -c release

APP=build/HeadWarp.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/HeadWarp" "$APP/Contents/MacOS/HeadWarp"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# A real certificate keeps Camera/Accessibility grants valid across rebuilds.
# Ad-hoc signing ("-") works, but macOS will ask for Accessibility again after each rebuild.
IDENTITY="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Apple Development/ && !/REVOKED/ && !found {print $2; found=1}')}"
codesign --force --sign "${IDENTITY:--}" "$APP"
echo "Built $APP (signed with ${IDENTITY:-ad-hoc})"
