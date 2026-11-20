"""Loading embedding sequences and turning them into labelled 16-embedding windows / streaming scores."""
from __future__ import annotations

import glob
import os

import numpy as np

import features as F

W = F.N_EMB
SR = F.SR
END = np.array([F.emb_end_sample(i) for i in range(20000)], np.int64)   # end sample of embedding i in a stream


class Streams:
    """Concatenated embeddings + per-stream (start, len) and optional metadata."""

    def __init__(self, emb, start, length, meta=None, name=""):
        self.emb = emb
        self.start = np.asarray(start, np.int64)
        self.len = np.asarray(length, np.int64)
        self.meta = meta or {}
        self.name = name

    @staticmethod
    def real(path_prefix):
        e = np.load(path_prefix + ".emb.npy", mmap_mode="r")
        idx = np.load(path_prefix + ".idx.npy")
        return Streams(np.asarray(e), idx[:, 0], idx[:, 1], name=os.path.basename(path_prefix))

    @staticmethod
    def tts(feat_dir, split):
        e = np.load(os.path.join(feat_dir, f"tts_{split}.emb.npy"))
        m = dict(np.load(os.path.join(feat_dir, f"tts_{split}.meta.npz")))
        return Streams(e, m.pop("start"), m.pop("len"), m, name=f"tts_{split}")

    def subset(self, mask):
        mask = np.asarray(mask)
        return Streams(self.emb, self.start[mask], self.len[mask], {k: v[mask] for k, v in self.meta.items()}, self.name)

    def hours(self):
        return float(self.len.sum()) * F.CHUNK / SR / 3600

    def window_ends(self, which=None):
        """Global index of the last embedding of every complete window (optionally only some streams)."""
        sel = range(len(self.start)) if which is None else which
        out = [self.start[i] + np.arange(W - 1, self.len[i]) for i in sel if self.len[i] >= W]
        return np.concatenate(out) if out else np.zeros(0, np.int64)

    def windows(self, ends):
        idx = np.asarray(ends)[:, None] + np.arange(-W + 1, 1)[None, :]
        return self.emb[idx]


def positive_ends(s: Streams, lo_s=-0.08, hi_s=0.32, neg_frac=0.35):
    """For TTS positive streams: (pos_ends, pos_kind, neg_ends)."""
    pe, pk, ne = [], [], []
    for i in np.nonzero(np.isin(s.meta["kind"], [1, 2]))[0]:
        n = s.len[i]
        if n < W:
            continue
        ends = END[W - 1:n]
        loc = np.arange(W - 1, n)
        ws, we = s.meta["word_start"][i], s.meta["word_end"][i]
        p = loc[(ends >= we + lo_s * SR) & (ends <= we + hi_s * SR)]
        q = loc[ends <= ws + neg_frac * (we - ws)]
        pe.append(s.start[i] + p)
        pk.append(np.full(len(p), s.meta["kind"][i]))
        ne.append(s.start[i] + q)
    return np.concatenate(pe), np.concatenate(pk), np.concatenate(ne)


def score_streams(score_fn, s: Streams, which=None, batch=8192):
    """Runs the head over every window of the chosen streams. Returns list of (stream_idx, scores [n,2])."""
    sel = list(range(len(s.start))) if which is None else list(which)
    ends = s.window_ends(sel)
    out = np.zeros((len(ends), 2), np.float32)
    for i in range(0, len(ends), batch):
        out[i:i + batch] = score_fn(s.windows(ends[i:i + batch]))
    res, k = [], 0
    for i in sel:
        n = max(0, s.len[i] - W + 1)
        res.append((i, out[k:k + n]))
        k += n
    return res


def smooth(x, k):
    if k <= 1:
        return x
    c = np.cumsum(np.vstack([np.zeros((1, x.shape[1])), x]), axis=0)
    out = np.empty_like(x)
    for i in range(len(x)):
        j = max(0, i - k + 1)
        out[i] = (c[i + 1] - c[j]) / (i + 1 - j)
    return out


def triggers(sc, t_omi, t_hey, refractory=19, omi_on=True, hey_on=True):
    """Indices (window positions) where the detector fires, with refractory in 80 ms steps."""
    fire = np.zeros(len(sc), bool)
    if hey_on:
        fire |= sc[:, 1] >= t_hey
    if omi_on:
        fire |= sc[:, 0] >= t_omi
    out, last = [], -10 ** 9
    for i in np.nonzero(fire)[0]:
        if i - last >= refractory:
            out.append(i)
            last = i
    return out
