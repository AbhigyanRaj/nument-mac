"""Parity fixture for the Swift tests: Python-side features and scores for a deterministic test signal.

usage: python -I make_fixtures.py <emb_onnx> <head.pt> <out.json>
The Swift test (WakeWordModelTests.parity) synthesises the same signal and compares.
"""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import torch

import features as F
from evaluate import load_head


def signal(n=40_000):
    t = np.arange(n, dtype=np.float64) / F.SR
    x = 0.25 * np.sin(2 * np.pi * (300 + 400 * t) * t) + 0.15 * np.sin(2 * np.pi * 1234 * t + 0.5) * (1 + np.sin(2 * np.pi * 3 * t))
    x += 0.05 * np.sin(2 * np.pi * 2900 * t) * (t > 1.0)
    return x.astype(np.float32)


def main():
    emb_onnx, head, out = sys.argv[1:4]
    x = signal()
    m = F.mel(x)
    e = F.Embedder(emb_onnx, threads=2).windows(m)
    _, fn = load_head(head)
    idx = np.arange(F.N_EMB - 1, len(e))
    w = e[idx[:, None] + np.arange(-F.N_EMB + 1, 1)[None, :]]
    sc = fn(w)
    json.dump({"samples": len(x), "mel_first3": m[:3].round(5).tolist(), "embedding_first": e[0].round(5).tolist(),
               "embedding_count": int(len(e)), "scores": sc.round(5).tolist()}, open(out, "w"))
    print("wrote", out, len(e), "embeddings", len(sc), "scores")


if __name__ == "__main__":
    main()
