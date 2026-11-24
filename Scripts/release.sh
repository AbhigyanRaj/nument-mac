#!/bin/zsh
# Makes a Nument tester release: bumps the version and build number, builds the release app, packs the DMG and
# signs it for Sparkle (EdDSA). Prints what the backend needs and the exact `npm run release` command. Uploads
# nothing.
#
# Usage: Scripts/release.sh [version]        e.g. Scripts/release.sh 1.0.1   (no version: bump the patch number)
#
# Sparkle signing key: ~/Library/Application Support/Nument-release/sparkle_ed_private.key (mode 0600, outside the
# repo; its public half is SUPublicEDKey in App/Info.plist). Override with NUMENT_SPARKLE_KEY=/path/to/key.
# Sparkle's tools (sign_update) are downloaded once into .build/sparkle-<version>/bin.
set -euo pipefail
ROOT=${0:A:h:h}
cd "$ROOT"
PLIST=App/Info.plist
SPARKLE_VERSION=2.10.1
KEY=${NUMENT_SPARKLE_KEY:-"$HOME/Library/Application Support/Nument-release/sparkle_ed_private.key"}
TOOLS=".build/sparkle-$SPARKLE_VERSION/bin"

[ -f "$KEY" ] || { echo "error: Sparkle private key not found at $KEY" >&2; exit 1; }
if [ ! -x "$TOOLS/sign_update" ]; then
  echo "downloading Sparkle $SPARKLE_VERSION tools…"
  mkdir -p ".build/sparkle-$SPARKLE_VERSION"
  curl -sSL -o ".build/sparkle-$SPARKLE_VERSION/sparkle.tar.xz" \
    "https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/Sparkle-$SPARKLE_VERSION.tar.xz"
  tar -xf ".build/sparkle-$SPARKLE_VERSION/sparkle.tar.xz" -C ".build/sparkle-$SPARKLE_VERSION"
fi

# 1. Version (CFBundleShortVersionString) and build (CFBundleVersion, always +1: Sparkle compares builds).
OLD_VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$PLIST")
OLD_BUILD=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$PLIST")
if [ $# -ge 1 ] && [ -n "$1" ]; then
  VERSION=$1
else
  VERSION=$(echo "$OLD_VERSION" | awk -F. '{ printf "%d.%d.%d", $1, $2, $3 + 1 }')
fi
BUILD=$((OLD_BUILD + 1))
/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $VERSION" "$PLIST"
/usr/libexec/PlistBuddy -c "Set CFBundleVersion $BUILD" "$PLIST"
echo "version $OLD_VERSION ($OLD_BUILD) → $VERSION ($BUILD)"

# 2. Release app (fresh bundle) and DMG.
OMI_JOBS=${OMI_JOBS:-2} ./Scripts/bundle.sh release >/dev/null
rm -rf build/release/Nument.app.dSYM 2>/dev/null || true
DMG=$(./Scripts/make-dmg.sh | tail -1)
[ -f "$DMG" ] || { echo "error: DMG not built" >&2; exit 1; }

# 3. Sparkle EdDSA signature of the DMG.
SIGNED=$("$TOOLS/sign_update" --ed-key-file "$KEY" "$DMG")
SIGNATURE=$(echo "$SIGNED" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')
LENGTH=$(stat -f%z "$DMG")
[ -n "$SIGNATURE" ] || { echo "error: sign_update gave no signature" >&2; exit 1; }
SHA256=$(shasum -a 256 "$DMG" | awk '{print $1}')
MIN_OS=$(/usr/libexec/PlistBuddy -c "Print LSMinimumSystemVersion" "$PLIST")

cat <<EOF

Nument $VERSION ($BUILD) is ready (not uploaded).
  dmg        $ROOT/$DMG
  version    $VERSION
  build      $BUILD
  length     $LENGTH
  signature  $SIGNATURE
  sha256     $SHA256
  minimumOS  $MIN_OS

Publish it from the backend repo:
  npm run release -- --version $VERSION --build $BUILD --file "$ROOT/$DMG" --length $LENGTH --signature "$SIGNATURE" --min-os $MIN_OS

Then commit the version bump here:  git commit -am "Version $VERSION ($BUILD)"
EOF
