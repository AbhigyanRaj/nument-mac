"""Scores, EER and FAR/FRR tables from eval_voiceid.py output. usage: analyze.py <out.npz> [<out.json>] [reject accept]"""
import json, sys
import numpy as np

z = np.load(sys.argv[1], allow_pickle=True)
loo = json.load(open(sys.argv[2]))["loo"] if len(sys.argv) > 2 else {}
REJ = float(sys.argv[3]) if len(sys.argv) > 3 else 0.28
ACC = float(sys.argv[4]) if len(sys.argv) > 4 else 0.45
P, spk, E, meta = z["prints"], list(z["speakers"]), z["test_emb"], z["test_meta"]
S = E @ P.T
idx = {s: i for i, s in enumerate(spk)}
own = np.array([idx[m[0]] for m in meta])
dur = np.array([m[2] for m in meta], float)
cond = np.array([m[3] for m in meta])
engine = np.array([s.split("_")[0] for s in spk])
INDIAN = {"say_rishi", "say_aman", "say_tara", "say_lekha", "kokoro_hf_alpha", "kokoro_hf_beta", "kokoro_hm_omega",
          "kokoro_hm_psi"}


def eer(t, i):
    th = np.unique(np.concatenate([t, i]))
    best = (1, 0)
    lo, hi = 0, len(th) - 1
    ts, is_ = np.sort(t), np.sort(i)
    for x in th[:: max(1, len(th) // 4000)]:
        frr = np.searchsorted(ts, x) / len(ts)
        far = 1 - np.searchsorted(is_, x) / len(is_)
        if abs(frr - far) < best[0]:
            best = (abs(frr - far), (frr + far) / 2, x)
    return best[1], best[2]


def split(mask, impostor_cols=None):
    rows = np.nonzero(mask)[0]
    t = S[rows, own[rows]]
    m = np.ones_like(S[rows], bool)
    m[np.arange(len(rows)), own[rows]] = False
    if impostor_cols is not None:
        m &= impostor_cols[own[rows]]
    return t, S[rows][m]


def row(label, t, i):
    e, th = eer(t, i)
    out = {"label": label, "n_target": int(len(t)), "n_impostor": int(len(i)), "eer": round(100 * e, 2),
           "eer_thr": round(float(th), 3),
           "owner_p01": round(float(np.percentile(t, 1)), 3), "owner_p05": round(float(np.percentile(t, 5)), 3),
           "owner_median": round(float(np.median(t)), 3), "imp_p99": round(float(np.percentile(i, 99)), 3),
           "imp_p999": round(float(np.percentile(i, 99.9)), 3), "imp_max": round(float(i.max()), 3)}
    for th in [0.2, 0.25, 0.28, 0.3, 0.35, 0.4, 0.45, 0.5]:
        out[f"frr@{th}"] = round(100 * float((t < th).mean()), 2)
        out[f"far@{th}"] = round(100 * float((i >= th).mean()), 3)
    out["owner_ignored%"] = round(100 * float((t < REJ).mean()), 2)
    out["owner_uncertain%"] = round(100 * float(((t >= REJ) & (t < ACC)).mean()), 2)
    out["imp_accepted%"] = round(100 * float((i >= ACC).mean()), 3)
    out["imp_not_ignored%"] = round(100 * float((i >= REJ).mean()), 3)
    return out


rows = []
allm = np.ones(len(meta), bool)
rows.append(row("all", *split(allm)))
same_engine = engine[:, None] == engine[None, :]
rows.append(row("all, same-engine impostors only", *split(allm, same_engine)))
for c in ["quiet", "airpods", "babble10", "noisy5", "far"]:
    rows.append(row(f"cond={c}", *split(cond == c)))
for d in [1.0, 1.5, 2.0, 3.0]:
    rows.append(row(f"dur={d}s", *split(dur == d)))
ind = np.array([s in INDIAN for s in spk])
rows.append(row("Indian voices (owner) vs Indian voices", *split(np.array([spk[o] in INDIAN for o in own]),
                                                                    ind[:, None] & ind[None, :])))
rows.append(row("dur>=1.5s, quiet+airpods", *split((dur >= 1.5) & np.isin(cond, ["quiet", "airpods"]))))
rows.append(row("dur=1.0s, noisy5/far", *split((dur == 1.0) & np.isin(cond, ["noisy5", "far"]))))

keys = ["label", "n_target", "n_impostor", "eer", "eer_thr", "owner_p01", "owner_p05", "owner_median", "imp_p99",
        "imp_p999", "imp_max", "owner_ignored%", "owner_uncertain%", "imp_accepted%", "imp_not_ignored%"]
print(f"reject={REJ} accept={ACC}")
print(" | ".join(keys))
for r in rows:
    print(" | ".join(str(r[k]) for k in keys))
print()
print("threshold sweep (all): " + ", ".join(f"τ={th}: FRR {rows[0][f'frr@{th}']}% FAR {rows[0][f'far@{th}']}%"
                                              for th in [0.2, 0.25, 0.28, 0.3, 0.35, 0.4, 0.45, 0.5]))
if loo:
    v = np.array([x for xs in loo.values() for x in xs])
    print(f"enrollment LOO: min {v.min():.3f} p05 {np.percentile(v, 5):.3f} median {np.median(v):.3f}")
worst = sorted(((float(S[np.nonzero(own == j)[0]][:, k].mean()), spk[j], spk[k]) for j in range(len(spk))
                for k in range(len(spk)) if j != k), reverse=True)[:8]
print("closest impostor pairs (mean score):", [(round(a, 3), b, c) for a, b, c in worst])
json.dump(rows, open(sys.argv[1].replace(".npz", "_table.json"), "w"), indent=1)
