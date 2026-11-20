"""Streaming evaluation of a trained head, operating-point selection and export for the app.

usage:
  python -I evaluate.py <data_dir> <head.pt> val  [--export <resources_dir>] [--smooth K]
  python -I evaluate.py <data_dir> <head.pt> test [--ops <WakeHead.json>] [--smooth K]

val : validation voices + validation real speech; prints FA/h-vs-threshold curves; with --export writes
      WakeHead.json (model card + operating table) and WakeHead.bin (float32 weights) for OmiWake.
test: held-out voices/engines (4 acoustic conditions), LibriSpeech test-clean/other, FLEURS Hindi test,
      held-out DEMAND rooms + synthetic music; reports recall, FA/h and latency at the exported thresholds.
"""
import glob
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import torch

import wakedata as D
from train import Head, is_val_voice

SENS = [0.0, 0.25, 0.5, 0.75, 1.0]
FA_TARGET = [0.05, 0.12, 0.25, 0.6, 1.5]   # per head, per hour of validation negatives


def load_head(path):
    ck = torch.load(path, weights_only=False)
    m = Head(ck["hidden"])
    m.load_state_dict(ck["state"])
    m.eval()

    def fn(x):
        with torch.no_grad():
            return torch.sigmoid(m(torch.from_numpy(np.asarray(x, np.float32)))).numpy()
    return m, fn


def stream_scores(fn, s, which, k):
    return [(i, D.smooth(sc, k)) for i, sc in D.score_streams(fn, s, which)]


def detections(scored, s, t_omi, t_hey, omi_on=True, hey_on=True):
    """Per positive stream: (detected, latency_ms, phrase_ok, early_fa)."""
    out = []
    for i, sc in scored:
        ws, we = s.meta["word_start"][i], s.meta["word_end"][i]
        ends = D.END[D.W - 1:D.W - 1 + len(sc)]
        trig = D.triggers(sc, t_omi, t_hey, omi_on=omi_on, hey_on=hey_on)
        hit = [j for j in trig if ws + 0.1 * D.SR <= ends[j] <= we + 0.6 * D.SR]
        early = [j for j in trig if ends[j] < ws + 0.1 * D.SR]
        if hit:
            j = hit[0]
            ok = (sc[j, 1] >= t_hey) == (s.meta["kind"][i] == 2) if hey_on else True
            out.append((True, (ends[j] - we) / D.SR * 1000, ok, bool(early)))
        else:
            out.append((False, np.nan, False, bool(early)))
    return out


def fa_count(scored, t_omi, t_hey, omi_on=True, hey_on=True):
    return sum(len(D.triggers(sc, t_omi, t_hey, omi_on=omi_on, hey_on=hey_on)) for _, sc in scored)


def peaks(scored, head):
    """Event peak scores (one per refractory group) for FA-vs-threshold curves."""
    p = []
    for _, sc in scored:
        x = sc[:, head]
        i = 0
        while i < len(x):
            if x[i] >= 0.02:
                j = min(len(x), i + 19)
                p.append(x[i:j].max())
                i = j
            else:
                i += 1
    return np.sort(np.array(p))[::-1]


def fa_threshold(pk, hours, target):
    """Smallest threshold whose FA/h (peaks above it / hours) stays <= target."""
    n = int(np.floor(target * hours))
    if n >= len(pk):
        return 0.05
    return float(min(0.995, pk[n] + 1e-4))


def export(model, ops, smooth_k, out_dir, note):
    os.makedirs(out_dir, exist_ok=True)
    layers, blobs = [], []
    seq = list(model.net)
    template = None
    for m in seq:
        if isinstance(m, torch.nn.Linear):
            layers.append({"type": "linear", "inputs": m.in_features, "outputs": m.out_features})
            blobs += [m.weight.detach().numpy().astype("<f4").ravel(), m.bias.detach().numpy().astype("<f4")]
        elif isinstance(m, torch.nn.LayerNorm):
            layers.append({"type": "layernorm", "dim": m.normalized_shape[0], "eps": m.eps})
            blobs += [m.weight.detach().numpy().astype("<f4"), m.bias.detach().numpy().astype("<f4")]
        elif isinstance(m, torch.nn.ReLU):
            layers.append({"type": "relu"})
            template = len(layers) - 1    # last ReLU = penultimate features
    layers.append({"type": "sigmoid"})
    spec = {"version": 1, "window": 16, "embeddingDim": 96, "outputs": ["omi", "hey"], "layers": layers,
            "templateLayer": template, "operating": ops, "smoothing": smooth_k, "refractoryMs": 1500,
            "trainedOn": note}
    with open(os.path.join(out_dir, "WakeHead.json"), "w") as f:
        json.dump(spec, f, indent=1)
    np.concatenate(blobs).astype("<f4").tofile(os.path.join(out_dir, "WakeHead.bin"))
    print("exported", out_dir)


def summarize(det):
    d = np.array([x[0] for x in det])
    lat = np.array([x[1] for x in det if x[0]])
    return d.mean() if len(d) else np.nan, (np.median(lat) if len(lat) else np.nan), (np.percentile(lat, 95) if len(lat) else np.nan), len(d)


