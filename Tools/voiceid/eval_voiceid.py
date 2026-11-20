"""Voice ID threshold study on TTS stand-in speakers with channel/noise augmentation.

usage: eval_voiceid.py <root> <scripts> <data_dir> <model: vox|zhen> <out.json>

Each speaker = one TTS voice. Enrollment: e1-e3 under "enroll" (built-in mic, quiet room). Tests: t01-t10 cut to
1.0/1.5/2.0/3.0 s under 5 conditions. Target trials = a speaker's tests vs its own print; impostor trials = every
other speaker's tests vs that print. The trimmer mirrors Sources/OmiVoiceID/SpeechTrimmer.swift.
"""
import glob, json, os, sys, time
import numpy as np
import soundfile as sf
import torch
import torch.nn.functional as F
from math import gcd
from scipy.signal import butter, fftconvolve, resample_poly, sosfilt

root, scripts, data, name, out = sys.argv[1:6]
sys.path.insert(0, scripts)
import campplus as C

torch.set_num_threads(4)
SR = 16000
DURS = [1.0, 1.5, 2.0, 3.0]
CONDS = ["quiet", "airpods", "babble10", "noisy5", "far"]


def load(p):
    a, sr = sf.read(p, dtype="float32")
    if a.ndim > 1:
        a = a.mean(1)
    if sr != SR:
        g = gcd(sr, SR)
        a = resample_poly(a, SR // g, sr // g).astype(np.float32)
    return a


def trim(x):  # == SpeechTrimmer.swift
    fs, pad = 320, 5
    n = len(x) // fs
    if n < 3:
        return x
    fr = x[: n * fs].reshape(n, fs).astype(np.float64)
    db = 10 * np.log10((fr ** 2).mean(1) + 1e-10)
    s = np.sort(db)
    peak, floor = s[min(n - 1, int((n - 1) * 0.95))], s[int((n - 1) * 0.10)]
    thr = max(peak - 30, floor + 6, -60)
    keep = np.zeros(n, bool)
    for f in np.nonzero(db >= thr)[0]:
        keep[max(0, f - pad): f + pad + 1] = True
    if not keep.any():
        return x[:0] if peak < -60 else x[: n * fs]
    return fr[keep].reshape(-1).astype(np.float32)


def rir(rng, rt60, drr_db):
    n = int(rt60 * SR * 1.2)
    t = np.arange(n) / SR
    tail = rng.standard_normal(n) * np.exp(-6.9 * t / rt60)
    tail[: int(0.003 * SR)] = 0
    tail *= 10 ** (-drr_db / 20) / np.sqrt((tail ** 2).sum() + 1e-9)
    tail[0] = 1.0
    return tail.astype(np.float32)


def pink(rng, n):
    w = np.fft.rfft(rng.standard_normal(n))
    f = np.arange(len(w)); f[0] = 1
    return np.fft.irfft(w / np.sqrt(f), n).astype(np.float32)


def mix(x, noise, snr_db):
    px = (trim(x) ** 2).mean() + 1e-10
    pn = (noise ** 2).mean() + 1e-10
    return x + noise * np.sqrt(px / pn / 10 ** (snr_db / 10))


BP_AIRPODS = butter(4, [150, 7000], btype="band", fs=SR, output="sos")
LP_FAR = butter(2, 5000, btype="low", fs=SR, output="sos")


def condition(x, cond, rng, babble_pool):
    x = x.copy()
    if cond == "enroll":   # built-in mic, quiet room
        x = fftconvolve(x, rir(rng, 0.25, 12))[: len(x)]
        x = mix(x, pink(rng, len(x)), 35)
    elif cond == "quiet":
        x = fftconvolve(x, rir(rng, 0.3, 10))[: len(x)]
        x = mix(x, pink(rng, len(x)), 30)
    elif cond == "airpods":  # close mic, HFP wideband band-limit, mild compression
        x = sosfilt(BP_AIRPODS, x).astype(np.float32)
        x = np.tanh(3 * x / (np.abs(x).max() + 1e-6)) / 3
        x = mix(x, pink(rng, len(x)), 28)
    elif cond == "babble10":  # office: other people talking, 10 dB
        x = fftconvolve(x, rir(rng, 0.4, 8))[: len(x)]
        b = np.zeros(len(x), np.float32)
        for k in rng.choice(len(babble_pool), 3, replace=False):
            s = babble_pool[k]
            s = np.resize(s, len(x))
            b += s / (np.abs(s).max() + 1e-6)
        x = mix(x, b, 10)
    elif cond == "noisy5":  # fan/street noise, 5 dB
        x = fftconvolve(x, rir(rng, 0.3, 10))[: len(x)]
        x = mix(x, pink(rng, len(x)) + 0.3 * rng.standard_normal(len(x)).astype(np.float32), 5)
    elif cond == "far":  # across the room
        x = fftconvolve(x, rir(rng, 0.6, 0))[: len(x)]
        x = sosfilt(LP_FAR, x).astype(np.float32)
        x = mix(x, pink(rng, len(x)), 15)
    g = 10 ** (rng.uniform(-20, 3) / 20)
    x = x * g / (np.abs(x).max() + 1e-6) * 0.5
    return x.astype(np.float32)


model = C.load(name, root)
spk_dirs = sorted(d for d in glob.glob(f"{data}/*") if os.path.isdir(d))
speakers = [os.path.basename(d) for d in spk_dirs]
print(len(speakers), "speakers", flush=True)

# Babble pool: e-phrases of all speakers (a target's own voice may appear rarely; acceptable for a stress test).
babble_pool = [load(f"{d}/e2.wav") for d in spk_dirs]


@torch.no_grad()
def emb(x):
    return F.normalize(C.embed(model, torch.from_numpy(x)), dim=0).numpy()


prints, prints_loo, tests = {}, {}, []   # tests: (speaker, clip, dur, cond, emb, speech_s)
t0 = time.time()
for si, (spk, d) in enumerate(zip(speakers, spk_dirs)):
    rng = np.random.default_rng(1000 + si)
    enr = [emb(trim(condition(load(f"{d}/{k}.wav"), "enroll", rng, babble_pool))) for k in ["e1", "e2", "e3"]]
    c = np.mean(enr, 0); c /= np.linalg.norm(c)
    prints[spk] = c
    loo = []
    for i in range(3):
        o = np.mean([enr[j] for j in range(3) if j != i], 0); o /= np.linalg.norm(o)
        loo.append(float(enr[i] @ o))
    prints_loo[spk] = loo
    for k in [f"t{i:02d}" for i in range(1, 11)]:
        raw = load(f"{d}/{k}.wav")
        for cond in CONDS:
            full = condition(raw, cond, rng, babble_pool)
            for dur in DURS:
                cut = full[: int(dur * SR)]
                tr = trim(cut)
                if len(tr) < 6640:
                    continue
                tests.append((spk, k, dur, cond, emb(tr), len(tr) / SR))
    print(spk, f"{time.time() - t0:.0f}s", flush=True)

np.savez_compressed(out.replace(".json", ".npz"),
                    prints=np.stack([prints[s] for s in speakers]), speakers=np.array(speakers),
                    test_emb=np.stack([t[4] for t in tests]),
                    test_meta=np.array([(t[0], t[1], t[2], t[3], t[5]) for t in tests], dtype=object), allow_pickle=True)
json.dump({"loo": prints_loo}, open(out, "w"), indent=1)
print("done", len(tests), "test embeddings", flush=True)
