#!/bin/zsh
# Builds Omi with SwiftPM and wraps it into build/<config>/Omi.app, then signs it.
# Usage: Scripts/bundle.sh [debug|release]
set -euo pipefail
CONFIG=${1:-debug}
ROOT=${0:A:h:h}
cd "$ROOT"
swift build -c "$CONFIG" -j ${OMI_JOBS:-2} --product Omi
swift build -c "$CONFIG" -j ${OMI_JOBS:-2} --product omi-native-host
BIN=$(swift build -c "$CONFIG" --show-bin-path)
APP="build/$CONFIG/Omi.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"
cp "$BIN/Omi" "$APP/Contents/MacOS/Omi"
cp "$BIN/omi-native-host" "$APP/Contents/Helpers/omi-native-host"
cp App/Info.plist "$APP/Contents/Info.plist"
# Login item + crash restart (SMAppService.agent).
mkdir -p "$APP/Contents/Library/LaunchAgents"
cp App/LaunchAgents/*.plist "$APP/Contents/Library/LaunchAgents/"
# App resources (fonts, earcons, lexicons, prompts…) and SwiftPM resource bundles.
[ -d App/Resources ] && rsync -a --exclude '.keep' App/Resources/ "$APP/Contents/Resources/"
for b in "$BIN"/*.bundle(N); do cp -R "$b" "$APP/Contents/Resources/"; done
# Chrome extension (loaded unpacked from a stable copy the app makes in Application Support).
[ -d Extension/chrome/dist ] && ditto Extension/chrome/dist "$APP/Contents/Resources/ChromeExtension"
# Qwen3-ASR engine (transcribe.cpp), dlopened by OmiASR/QwenGGUF.swift. Built by Scripts/build-qwen-asr.sh.
QWEN_LIB=build/qwen-asr/lib
if [ -f "$QWEN_LIB/libtranscribe.dylib" ]; then
  mkdir -p "$APP/Contents/Frameworks"
  cp "$QWEN_LIB/libtranscribe.dylib" "$APP/Contents/Frameworks/"
  cp "$QWEN_LIB"/LICENSE.*(N) "$APP/Contents/Resources/" 2>/dev/null || true
else
  echo "note: $QWEN_LIB/libtranscribe.dylib missing (Scripts/build-qwen-asr.sh); local final ASR disabled"
fi
NAME=${OMI_SIGN_IDENTITY:-"Omi Local Signing"}
# Untrusted self-signed identities still sign fine; the designated requirement pins the cert hash.
IDENTITY=$(security find-identity -p codesigning | grep "\"$NAME\"" | head -1 | awk '{print $2}')
if [ -n "$IDENTITY" ]; then
  for lib in "$APP"/Contents/Frameworks/*.dylib(N); do
    codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$lib"
  done
  codesign --force --options runtime --timestamp=none -i com.voicely.omi.native-host --sign "$IDENTITY" "$APP/Contents/Helpers/omi-native-host"
  codesign --force --options runtime --timestamp=none --entitlements App/Omi.entitlements --sign "$IDENTITY" "$APP"
else
  echo "warning: signing identity '$IDENTITY' not found; ad-hoc signing (permissions reset on every build)"
  codesign --force --sign - --entitlements App/Omi.entitlements "$APP"
fi
echo "$APP"
