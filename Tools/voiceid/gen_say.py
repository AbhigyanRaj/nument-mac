"""macOS `say` voices -> data/say_<voice>/<id>.wav (16 kHz mono)."""
import os, subprocess, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from phrases import PHRASES, HINDI

out = sys.argv[1]
VOICES = ["Rishi", "Aman", "Tara (English (India))", "Lekha", "Daniel", "Karen", "Moira", "Samantha", "Tessa",
          "Reed (English (UK))", "Flo (English (US))", "Sandy (English (UK))"]
for v in VOICES:
    tag = "say_" + v.split(" ")[0].lower()
    d = os.path.join(out, tag)
    os.makedirs(d, exist_ok=True)
    for k, text in PHRASES.items():
        if v == "Lekha" and k in HINDI:
            text = HINDI[k]
        p = os.path.join(d, k + ".wav")
        if not os.path.exists(p):
            subprocess.run(["say", "-v", v, "-o", p, "--file-format=WAVE", "--data-format=LEI16@16000", text], check=True)
    print(tag, flush=True)
