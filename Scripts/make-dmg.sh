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
if [ -x .build/dmgvenv/bin/dmgbuild ] && [ -f Packaging/dmg/background.tiff ]; then
  # Designed install window (background, icon positions, no toolbar): dmgbuild writes the Finder layout itself.
  README=""; [ -f "$STAGE/Read me first.md" ] && README="$STAGE/Read me first.md"
  .build/dmgvenv/bin/dmgbuild -s Packaging/dmg/settings.py -D app="$STAGE/Omi.app" -D readme="$README" \
      -D here="$ROOT/Packaging/dmg" "Omi $VERSION" "$DMG" >/dev/null
else
  hdiutil create -volname "Omi $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
fi
rm -rf "$STAGE"
echo "$DMG"
