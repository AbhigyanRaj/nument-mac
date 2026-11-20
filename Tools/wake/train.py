"""Train the two-output wake head ("omi", "hey") on 16x96 embedding windows.

usage: python -I train.py <data_dir> <out.pt> [--steps 30000] [--hidden 128] [--batch 1024] [--neg-weight 8]
                          [--mine-every 4000] [--seed 0]

Data (from build_features.py / prep_real.sh, under <data_dir>/feat):
  tts_train.*        TTS streams; ~10% of train voices are held out as validation (chosen by voice hash)
  libri_train_*, fleurs_hi_train   real negative streams; the last 12% of each is validation
Targets: omi = 1 for every positive window (Omi and Hey Omi); hey = 1 only for Hey/Hi/Okay Omi windows.
Positive windows end -80..+320 ms around the end of the phrase; windows that end before ~1/3 of the
phrase ("Hey", "O-") are negatives; everything in hard/speech/real streams is negative.
"""
import glob
import os
import sys
import time
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import torch
import torch.nn as nn

import wakedata as D

torch.set_num_threads(4)


class Head(nn.Module):
    def __init__(self, hidden=128, inp=16 * 96):
        super().__init__()
        self.net = nn.Sequential(
            nn.Linear(inp, hidden), nn.LayerNorm(hidden), nn.ReLU(), nn.Dropout(0.2),
            nn.Linear(hidden, hidden), nn.LayerNorm(hidden), nn.ReLU(), nn.Dropout(0.1),
            nn.Linear(hidden, 2))

    def forward(self, x):
        return self.net(x.reshape(x.shape[0], -1))   # logits


def is_val_voice(v):
    return zlib.crc32(str(v).encode()) % 10 == 0


def load(data_dir):
    feat = os.path.join(data_dir, "feat")
    tts = D.Streams.tts(feat, "train")
    val_mask = np.array([is_val_voice(v) for v in tts.meta["voice"]])
    real, real_val = [], []
    for p in sorted(glob.glob(os.path.join(feat, "*_train*.idx.npy"))):
        s = D.Streams.real(p[:-len(".idx.npy")])
        n = len(s.start)
        cut = int(n * 0.88)
        real.append((s, np.arange(cut)))
        real_val.append((s, np.arange(cut, n)))
    return tts, val_mask, real, real_val


def main():
    data_dir, out = sys.argv[1:3]
    opts = dict(zip(sys.argv[3::2], sys.argv[4::2]))
    steps = int(opts.get("--steps", 30000))
    hidden = int(opts.get("--hidden", 128))
    neg_weight = float(opts.get("--neg-weight", 8))
    rng = np.random.default_rng(int(opts.get("--seed", 0)))
    torch.manual_seed(int(opts.get("--seed", 0)))

    tts, val_mask, real, _ = load(data_dir)
    tr = tts.subset(~val_mask)
    pos, pos_kind, pre_neg = D.positive_ends(tr)
    neg_tts = tr.window_ends(np.nonzero(np.isin(tr.meta["kind"], [0, 3]))[0])
    hard_mask = np.isin(tr.meta["kind"], [0])
    neg_hard = tr.window_ends(np.nonzero(hard_mask)[0])
    real_sets = [(s, s.window_ends(idx)) for s, idx in real]
    real_hours = sum(len(e) for _, e in real_sets) * 0.08 / 3600
    print(f"train: pos {len(pos)} (hey {np.sum(pos_kind == 2)}), prefix-neg {len(pre_neg)}, tts-neg {len(neg_tts)} "
          f"(hard {len(neg_hard)}), real {real_hours:.1f} h in {len(real_sets)} sets; val voices {len(set(tts.meta['voice'][val_mask]))}",
          flush=True)

    model = Head(hidden)
    opt = torch.optim.AdamW(model.parameters(), lr=1e-3, weight_decay=1e-3)
    sched = torch.optim.lr_scheduler.OneCycleLR(opt, max_lr=2e-3, total_steps=steps, pct_start=0.05)
    B = int(opts.get("--batch", 1024))
    mix = dict(pos=0.22, hard=0.14, pre=0.05, tts=0.07, real=0.40, mined=0.12)
    # Hard-negative mining: every `mine_every` steps, score a random slice of all negative windows and keep
    # the ones the model currently likes (the would-be false accepts).
    mine_every = int(opts.get("--mine-every", 4000))
    mined_x = None
    neg_pool = [(tr, neg_tts)] + real_sets

    def score(x):
        model.eval()
        with torch.no_grad():
            out = torch.sigmoid(model(torch.from_numpy(x.astype(np.float32)))).numpy()
        model.train()
        return out

    def mine():
        keep = []
        for s, e in neg_pool:
            cand = e[rng.integers(0, len(e), min(len(e), 120_000))]
            for i in range(0, len(cand), 8192):
                x = s.windows(cand[i:i + 8192])
                keep.append(x[score(x).max(1) > 0.05])
        k = np.concatenate(keep)
        if len(k) > 60_000:
            k = k[rng.choice(len(k), 60_000, replace=False)]
        return k

    t0 = time.time()
    model.train()
    for step in range(steps):
        if step > 0 and step % mine_every == 0:
            fresh = mine()
            mined_x = fresh if mined_x is None else np.concatenate([mined_x[-40_000:], fresh])
            print(f"  mined {len(fresh)} hard windows (pool {len(mined_x)})", flush=True)
        n = {k: int(B * v) for k, v in mix.items()}
        if mined_x is None or len(mined_x) == 0:
            n["real"] += n.pop("mined")
        pi = rng.integers(0, len(pos), n["pos"])
        xs = [tr.windows(pos[pi]), tr.windows(neg_hard[rng.integers(0, len(neg_hard), n["hard"])]),
              tr.windows(pre_neg[rng.integers(0, len(pre_neg), n["pre"])]),
              tr.windows(neg_tts[rng.integers(0, len(neg_tts), n["tts"])])]
        k = rng.integers(0, len(real_sets), n["real"])
        for j in range(len(real_sets)):
            m = int(np.sum(k == j))
            if m:
                s, e = real_sets[j]
                xs.append(s.windows(e[rng.integers(0, len(e), m)]))
        if n.get("mined"):
            xs.append(mined_x[rng.integers(0, len(mined_x), n["mined"])])
        x = torch.from_numpy(np.concatenate(xs).astype(np.float32))
        y = torch.zeros(len(x), 2)
        y[:len(pi), 0] = 1
        y[:len(pi), 1] = torch.from_numpy((pos_kind[pi] == 2).astype(np.float32))
        # negatives weigh more as training goes on (false accepts are what must go)
        w = torch.ones(len(x), 2)
        w[len(pi):] = 1.0 + (neg_weight - 1.0) * min(1.0, step / (0.6 * steps))
        if rng.random() < 0.5:  # feature-space noise
            x = x + 0.05 * torch.randn_like(x)
        logits = model(x)
        loss = (nn.functional.binary_cross_entropy_with_logits(logits, y, reduction="none") * w).mean()
        opt.zero_grad()
        loss.backward()
        opt.step()
        sched.step()
        if step % 1000 == 0 or step == steps - 1:
            print(f"step {step} loss {loss.item():.4f} lr {sched.get_last_lr()[0]:.2e} {time.time() - t0:.0f}s", flush=True)
    model.eval()
    torch.save({"state": model.state_dict(), "hidden": hidden}, out)
    print("saved", out)


if __name__ == "__main__":
    main()
