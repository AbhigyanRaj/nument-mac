"""Kokoro (ONNX) voices -> data/kokoro_<voice>/<id>.wav (24 kHz; resampled at load)."""
import os, sys, wave
import numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from phrases import PHRASES, HINDI
from kokoro_onnx import Kokoro

out, mdir = sys.argv[1], sys.argv[2]
k = Kokoro(mdir + "/kokoro-v1.0.onnx", mdir + "/voices-v1.0.bin")
voices = [v for v in k.get_voices() if v[:2] in ("af", "am", "bf", "bm", "hf", "hm")]
print(len(voices), voices, flush=True)


def save(p, a, sr):
    pcm = (np.clip(np.asarray(a, dtype=np.float32), -1, 1) * 32767).astype("<i2")
    with wave.open(p, "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(sr); w.writeframes(pcm.tobytes())


for v in voices:
    d = os.path.join(out, "kokoro_" + v)
    os.makedirs(d, exist_ok=True)
    for key, text in PHRASES.items():
        p = os.path.join(d, key + ".wav")
        if os.path.exists(p):
            continue
        if v[0] == "h":
            lang, text = "hi", HINDI.get(key, text)
        else:
            lang = "en-gb" if v[0] == "b" else "en-us"
        try:
            a, sr = k.create(text, voice=v, lang=lang)
        except Exception as e:  # Hindi phonemizer missing: fall back to English text
            print("fallback", v, key, e, flush=True)
            a, sr = k.create(PHRASES[key], voice=v, lang="en-us")
        save(p, a, sr)
    print(v, flush=True)
