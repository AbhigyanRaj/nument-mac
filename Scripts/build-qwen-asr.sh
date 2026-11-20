#!/bin/zsh
# Builds transcribe.cpp (MIT, github.com/handy-computer/transcribe.cpp; the GGUF engine Handy uses) into
# build/qwen-asr/lib/libtranscribe.dylib with Command Line Tools only. No Xcode: ggml's Metal shaders are
# embedded as source (GGML_METAL_EMBED_LIBRARY) and compiled by Metal at runtime on first model load.
#
# The Swift wrapper (OmiASR/QwenGGUF.swift) dlopens this dylib lazily, so `make test` and app builds work
# without it. Scripts/bundle.sh copies it into Omi.app/Contents/Frameworks when it exists.
#
# Usage: Scripts/build-qwen-asr.sh [--clean]
# Env:   OMI_BUILD_JOBS (default 2: 8 GB Mac), TRANSCRIBE_REF (default pinned tag below).
set -euo pipefail
ROOT=${0:A:h:h}
REF=${TRANSCRIBE_REF:-v0.4.2}
REF_COMMIT=275cd50d2c4104c204009a197ac091b9687668e5   # v0.4.2 (Handy main pins crate transcribe-cpp 0.4.2)
JOBS=${OMI_BUILD_JOBS:-2}
OUT="$ROOT/build/qwen-asr"
SRC="$OUT/transcribe.cpp"
BLD="$OUT/cmake"
HEADER_VENDORED="$ROOT/Packages/OmiCore/Sources/CTranscribe/include/transcribe.h"

[[ ${1:-} == --clean ]] && rm -rf "$BLD" "$OUT/lib"

# cmake/ninja: use installed ones, else run pinned PyPI builds through uvx (no system install).
if command -v cmake >/dev/null; then CMAKE=(cmake); else CMAKE=(uvx --from 'cmake==3.31.6' cmake); fi
if command -v ninja >/dev/null; then GEN=(-G Ninja)
elif command -v uvx >/dev/null; then
  NINJA_DIR="$OUT/tools"; mkdir -p "$NINJA_DIR"
  printf '#!/bin/sh\nexec uvx --from "ninja==1.11.1.4" ninja "$@"\n' > "$NINJA_DIR/ninja"; chmod +x "$NINJA_DIR/ninja"
  GEN=(-G Ninja -DCMAKE_MAKE_PROGRAM="$NINJA_DIR/ninja")
else GEN=(-G "Unix Makefiles"); fi

mkdir -p "$OUT"
if [[ ! -d "$SRC/.git" ]]; then
  git clone --depth 1 --branch "$REF" https://github.com/handy-computer/transcribe.cpp "$SRC"
fi
HEAD_COMMIT=$(git -C "$SRC" rev-parse HEAD)
if [[ $REF == v0.4.2 && $HEAD_COMMIT != "$REF_COMMIT" ]]; then
  echo "error: $SRC is at $HEAD_COMMIT, expected $REF_COMMIT ($REF). Delete it and re-run." >&2; exit 1
fi

"${CMAKE[@]}" -S "$SRC" -B "$BLD" "${GEN[@]}" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DTRANSCRIBE_BUILD_SHARED=OFF \
  -DTRANSCRIBE_BUILD_TESTS=OFF \
  -DTRANSCRIBE_BUILD_EXAMPLES=OFF \
  -DTRANSCRIBE_BUILD_TOOLS=OFF \
  -DTRANSCRIBE_INSTALL=OFF \
  -DTRANSCRIBE_USE_OPENMP=OFF -DGGML_OPENMP=OFF \
  -DTRANSCRIBE_METAL=ON -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON \
  -DGGML_NATIVE=ON -DGGML_CCACHE=OFF
"${CMAKE[@]}" --build "$BLD" --target transcribe --config Release --parallel "$JOBS"

# One dylib with every static archive force-loaded (keeps same-basename objects and the ObjC metadata of
# ggml-metal; see transcribe.cpp scripts/ci/build_xcframework.sh for why a dylib, not a static .a).
mkdir -p "$OUT/lib" "$OUT/include"
FORCE=()
for a in $(find "$BLD" \( -name 'libtranscribe.a' -o -name 'libggml*.a' \) | sort); do FORCE+=(-Wl,-force_load,"$a"); done
xcrun clang++ -dynamiclib -arch arm64 -mmacosx-version-min=14.0 "${FORCE[@]}" \
  -framework Foundation -framework Metal -framework MetalKit -framework Accelerate -lz \
  -install_name @rpath/libtranscribe.dylib -o "$OUT/lib/libtranscribe.dylib"
strip -x "$OUT/lib/libtranscribe.dylib"
codesign --force --sign - --timestamp=none "$OUT/lib/libtranscribe.dylib"

cp "$SRC/include/transcribe.h" "$OUT/include/"
cp "$SRC/LICENSE" "$OUT/lib/LICENSE.transcribe.cpp"
cp "$SRC/ggml/LICENSE" "$OUT/lib/LICENSE.ggml"
if ! cmp -s "$SRC/include/transcribe.h" "$HEADER_VENDORED"; then
  echo "warning: $HEADER_VENDORED differs from $REF's header; copy it over and rebuild OmiASR." >&2
fi
ls -lh "$OUT/lib/libtranscribe.dylib"
echo "transcribe.cpp $REF ($HEAD_COMMIT) -> $OUT/lib/libtranscribe.dylib"
