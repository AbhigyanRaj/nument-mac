#!/bin/zsh
# Builds Nument with SwiftPM and wraps it into build/<config>/Nument.app (Sparkle embedded), then signs it.
# Usage: Scripts/bundle.sh [debug|release]
set -euo pipefail
CONFIG=${1:-debug}
ROOT=${0:A:h:h}
cd "$ROOT"
swift build -c "$CONFIG" -j ${OMI_JOBS:-2} --product Omi
swift build -c "$CONFIG" -j ${OMI_JOBS:-2} --product omi-native-host
BIN=$(swift build -c "$CONFIG" --show-bin-path)
APP="build/$CONFIG/Nument.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
# The SwiftPM product is still called Omi; inside the bundle the executable is Nument (CFBundleExecutable).
cp "$BIN/Omi" "$APP/Contents/MacOS/Nument"
cp "$BIN/omi-native-host" "$APP/Contents/Helpers/omi-native-host"
cp App/Info.plist "$APP/Contents/Info.plist"
# Login item + crash restart (SMAppService.agent).
mkdir -p "$APP/Contents/Library/LaunchAgents"
cp App/LaunchAgents/*.plist "$APP/Contents/Library/LaunchAgents/"
# App resources (fonts, earcons, lexicons, prompts…) and SwiftPM resource bundles.
[ -d App/Resources ] && rsync -a --exclude '.keep' App/Resources/ "$APP/Contents/Resources/"
for b in "$BIN"/*.bundle(N); do cp -R "$b" "$APP/Contents/Resources/"; done
# Release builds must be complete: a fresh Mac has none of the developer's files.
REQUIRE_ALL=0; [ "${CONFIG:-}" = "release" ] && REQUIRE_ALL=1
missing() { if [ $REQUIRE_ALL = 1 ]; then echo "error: $1" >&2; exit 1; else echo "note: $1"; fi; }
# Chrome extension (loaded unpacked from a stable copy the app makes in Application Support).
if [ -d Extension/chrome/dist ]; then ditto Extension/chrome/dist "$APP/Contents/Resources/ChromeExtension"
else missing "Extension/chrome/dist missing (cd Extension/chrome && bun run build)"; fi
# Default voice (Phonon, 163 MB): not packed by default. The app downloads it on first launch (ModelProvisioner,
# GitHub release models-1), which keeps the DMG ~45 MB. OMI_BUNDLE_PHONON=1 packs it in (offline dev builds).
if [ "${OMI_BUNDLE_PHONON:-0}" = "1" ]; then
  PHONON_SRC=${OMI_PHONON_SRC:-"$HOME/Library/Application Support/Nument/models/phonon-31m-en"}
  # A developer Mac that ran the pre-Nument Omi build has the voice there instead.
  [ -f "$PHONON_SRC/bundle.json" ] || [ -n "${OMI_PHONON_SRC:-}" ] || PHONON_SRC="$HOME/Library/Application Support/Omi/models/phonon-31m-en"
  if [ -f "$PHONON_SRC/bundle.json" ]; then
    mkdir -p "$APP/Contents/Resources/Models/phonon-31m-en"
    python3 - "$PHONON_SRC" "$APP/Contents/Resources/Models/phonon-31m-en" <<'PY'
import json, os, shutil, sys
src, dst = sys.argv[1], sys.argv[2]
for f in json.load(open(os.path.join(src, "bundle.json")))["files"]:
    s, d = os.path.join(src, f["path"]), os.path.join(dst, f["path"])
    os.makedirs(os.path.dirname(d), exist_ok=True)
    shutil.copy2(s, d)
shutil.copy2(os.path.join(src, "bundle.json"), os.path.join(dst, "bundle.json"))
PY
  else missing "Phonon voice bundle not found at $PHONON_SRC (set OMI_PHONON_SRC)"; fi
fi
# Qwen3-ASR engine (transcribe.cpp), dlopened by OmiASR/QwenGGUF.swift. Built by Scripts/build-qwen-asr.sh.
QWEN_LIB=build/qwen-asr/lib
if [ -f "$QWEN_LIB/libtranscribe.dylib" ]; then
  cp "$QWEN_LIB/libtranscribe.dylib" "$APP/Contents/Frameworks/"
  cp "$QWEN_LIB"/LICENSE.*(N) "$APP/Contents/Resources/" 2>/dev/null || true
else
  missing "$QWEN_LIB/libtranscribe.dylib missing (Scripts/build-qwen-asr.sh); local final ASR disabled"
fi
# Sparkle (in-app updates): SwiftPM puts the framework next to the binary; the app loads it from
# Contents/Frameworks through @rpath.
SPARKLE="$BIN/Sparkle.framework"
[ -d "$SPARKLE" ] || SPARKLE=$(find .build/artifacts -path "*macos-arm64*/Sparkle.framework" -maxdepth 6 -type d 2>/dev/null | head -1)
if [ -n "$SPARKLE" ] && [ -d "$SPARKLE" ]; then
  ditto "$SPARKLE" "$APP/Contents/Frameworks/Sparkle.framework"
  if ! otool -l "$APP/Contents/MacOS/Nument" | grep -q "@executable_path/../Frameworks"; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/Nument"
  fi
else
  echo "error: Sparkle.framework not found (swift package resolve)" >&2; exit 1
fi
NAME=${OMI_SIGN_IDENTITY:-"Omi Local Signing"}
# Untrusted self-signed identities still sign fine; the designated requirement pins the cert hash.
IDENTITY=$(security find-identity -p codesigning | grep "\"$NAME\"" | head -1 | awk '{print $2}')
if [ -n "$IDENTITY" ]; then
  for lib in "$APP"/Contents/Frameworks/*.dylib(N); do
    codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$lib"
  done
  # Sparkle's helpers inside out (Sparkle's documented order), then the framework, all with our identity.
  SFW="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
  codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$SFW/XPCServices/Installer.xpc"
  codesign --force --options runtime --timestamp=none --preserve-metadata=entitlements --sign "$IDENTITY" "$SFW/XPCServices/Downloader.xpc"
  codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$SFW/Autoupdate"
  codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$SFW/Updater.app"
  codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$APP/Contents/Frameworks/Sparkle.framework"
  codesign --force --options runtime --timestamp=none -i com.nument.app.native-host --sign "$IDENTITY" "$APP/Contents/Helpers/omi-native-host"
  codesign --force --options runtime --timestamp=none --entitlements App/Omi.entitlements --sign "$IDENTITY" "$APP"
else
  echo "warning: signing identity '$IDENTITY' not found; ad-hoc signing (permissions reset on every build)"
  codesign --force --deep --sign - --entitlements App/Omi.entitlements "$APP"
fi
echo "$APP"
