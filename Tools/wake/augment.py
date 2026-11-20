"""Audio augmentation for wake-word training: rooms, noise, music, device colouring, gain, context."""
from __future__ import annotations

import glob
import os
import wave

import numpy as np
from scipy import signal

SR = 16000


# ---------------------------------------------------------------- io
def load_wav(path: str) -> np.ndarray:
    with wave.open(path) as w:
        sr = w.getframerate()
        a = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32) / 32768
        if w.getnchannels() > 1:
            a = a.reshape(-1, w.getnchannels()).mean(1)
    return resample(a, sr)


def resample(a: np.ndarray, sr: int, to: int = SR) -> np.ndarray:
    if sr == to:
        return a.astype(np.float32)
    g = np.gcd(int(sr), int(to))
    return signal.resample_poly(a, to // g, int(sr) // g).astype(np.float32)


def trim(a: np.ndarray, rel_db: float = -35.0, pad: int = 160) -> tuple[np.ndarray, int, int]:
    """Cut leading/trailing silence (10 ms frames below peak-relative level). Returns (clip, start, end)."""
    if len(a) < 320:
        return a, 0, len(a)
    f = len(a) // 160
    e = np.sqrt((a[: f * 160].reshape(f, 160) ** 2).mean(1) + 1e-12)
    on = np.nonzero(20 * np.log10(e / (e.max() + 1e-9) + 1e-12) > rel_db)[0]
    if len(on) == 0:
        return a, 0, len(a)
    s = max(0, on[0] * 160 - pad)
    t = min(len(a), (on[-1] + 1) * 160 + pad)
    return a[s:t], s, t


def rms_db(a: np.ndarray) -> float:
    return float(10 * np.log10(np.mean(a.astype(np.float64) ** 2) + 1e-12))


def active_rms_db(a: np.ndarray) -> float:
    """RMS over the louder half of 20 ms frames (speech level, ignoring pauses)."""
    f = len(a) // 320
    if f < 2:
        return rms_db(a)
    e = (a[: f * 320].reshape(f, 320) ** 2).mean(1)
    e = np.sort(e)[f // 2:]
    return float(10 * np.log10(e.mean() + 1e-12))


def set_level(a: np.ndarray, db: float) -> np.ndarray:
    return a * (10 ** ((db - active_rms_db(a)) / 20))


# ---------------------------------------------------------------- rooms
def synth_rir(rng: np.random.Generator) -> np.ndarray:
    """Exponentially decaying diffuse tail + sparse early reflections. RT60 0.15-0.9 s."""
    rt60 = rng.uniform(0.15, 0.9)
    n = int(SR * min(1.2, rt60 * 1.2))
    t = np.arange(n) / SR
    tail = rng.standard_normal(n) * np.exp(-6.9 * t / rt60)
    # rooms absorb highs faster: low-pass the tail progressively
    b, a = signal.butter(1, rng.uniform(2500, 7000) / (SR / 2))
    tail = signal.lfilter(b, a, tail)
    h = tail * rng.uniform(0.05, 0.4)
    h[0] = 1.0
    for _ in range(rng.integers(3, 10)):
        d = int(rng.uniform(0.002, 0.04) * SR)
        h[d] += rng.uniform(-0.6, 0.6)
    return (h / np.sqrt(np.sum(h ** 2))).astype(np.float32)


def reverb(a: np.ndarray, rng: np.random.Generator) -> np.ndarray:
    y = signal.fftconvolve(a, synth_rir(rng))[: len(a)]
    return y.astype(np.float32)


# ---------------------------------------------------------------- device colouring
def colour(a: np.ndarray, rng: np.random.Generator) -> np.ndarray:
    k = rng.integers(0, 4)
    if k == 0:   # laptop mic: low cut + presence bump
        b, c = signal.butter(2, rng.uniform(80, 300) / (SR / 2), "high")
        a = signal.lfilter(b, c, a)
    elif k == 1:  # band-limited (bluetooth / phone-ish)
        lo, hi = rng.uniform(100, 400), rng.uniform(3400, 7500)
        b, c = signal.butter(3, [lo / (SR / 2), hi / (SR / 2)], "band")
        a = signal.lfilter(b, c, a)
    elif k == 2:  # random peaking EQ
        for _ in range(rng.integers(1, 4)):
            f0, q, g = rng.uniform(200, 6000), rng.uniform(0.5, 3), rng.uniform(-9, 9)
            b, c = peaking(f0, q, g)
            a = signal.lfilter(b, c, a)
    else:  # soft clipping / cheap AGC
        drive = rng.uniform(1.5, 5)
        a = np.tanh(a * drive) / np.tanh(drive)
    return a.astype(np.float32)


def peaking(f0, q, gain_db):
    A = 10 ** (gain_db / 40)
    w = 2 * np.pi * f0 / SR
    al = np.sin(w) / (2 * q)
    b = [1 + al * A, -2 * np.cos(w), 1 - al * A]
    a = [1 + al / A, -2 * np.cos(w), 1 - al / A]
    return np.array(b) / a[0], np.array(a) / a[0]


# ---------------------------------------------------------------- noise and music
def coloured_noise(n: int, rng: np.random.Generator) -> np.ndarray:
    x = rng.standard_normal(n)
    kind = rng.integers(0, 5)
    if kind == 0:    # white
        y = x
    elif kind == 1:  # pink
        b, a = [0.049922035, -0.095993537, 0.050612699, -0.004408786], [1, -2.494956002, 2.017265875, -0.522189400]
        y = signal.lfilter(b, a, x)
    elif kind == 2:  # brown
        y = np.cumsum(x)
        y = signal.lfilter([1, -1], [1, -0.995], y)
    elif kind == 3:  # fan / AC: band noise + hum
        b, a = signal.butter(2, [rng.uniform(80, 300) / 8000, rng.uniform(800, 2500) / 8000], "band")
        t = np.arange(n) / SR
        f = rng.choice([50.0, 60.0, 100.0, 120.0])
        y = signal.lfilter(b, a, x) + 0.3 * np.sin(2 * np.pi * f * t) * x.std()
    else:            # keyboard / clicks
        y = 0.05 * x
        for p in rng.integers(0, n, size=max(1, n // rng.integers(1600, 8000))):
            m = min(n - p, 400)
            y[p:p + m] += rng.standard_normal(m) * np.exp(-np.arange(m) / rng.uniform(20, 80))
    y = y / (np.std(y) + 1e-9)
    return y.astype(np.float32)


def synth_music(n: int, rng: np.random.Generator) -> np.ndarray:
    """Cheap 'music bed': chord tones with harmonics + bass + percussion, random tempo/key."""
    t = np.arange(n) / SR
    bpm = rng.uniform(70, 150)
    beat = 60 / bpm
    root = 110 * 2 ** (rng.integers(0, 12) / 12)
    scale = np.array([0, 2, 4, 5, 7, 9, 11, 12, 14, 16])
    y = np.zeros(n)
    step = int(beat * SR * rng.choice([1, 2, 4]))
    for s in range(0, n, step):
        e = min(n, s + step)
        tt = t[s:e] - t[s]
        env = np.exp(-tt * rng.uniform(0.5, 4))
        for deg in rng.choice(scale, size=rng.integers(2, 5), replace=False):
            f = root * 2 ** (deg / 12) * rng.choice([1, 2])
            for h in range(1, rng.integers(2, 7)):
                y[s:e] += env * np.sin(2 * np.pi * f * h * tt + rng.uniform(0, 6.28)) / h ** rng.uniform(1, 2)
        y[s:e] += 0.8 * env * np.sin(2 * np.pi * root / 2 * tt)
    if rng.random() < 0.7:  # drums
        bs = int(beat * SR)
        for s in range(0, n, bs):
            m = min(n - s, 3000)
            k = np.exp(-np.arange(m) / 600)
            y[s:s + m] += 2 * k * np.sin(2 * np.pi * 55 * np.arange(m) / SR * (1 + k))
            h = s + bs // 2
            if h < n:
                m = min(n - h, 1200)
                y[h:h + m] += rng.standard_normal(m) * np.exp(-np.arange(m) / 150) * 0.7
    if rng.random() < 0.5:  # a vocal-ish line: vibrato tone with formant-like filtering
        f = root * 2 * 2 ** (rng.choice(scale, size=n // step + 1) / 12)
        ff = np.repeat(f, step)[:n] * (1 + 0.01 * np.sin(2 * np.pi * 5.5 * t))
        ph = 2 * np.pi * np.cumsum(ff) / SR
        v = signal.sawtooth(ph)
        b, a = peaking(rng.uniform(600, 1200), 2, 12)
        y += 0.5 * signal.lfilter(b, a, v)
    y = y / (np.std(y) + 1e-9)
    return y.astype(np.float32)


class NoiseBank:
    """Real background noise (DEMAND, stored as 16 kHz .npy segments) + synthetic noise/music/babble."""

    def __init__(self, noise_dir: str | None, babble: list[np.ndarray] | None = None):
        self.real = []
        if noise_dir and os.path.isdir(noise_dir):
            for p in sorted(glob.glob(os.path.join(noise_dir, "*.npy"))):
                self.real.append(np.load(p, mmap_mode="r"))
        self.babble = babble or []

    def sample(self, n: int, rng: np.random.Generator) -> tuple[np.ndarray, str]:
        r = rng.random()
        if self.real and r < 0.35:
            src = self.real[rng.integers(len(self.real))]
            if len(src) > n:
                s = rng.integers(0, len(src) - n)
                y = np.array(src[s:s + n], dtype=np.float32)
            else:
                y = np.resize(np.asarray(src, dtype=np.float32), n)
            return y / (np.std(y) + 1e-9), "real"
        if r < 0.6:
            return coloured_noise(n, rng), "noise"
        if r < 0.8 or not self.babble:
            return synth_music(n, rng), "music"
        y = np.zeros(n, np.float32)
        for _ in range(rng.integers(3, 7)):
            src = self.babble[rng.integers(len(self.babble))]
            seg = np.resize(src, n) if len(src) < n else src[(s := rng.integers(0, len(src) - n)):s + n]
            y += seg / (np.std(seg) + 1e-9)
        return y / (np.std(y) + 1e-9), "babble"


def mix_noise(a: np.ndarray, noise: np.ndarray, snr_db: float, speech_db: float) -> np.ndarray:
    return a + noise * (10 ** ((speech_db - snr_db) / 20))
