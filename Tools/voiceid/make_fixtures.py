"""Reference values for the Swift tests: torchaudio Kaldi fbank of a synthetic signal, and CAM++ (PyTorch)
embeddings of repo TTS fixtures. usage: make_fixtures.py <root> <scripts> <repo> <out_dir>"""
import json, sys
import numpy as np
import soundfile as sf
import torch
import torch.nn.functional as F
import torchaudio.compliance.kaldi as Kaldi

root, scripts, repo, out = sys.argv[1:5]
sys.path.insert(0, scripts)
import campplus as C


def synthetic(n=8000):
    t = np.arange(n, dtype=np.float64) / 16000
    x = 0.3 * np.sin(2 * np.pi * 440 * t) + 0.2 * np.sin(2 * np.pi * 1234.5 * t + 0.5) \
        + 0.1 * np.sin(2 * np.pi * (200 + 3000 * t) * t)
    return x.astype(np.float32)


x = torch.from_numpy(synthetic())
raw = Kaldi.fbank(x.unsqueeze(0), num_mel_bins=80, sample_frequency=16000, dither=0)
norm = raw - raw.mean(0, keepdim=True)
json.dump({"frames": raw.shape[0], "raw": raw.reshape(-1).tolist(), "normalized": norm.reshape(-1).tolist()},
          open(f"{out}/fbank_synthetic.json", "w"))

model = C.load("zhen", root)
embs = {}
for name in ["en-short-rishi", "hinglish-short-lekha"]:
    a, sr = sf.read(f"{repo}/Tools/omi-spike/fixtures/{name}.wav", dtype="float32")
    assert sr == 16000
    with torch.no_grad():
        e = model(C.fbank(torch.from_numpy(a)).unsqueeze(0))[0]
    embs[name] = F.normalize(e, dim=0).tolist()
json.dump(embs, open(f"{out}/campplus_reference.json", "w"))
print("ok", raw.shape)
