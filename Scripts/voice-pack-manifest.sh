#!/bin/zsh
# Turns a voice-pack folder fetched by VoicePackDiscoveryTests into pinned, checksummed Swift file entries for
# Packages/OmiCore/Sources/OmiTTS/VoiceCatalog+Files.swift, and checks every file against Hugging Face first:
# LFS files by the server's SHA-256 (X-Linked-ETag) and size, small files by downloading and hashing them.
#
# Usage: Scripts/voice-pack-manifest.sh <pack-dir> <hf-repo> <revision> <local-prefix=remote-prefix>... [-x <regex>]
#   e.g. Scripts/voice-pack-manifest.sh /tmp/d/kokoro-82m FluidInference/kokoro-82m-coreml 51c0720… \
#          kokoro/= kokoro-82m-coreml/= -x 'ANE/af_bella\.bin$'
set -euo pipefail
dir=${1:?pack dir}; repo=${2:?repo}; rev=${3:?revision}; shift 3
maps=(); exclude='^$'
while (( $# )); do
  if [[ $1 == -x ]]; then exclude=$2; shift 2; else maps+=$1; shift; fi
done
tmp=$(mktemp -d); trap 'rm -rf $tmp' EXIT
cd $dir
for f in $(find . -type f ! -name .fluidaudio-revision ! -name .DS_Store | sed 's|^\./||' | sort); do
  [[ $f =~ $exclude ]] && continue
  remote=""
  for m in $maps; do
    lp=${m%%=*}; rp=${m#*=}
    if [[ $f == $lp* ]]; then remote=$rp${f#$lp}; break; fi
  done
  [[ -n $remote ]] || { print -u2 "no mapping for $f"; exit 1; }
  size=$(stat -f %z $f)
  sha=$(shasum -a 256 $f | cut -d' ' -f1)
  url="https://huggingface.co/$repo/resolve/$rev/$remote"
  head=$(curl -sfI "$url" | tr -d '\r')
  linked=$(print -r -- $head | awk -F': ' 'tolower($1)=="x-linked-etag"{gsub(/"/,"",$2); print $2}')
  if [[ ${#linked} == 64 ]]; then   # LFS: the etag is the SHA-256 (40 hex = a git blob id, not useful)
    lsize=$(print -r -- $head | awk -F': ' 'tolower($1)=="x-linked-size"{print $2}')
    [[ $linked == $sha && $lsize == $size ]] || { print -u2 "MISMATCH (lfs) $f: $linked/$lsize vs $sha/$size"; exit 1; }
  else
    curl -sfL -o $tmp/x "$url"
    rsha=$(shasum -a 256 $tmp/x | cut -d' ' -f1)
    [[ $rsha == $sha ]] || { print -u2 "MISMATCH $f: remote $rsha local $sha"; exit 1; }
  fi
  print "        .hf(repo, rev, \"$remote\", local: \"$f\", size: $size, sha256: \"$sha\"),"
done