def main():
    data_dir, head_path, split = sys.argv[1:4]
    opts = dict(zip(sys.argv[4::2], sys.argv[5::2]))
    k = int(opts.get("--smooth", 1))
    feat = os.path.join(data_dir, "feat")
    model, fn = load_head(head_path)

    if split == "val":
        tts = D.Streams.tts(feat, "train")
        vm = np.array([is_val_voice(v) for v in tts.meta["voice"]])
        pos_i = np.nonzero(vm & np.isin(tts.meta["kind"], [1, 2]))[0]
        neg_i = np.nonzero(vm & np.isin(tts.meta["kind"], [0, 3]))[0]
        negs = []
        for p in sorted(glob.glob(os.path.join(feat, "*_train*.idx.npy"))):
            s = D.Streams.real(p[:-len(".idx.npy")])
            n = len(s.start)
            negs.append((s.name, s, np.arange(int(n * 0.88), n)))
        negs.append(("tts_val_neg", tts, neg_i))
    else:
        tts = D.Streams.tts(feat, "test")
        pos_i = np.nonzero(np.isin(tts.meta["kind"], [1, 2]))[0]
        neg_i = np.nonzero(np.isin(tts.meta["kind"], [0, 3]))[0]
        negs = []
        for p in sorted(glob.glob(os.path.join(feat, "*_test*.idx.npy"))):
            s = D.Streams.real(p[:-len(".idx.npy")])
            negs.append((s.name, s, np.arange(len(s.start))))
        negs.append(("tts_test_neg", tts, neg_i))

    scored_neg = [(name, s, stream_scores(fn, s, idx, k), float(s.len[idx].sum()) * 0.08 / 3600) for name, s, idx in negs]
    hours = sum(h for *_, h in scored_neg)
    real_hours = sum(h for name, *_, h in scored_neg if not name.startswith("tts"))
    pos_scored = stream_scores(fn, tts, pos_i, k)
    print(f"{split}: {len(pos_i)} positive streams, negatives {hours:.2f} h ({real_hours:.2f} h real)")

    if split == "val":
        all_sc = [x for _, _, sc, _ in scored_neg for x in sc]
        ops = []
        for head, name in ((0, "omi"), (1, "hey")):
            pk = peaks(all_sc, head)
            print(f"\nFA/h curve, {name} head ({hours:.1f} h):")
            for t in (0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 0.95, 0.98):
                print(f"  t={t:.2f}  FA/h={np.sum(pk >= t) / hours:.2f}")
        th = {}
        for head, name in ((0, "omi"), (1, "hey")):
            pk = peaks(all_sc, head)
            th[name] = [fa_threshold(pk, hours, t) for t in FA_TARGET]
        ops = [{"sensitivity": s, "omi": round(th["omi"][j], 4), "hey": round(th["hey"][j], 4)} for j, s in enumerate(SENS)]
        print("\noperating table:", json.dumps(ops))
    else:
        spec = json.load(open(opts["--ops"]))
        ops = spec["operating"]

    for row in ops:
        to, thh = row["omi"], row["hey"]
        det = detections(pos_scored, tts, to, thh)
        kinds = tts.meta["kind"][[i for i, _ in pos_scored]]
        conds = tts.meta["cond"][[i for i, _ in pos_scored]]
        print(f"\n== sensitivity {row['sensitivity']}  t_omi={to:.3f} t_hey={thh:.3f}")
        for kind, kname in ((1, "Omi"), (2, "Hey Omi")):
            sel = [x for x, kk in zip(det, kinds) if kk == kind]
            r, lm, l95, n = summarize(sel)
            print(f"  recall {kname:8s} {r * 100:6.2f}%  (n={n})  latency after word end: median {lm:.0f} ms, p95 {l95:.0f} ms")
            for c in sorted(set(conds)):
                sel = [x for x, kk, cc in zip(det, kinds, conds) if kk == kind and cc == c]
                r, *_ , n = summarize(sel)
                print(f"      {c:11s} {r * 100:6.2f}%  (n={n})")
        hey_only = detections([x for x, kk in zip(pos_scored, kinds) if kk == 2], tts, to, thh, omi_on=False)
        print(f"  recall Hey Omi with plain Omi OFF: {summarize(hey_only)[0] * 100:.2f}%")
        total = 0
        for name, s, sc, h in scored_neg:
            c = fa_count(sc, to, thh)
            total += c
            print(f"  FA {name:18s} {c:4d} in {h:6.2f} h = {c / max(h, 1e-9):6.2f}/h")
        print(f"  FA total {total} in {hours:.2f} h = {total / hours:.3f}/h  (hey-only: "
              f"{sum(fa_count(sc, to, thh, omi_on=False) for _, _, sc, _ in scored_neg) / hours:.3f}/h)")

    if split == "test":
        # per-engine recall at the default sensitivity
        row = next(r for r in ops if abs(r["sensitivity"] - 0.5) < 1e-6)
        det = detections(pos_scored, tts, row["omi"], row["hey"])
        eng = tts.meta["engine"][[i for i, _ in pos_scored]]
        voices = tts.meta["voice"][[i for i, _ in pos_scored]]
        print("\nper engine @0.5:", {e: f"{np.mean([x[0] for x, ee in zip(det, eng) if ee == e]) * 100:.1f}%" for e in sorted(set(eng))})
        worst = sorted({v: np.mean([x[0] for x, vv in zip(det, voices) if vv == v]) for v in set(voices)}.items(), key=lambda x: x[1])[:8]
        print("worst voices @0.5:", [(v, f"{r * 100:.0f}%") for v, r in worst])
        hard = [(i, sc) for i, sc in stream_scores(fn, tts, np.nonzero(tts.meta["kind"] == 0)[0], k)]
        fired = [i for i, sc in hard if D.triggers(sc, row["omi"], row["hey"])]
        print(f"hard-negative utterances that woke it: {len(fired)}/{len(hard)}")

    if "--export" in opts:
        export(model, ops, k, opts["--export"], f"synthetic TTS ({len(set(tts.meta['voice']))} val voices) + LibriSpeech + FLEURS-hi + DEMAND")


if __name__ == "__main__":
    main()
