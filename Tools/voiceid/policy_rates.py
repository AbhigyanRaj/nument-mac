"""Rates for the shipped strictness presets (duration-aware reject). usage: policy_rates.py <npz>"""
import sys
import numpy as np

z = np.load(sys.argv[1], allow_pickle=True)
P, spk, E, meta = z["prints"], list(z["speakers"]), z["test_emb"], z["test_meta"]
S = E @ P.T
idx = {s: i for i, s in enumerate(spk)}
own = np.array([idx[m[0]] for m in meta])
dur = np.array([m[2] for m in meta], float)
speech = np.array([m[4] for m in meta], float)
cond = np.array([m[3] for m in meta])
t = S[np.arange(len(own)), own]
mask = np.ones_like(S, bool); mask[np.arange(len(own)), own] = False
PRESETS = {"relaxed": (0.45, 0.22, 0.18), "balanced": (0.45, 0.28, 0.23), "strict": (0.50, 0.36, 0.32)}
SHORT = 1.2
for name, (acc, rej, rej_short) in PRESETS.items():
    print(f"## {name}: accept {acc}, reject {rej} (speech < {SHORT}s: {rej_short})")
    print("| subset | owner ignored % | owner uncertain % | owner accepted % | impostor ignored % | impostor opens (no personal data) % | impostor accepted as owner % |")
    print("|---|---|---|---|---|---|---|")
    for label, sel in [("all", np.ones(len(t), bool))] + [(f"{d:g} s clip", dur == d) for d in [1.0, 1.5, 2.0, 3.0]] + \
            [(c, cond == c) for c in ["quiet", "airpods", "babble10", "noisy5", "far"]]:
        r = np.where(speech[sel] < SHORT, rej_short, rej)
        tt = t[sel]
        ii = S[sel]; m = mask[sel]
        rr = np.broadcast_to(r[:, None], ii.shape)
        ii_v, rr_v = ii[m], rr[m]
        print(f"| {label} | {100 * (tt < r).mean():.2f} | {100 * ((tt >= r) & (tt < acc)).mean():.1f} | "
              f"{100 * (tt >= acc).mean():.1f} | {100 * (ii_v < rr_v).mean():.1f} | "
              f"{100 * ((ii_v >= rr_v) & (ii_v < acc)).mean():.2f} | {100 * (ii_v >= acc).mean():.3f} |")
    print()
