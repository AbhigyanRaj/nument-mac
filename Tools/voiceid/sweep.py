"""Per-duration FRR/FAR for candidate (reject, accept) pairs. usage: sweep.py <npz>"""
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


def rates(sel, rej, acc):
    tt = t[sel]; ii = S[sel][mask[sel]]
    return (100 * (tt < rej).mean(), 100 * ((tt >= rej) & (tt < acc)).mean(), 100 * (ii >= rej).mean(), 100 * (ii >= acc).mean())


print("speech seconds per duration:", {d: round(float(np.median(speech[dur == d])), 2) for d in [1.0, 1.5, 2.0, 3.0]})
for rej, acc in [(0.25, 0.45), (0.28, 0.45), (0.30, 0.45), (0.32, 0.45), (0.33, 0.48), (0.35, 0.50), (0.40, 0.50)]:
    out = [f"rej {rej} acc {acc}:"]
    for name, sel in [("all", np.ones(len(t), bool))] + [(f"{d}s", dur == d) for d in [1.0, 1.5, 2.0, 3.0]] + \
            [("noisy5", cond == "noisy5"), ("airpods", cond == "airpods")]:
        a, b, c, d = rates(sel, rej, acc)
        out.append(f"{name}: own-ign {a:.2f} own-unc {b:.1f} imp-open {c:.2f} imp-acc {d:.2f}")
    print(" | ".join(out))
