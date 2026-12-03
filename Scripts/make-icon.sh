#!/bin/bash
# Regenerates Resources/AppIcon.icns from Resources/AppIcon.icon, the Icon Composer document
# the app is built with. The .icns is only a fallback for builds without Xcode's actool.
set -euo pipefail
cd "$(dirname "$0")/.."

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
xcrun actool Resources/AppIcon.icon --compile "$WORK" --platform macosx \
    --minimum-deployment-target 26.0 --app-icon AppIcon \
    --output-partial-info-plist "$WORK/icon.plist" >/dev/null
cp "$WORK/AppIcon.icns" Resources/AppIcon.icns
echo "Wrote Resources/AppIcon.icns"
