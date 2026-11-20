#!/bin/zsh
# MLX needs mlx.metallib next to the binary. Command Line Tools ship no Metal compiler, so instead of
# building it (speech-swift's `make build` needs Xcode's Metal toolchain) take the prebuilt one from the
# PyPI `mlx-metal` wheel whose version matches mlx-swift's MLX core (Source/Cmlx/mlx/mlx/version.h).
set -euo pipefail
VER=${1:-0.31.1}
CONFIG=${2:-release}
HERE=${0:A:h}/..
TMP=$(mktemp -d)
url=$(curl -s "https://pypi.org/pypi/mlx-metal/$VER/json" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print([u["url"] for u in d["urls"] if "macosx_26" in u["filename"]][0])')
curl -sL -o "$TMP/w.whl" "$url"
unzip -q -o "$TMP/w.whl" 'mlx/lib/mlx.metallib' -d "$TMP"
cp "$TMP/mlx/lib/mlx.metallib" "$HERE/.build/$CONFIG/mlx.metallib"
rm -rf "$TMP"
ls -la "$HERE/.build/$CONFIG/mlx.metallib"
