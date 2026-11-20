"""Phonon (ptts) English voices -> data/phonon_<voice>/<id>.wav (native rate; resampled at load)."""
import os, sys, wave
import numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from phrases import PHRASES
import ptts

out = sys.argv[1]
VOICES = ["Zoey", "Juniper", "Everly", "Harper", "Hadley", "Delia", "Easton", "Micah", "Trevor", "Russell", "Preston",
          "Miles", "Maeve", "Freya", "Pippa", "Elodie-Rose", "Imogen", "Lottie", "Alfie", "Hugh", "Edwin", "Spencer",
          "Toby", "Teddy"]
tts = ptts.TTS(lang="en")
sr = int(tts.sample_rate)


def save(p, a):
    a = np.asarray(a, dtype=np.float32).reshape(-1)
    pcm = (np.clip(a, -1, 1) * 32767).astype("<i2")
    with wave.open(p, "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(sr); w.writeframes(pcm.tobytes())


for v in VOICES:
    d = os.path.join(out, "phonon_" + v.lower())
    os.makedirs(d, exist_ok=True)
    for i, (k, text) in enumerate(PHRASES.items()):
        p = os.path.join(d, k + ".wav")
        if not os.path.exists(p):
            a = tts.synth(text, voice=v, seed=i + 1)
            if hasattr(a, "detach"):
                a = a.detach().cpu().float().numpy()
            save(p, a)
    print(v, flush=True)
