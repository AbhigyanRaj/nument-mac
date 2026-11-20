#!/bin/zsh
# Packs build/release/Omi.app into build/Omi-<version>.dmg (drag-to-Applications layout).
set -euo pipefail
ROOT=${0:A:h:h}
cd "$ROOT"
[ -d build/release/Omi.app ] || ./Scripts/bundle.sh release
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" build/release/Omi.app/Contents/Info.plist)
STAGE=$(mktemp -d)
ditto build/release/Omi.app "$STAGE/Omi.app"
ln -s /Applications "$STAGE/Applications"
[ -f docs/testing-week.md ] && cp docs/testing-week.md "$STAGE/Read me first.md"
DMG="build/Omi-$VERSION.dmg"
rm -f "$DMG"
hdiutil create -volname "Omi $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
echo "$DMG"
