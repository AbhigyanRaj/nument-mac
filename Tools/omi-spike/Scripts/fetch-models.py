#!/usr/bin/env python3
"""Download the spike's Core ML models into speech-swift's cache layout
(<root>/qwen3-speech/models/<org>/<repo>/...), pinned to the revisions in docs/licences.md.
Usage: python3 -I fetch-models.py [root]   (default root: ~/Library/Application Support/Omi/models)
Then run omi-spike with QWEN3_CACHE_DIR=<root>."""
import fnmatch, json, os, sys, urllib.request

ROOT = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/Library/Application Support/Omi/models")
MODELS = {
    # repo: (revision, globs)
    "aufklarer/Qwen3-ASR-CoreML": ("8c6bc87b87856930b435550e94ce47de710ce4ed",
        ["config.json", "encoder.mlmodelc/*", "embedding.mlmodelc/*", "decoder_part1.mlmodelc/*", "decoder_part2.mlmodelc/*"]),
    "aufklarer/Qwen3-ASR-0.6B-MLX-4bit": ("main", ["vocab.json", "merges.txt", "tokenizer_config.json"]),
    "aufklarer/Silero-VAD-v6.2.1-CoreML": ("523876545a57961474fee9df913e833e130560b8", ["config.json", "silero_vad.mlmodelc/*"]),
    "aufklarer/Smart-Turn-v3.2-CoreML": ("75f069717f500947195fa1945c46ddb472559cff", ["*"]),
    "aufklarer/Kokoro-82M-CoreML": ("d21aa979562ed8c0f4ff6b9e64807cef8e7a38e4", ["*"]),
}

def main():
    only = os.environ.get("ONLY")
    for repo, (rev, globs) in MODELS.items():
        if only and only not in repo:
            continue
        info = json.load(urllib.request.urlopen(f"https://huggingface.co/api/models/{repo}/revision/{rev}?blobs=true"))
        dest = os.path.join(ROOT, "qwen3-speech", "models", repo)
        total = 0
        for s in info["siblings"]:
            name = s["rfilename"]
            if name.startswith(".") or not any(fnmatch.fnmatch(name, g) for g in globs):
                continue
            path = os.path.join(dest, name)
            size = s.get("size") or 0
            total += size
            if os.path.exists(path) and os.path.getsize(path) == size:
                continue
            os.makedirs(os.path.dirname(path), exist_ok=True)
            urllib.request.urlretrieve(f"https://huggingface.co/{repo}/resolve/{rev}/{name}", path + ".part")
            os.replace(path + ".part", path)
        print(f"{repo}@{rev[:8]}: {total / 1e6:.1f} MB -> {dest}", flush=True)

main()
