"""Wake-word feature front end, bit-for-bit the same recipe as OmiWake/WakeFeatures.swift.

audio (16 kHz float, -1..1)
  -> x * 32767 (the speech-embedding model was trained on int16-scaled audio)
  -> frames of 512 samples, hop 160 (no padding), periodic Hann(400) zero-padded to 512 (offset 56)
  -> |rfft|^2 (257 bins) -> Slaney mel (32 bands, 60-3800 Hz, Slaney area norm)
  -> 10*log10(max(x, 1e-10)) / 10 + 2
  -> speech-embedding CNN on 76-frame windows, stride 8 frames (= 80 ms) -> 96-dim embedding
Classifier input = the last 16 embeddings (1.28 s).

The mel recipe was recovered from openWakeWord's melspectrogram.onnx (max abs diff < 1e-7) and is
regenerated here from the formula, so no openWakeWord mel weights are shipped.
"""
from __future__ import annotations

import numpy as np

SR = 16000
N_FFT = 512
HOP = 160
WIN = 400
N_MELS = 32
FMIN, FMAX = 60.0, 3800.0
EMB_WINDOW = 76      # mel frames per embedding
EMB_STRIDE = 8       # mel frames between embeddings (80 ms)
EMB_DIM = 96
N_EMB = 16           # embeddings per classifier window (1.28 s)
CHUNK = 1280         # 80 ms of audio = one embedding step


def window() -> np.ndarray:
    n = np.arange(WIN)
    h = 0.5 - 0.5 * np.cos(2 * np.pi * n / WIN)
    w = np.zeros(N_FFT)
    off = (N_FFT - WIN) // 2
    w[off:off + WIN] = h
    return w


def _hz_to_mel(f):
    f = np.asarray(f, dtype=np.float64)
    fsp = 200.0 / 3
    minlog, logstep = 1000.0, np.log(6.4) / 27.0
    return np.where(f >= minlog, minlog / fsp + np.log(np.maximum(f, 1e-9) / minlog) / logstep, f / fsp)


def _mel_to_hz(m):
    m = np.asarray(m, dtype=np.float64)
    fsp = 200.0 / 3
    minlog, logstep = 1000.0, np.log(6.4) / 27.0
    return np.where(m >= minlog / fsp, minlog * np.exp(logstep * (m - minlog / fsp)), fsp * m)


def mel_filterbank() -> np.ndarray:
    """(257, 32) Slaney mel matrix (librosa.filters.mel(sr=16000, n_fft=512, n_mels=32, fmin=60, fmax=3800))."""
    fftf = np.linspace(0, SR / 2, N_FFT // 2 + 1)
    pts = _mel_to_hz(np.linspace(_hz_to_mel(FMIN), _hz_to_mel(FMAX), N_MELS + 2))
    fd = np.diff(pts)
    ramps = pts[:, None] - fftf[None, :]
    W = np.zeros((N_MELS, len(fftf)))
    for i in range(N_MELS):
        lower = -ramps[i] / fd[i]
        upper = ramps[i + 2] / fd[i + 1]
        W[i] = np.maximum(0, np.minimum(lower, upper))
    W *= (2.0 / (pts[2:N_MELS + 2] - pts[:N_MELS]))[:, None]
    return W.T.astype(np.float32)


_WIN = window()
_MEL = mel_filterbank()


def mel(audio: np.ndarray) -> np.ndarray:
    """(frames, 32) features for a whole clip. frames = (len - 512) // 160 + 1."""
    x = np.asarray(audio, dtype=np.float32) * 32767.0
    if len(x) < N_FFT:
        return np.zeros((0, N_MELS), np.float32)
    n = (len(x) - N_FFT) // HOP + 1
    idx = np.arange(N_FFT)[None, :] + HOP * np.arange(n)[:, None]
    fr = x[idx] * _WIN[None, :]
    spec = np.fft.rfft(fr.astype(np.float64), axis=1)
    p = (spec.real ** 2 + spec.imag ** 2) @ _MEL
    return (10.0 * np.log10(np.maximum(p, 1e-10)) / 10.0 + 2.0).astype(np.float32)


class Embedder:
    """Speech-embedding CNN via onnxruntime (training/eval only; the app runs the Core ML copy)."""

    def __init__(self, onnx_path: str, threads: int = 2):
        import onnxruntime as ort
        so = ort.SessionOptions()
        so.intra_op_num_threads = threads
        so.inter_op_num_threads = 1
        self.sess = ort.InferenceSession(onnx_path, so, providers=["CPUExecutionProvider"])
        self.name = self.sess.get_inputs()[0].name

    def windows(self, m: np.ndarray, batch: int = 256) -> np.ndarray:
        """All 76-frame windows at stride 8 -> (n, 96). Window i ends at mel frame 76 + 8 i."""
        if len(m) < EMB_WINDOW:
            return np.zeros((0, EMB_DIM), np.float32)
        n = (len(m) - EMB_WINDOW) // EMB_STRIDE + 1
        idx = np.arange(EMB_WINDOW)[None, :] + EMB_STRIDE * np.arange(n)[:, None]
        w = m[idx][..., None]
        out = [self.sess.run(None, {self.name: w[i:i + batch]})[0].reshape(-1, EMB_DIM) for i in range(0, n, batch)]
        return np.concatenate(out).astype(np.float32)

    def clip(self, audio: np.ndarray) -> np.ndarray:
        return self.windows(mel(audio))


def emb_end_sample(i: int) -> int:
    """Audio sample index one past the last sample seen by embedding i (whole-clip framing)."""
    last_frame = EMB_WINDOW - 1 + EMB_STRIDE * i
    return last_frame * HOP + N_FFT
