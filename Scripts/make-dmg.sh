#!/bin/zsh
# Packs build/release/Nument.app into build/Nument-<version>.dmg (volume "Nument", drag-to-Applications layout).
set -euo pipefail
ROOT=${0:A:h:h}
cd "$ROOT"
[ -d build/release/Nument.app ] || ./Scripts/bundle.sh release
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" build/release/Nument.app/Contents/Info.plist)
STAGE=$(mktemp -d)
ditto build/release/Nument.app "$STAGE/Nument.app"
[ -f docs/testing-week.md ] && cp docs/testing-week.md "$STAGE/Read me first.md"
DMG="build/Nument-$VERSION.dmg"
rm -f "$DMG"
if [ -x .build/dmgvenv/bin/dmgbuild ] && [ -f Packaging/dmg/background.tiff ]; then
  # Designed install window (background, icon positions, no toolbar): dmgbuild writes the Finder layout itself.
  README=""; [ -f "$STAGE/Read me first.md" ] && README="$STAGE/Read me first.md"
  .build/dmgvenv/bin/dmgbuild -s Packaging/dmg/settings.py -D app="$STAGE/Nument.app" -D readme="$README" \
      -D here="$ROOT/Packaging/dmg" "Nument" "$DMG" >/dev/null
else
  ln -s /Applications "$STAGE/Applications"
  hdiutil create -volname "Nument" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
fi
rm -rf "$STAGE"
echo "$DMG"
