"""Render TTS clips into realistic streams (context speech, rooms, noise, devices, gain) and embed them.

usage: python -I build_features.py <emb_onnx> <data_dir> <split> [--reps-pos N] [--reps-neg N] [--seed S]

Inputs : <data_dir>/jobs/*.jsonl, <data_dir>/tts/<engine>/<id>.wav, <data_dir>/feat/noise[_test]/*.npy,
         <data_dir>/feat/*.pool.npy (raw speech for context/babble: libri_train* for train, libri_test* for test)
Output : <data_dir>/feat/tts_<split>.emb.npy  float16 [N,96]  (all streams concatenated)
         <data_dir>/feat/tts_<split>.meta.npz  per stream: start, len, kind, word_start, word_end (samples),
                                               engine, voice, cond
Embedding i of a stream covers audio up to features.emb_end_sample(i).
For split=test every positive clip is rendered under 4 fixed conditions (clean, noisy, very_noisy, far).
"""
import glob
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
from scipy import signal

import augment as A
import features as F

KIND = {"omi": 1, "hey": 2, "hard": 0, "speech": 3}
CONDS = ["clean", "noisy", "very_noisy", "far"]
# Same sound as the wake word: no label is right, so these old jobs are skipped.
AMBIGUOUS = {"Oh, me?"}


def ctx_segment(pool, n, rng):
    if pool is None or len(pool) <= n or n <= 0:
        return np.zeros(max(0, n), np.float32)
    s = rng.integers(0, len(pool) - n)
    return np.array(pool[s:s + n], np.float32)


def render(x, positive, rng, pool, bank, cond=None):
    """Returns (audio, word_start, word_end)."""
    if rng.random() < 0.5:  # speed + pitch perturbation by resampling
        f = rng.uniform(0.9, 1.1)
        x = signal.resample(x, int(len(x) / f)).astype(np.float32)
    if cond is None:
        lvl = rng.uniform(-42, -12)
    elif cond == "far":
        lvl = rng.uniform(-44, -34)
    else:
        lvl = rng.uniform(-30, -16)
    x = A.set_level(x, lvl)
    pre_n = int(rng.uniform(1.3, 2.6) * F.SR)
    pre = np.zeros(pre_n, np.float32)
    if rng.random() < 0.5:  # someone was talking before (gap 0.1-0.9 s)
        gap = int(rng.uniform(0.1, 0.9) * F.SR)
        seg = ctx_segment(pool, pre_n - gap, rng)
        if seg.any():
            pre[: pre_n - gap] = A.set_level(seg, lvl + rng.uniform(-8, 4))
    suf_n = int(rng.uniform(0.6, 1.4) * F.SR)
    suf = np.zeros(suf_n, np.float32)
    if positive and rng.random() < 0.6:  # the command follows ("Hey Omi, open Slack")
        gap = int(rng.uniform(0.03, 0.4) * F.SR)
        seg = ctx_segment(pool, suf_n - gap, rng)
        if seg.any():
            suf[gap:] = A.set_level(seg, lvl + rng.uniform(-4, 3))
    a = np.concatenate([pre, x, suf])
    ws, we = pre_n, pre_n + len(x)
    rev = (cond == "far") or (cond is None and rng.random() < 0.35)
    if rev:
        a = A.reverb(a, rng)
    if cond is None and rng.random() < 0.35:
        a = A.colour(a, rng)
    if cond == "clean":
        snr = None
    elif cond == "noisy":
        snr = rng.uniform(10, 20)
    elif cond == "very_noisy":
        snr = rng.uniform(0, 10)
    elif cond == "far":
        snr = rng.uniform(12, 25)
    else:
        snr = rng.uniform(-3, 30) if rng.random() < 0.8 else None
    if snr is not None:
        noise, _ = bank.sample(len(a), rng)
        a = A.mix_noise(a, noise, snr, lvl)
    a = a + rng.standard_normal(len(a)).astype(np.float32) * 10 ** (rng.uniform(-80, -62) / 20)
    peak = np.abs(a).max()
    if peak > 0.99:
        a = a * (0.99 / peak)
    return a.astype(np.float32), ws, we


def main():
    emb_onnx, data_dir, split = sys.argv[1:4]
    opts = dict(zip(sys.argv[4::2], sys.argv[5::2]))
    reps_pos = int(opts.get("--reps-pos", 4 if split == "train" else 1))
    reps_neg = int(opts.get("--reps-neg", 2 if split == "train" else 1))
    rng = np.random.default_rng(int(opts.get("--seed", 1 if split == "train" else 2)))
    feat = os.path.join(data_dir, "feat")
    pools = sorted(glob.glob(os.path.join(feat, f"libri_{'train' if split == 'train' else 'test'}*.pool.npy")))
    pool = np.concatenate([np.load(p) for p in pools]) if pools else None
    babble = [pool[i:i + 30 * F.SR] for i in range(0, len(pool) - 30 * F.SR, 30 * F.SR)] if pool is not None else []
    bank = A.NoiseBank(os.path.join(feat, "noise" if split == "train" else "noise_test"), babble)
    print("pool", 0 if pool is None else len(pool) / F.SR / 60, "min; noise files", len(bank.real), flush=True)
    emb = F.Embedder(emb_onnx, threads=4)

    jobs = []
    for jp in sorted(glob.glob(os.path.join(data_dir, "jobs", "*.jsonl"))):
        jobs += [j for j in map(json.loads, open(jp, encoding="utf-8")) if j["split"] == split and j.get("text") not in AMBIGUOUS]
    jobs = [j for j in jobs if os.path.exists(os.path.join(data_dir, "tts", j["engine"], j["id"] + ".wav"))][::int(opts.get("--every", 1))]
    out_e, meta = [], {k: [] for k in ("start", "len", "kind", "word_start", "word_end", "engine", "voice", "cond")}
    pos = 0
    for n, j in enumerate(jobs):
        p = os.path.join(data_dir, "tts", j["engine"], j["id"] + ".wav")
        if not os.path.exists(p):
            continue
        x, _, _ = A.trim(A.load_wav(p))
        if len(x) < 1600 or len(x) > 12 * F.SR:
            continue
        positive = j["kind"] in ("omi", "hey")
        if split == "test":
            conds = CONDS if positive else [CONDS[n % 4]]
        else:
            conds = [None] * (reps_pos if positive else reps_neg)
        for c in conds:
            a, ws, we = render(x, positive, rng, pool, bank, c)
            e = emb.clip(a).astype(np.float16)
            out_e.append(e)
            for k, v in (("start", pos), ("len", len(e)), ("kind", KIND[j["kind"]]), ("word_start", ws),
                         ("word_end", we), ("engine", j["engine"]), ("voice", j["voice"]), ("cond", c or "aug")):
                meta[k].append(v)
            pos += len(e)
        if n % 500 == 0:
            print(f"{split} {n}/{len(jobs)} streams={len(meta['start'])}", flush=True)
    np.save(os.path.join(feat, f"tts_{split}.emb.npy"), np.concatenate(out_e))
    np.savez(os.path.join(feat, f"tts_{split}.meta.npz"), **{k: np.array(v) for k, v in meta.items()})
    print("done", split, len(meta["start"]), "streams", pos, "embeddings", flush=True)


if __name__ == "__main__":
    main()
