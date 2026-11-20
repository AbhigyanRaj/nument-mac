"""Synthesize one engine's job list. Run with that engine's own venv python (see README).

usage: python -I tts_run.py <engine> <jobs.jsonl> <out_dir> [kokoro_model_dir]
Writes <out_dir>/<id>.wav (mono int16 at the engine's native rate). Existing files are skipped (resumable).
"""
import json
import os
import random
import subprocess
import sys
import time
import wave

import numpy as np

engine, jobs_path, out_dir = sys.argv[1:4]
extra = sys.argv[4] if len(sys.argv) > 4 else None
os.makedirs(out_dir, exist_ok=True)
jobs = [json.loads(l) for l in open(jobs_path, encoding="utf-8")]
todo = [j for j in jobs if not os.path.exists(os.path.join(out_dir, j["id"] + ".wav"))]
print(engine, len(jobs), "jobs,", len(todo), "to do", flush=True)
rnd = random.Random(7)


def save(path, audio, sr):
    a = np.clip(np.asarray(audio, dtype=np.float32).reshape(-1), -1, 1)
    tmp = path + ".tmp"
    with wave.open(tmp, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(int(sr))
        w.writeframes((a * 32767).astype("<i2").tobytes())
    os.replace(tmp, path)


if engine == "kokoro":
    from kokoro_onnx import Kokoro
    k = Kokoro(os.path.join(extra, "kokoro-v1.0.onnx"), os.path.join(extra, "voices-v1.0.bin"))

    def style(v):
        if "+" in v:
            ab, w = v.split("@")
            a, b = ab.split("+")
            w = float(w)
            return k.get_voice_style(a) * w + k.get_voice_style(b) * (1 - w)
        return v

    def synth(j):
        v = style(j["voice"])
        name = j["voice"].split("+")[0]
        if "phonemes" in j:
            a, sr = k.create(j["phonemes"], voice=v, speed=j["speed"], is_phonemes=True)
        else:
            lang = j.get("lang") or ("en-gb" if name.startswith("b") else "en-us")
            a, sr = k.create(j["text"], voice=v, speed=j["speed"], lang=lang)
        return a, sr

elif engine == "phonon":
    import ptts
    tts = ptts.TTS(lang="en", device="cpu")

    def synth(j):
        a = tts.synth(j["text"], voice=j["voice"], seed=rnd.randrange(1 << 30), temperature=rnd.uniform(0.3, 0.9))
        return a, tts.sample_rate

elif engine == "say":
    def synth(j):
        path = os.path.join(out_dir, j["id"] + ".tmp.wav")
        rate = int(185 * j["speed"])
        subprocess.run(["say", "-v", j["voice"], "-r", str(rate), "--file-format=WAVE",
                        "--data-format=LEI16@16000", "-o", path, j["text"]], check=True, timeout=60)
        with wave.open(path) as w:
            a = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32) / 32768
        os.remove(path)
        return a, 16000

elif engine == "kitten":
    import espeakng_loader
    os.environ["ESPEAK_DATA_PATH"] = espeakng_loader.get_data_path()
    os.environ["PHONEMIZER_ESPEAK_LIBRARY"] = espeakng_loader.get_library_path()
    from phonemizer.backend.espeak.wrapper import EspeakWrapper
    EspeakWrapper.set_library(espeakng_loader.get_library_path())
    if hasattr(EspeakWrapper, "set_data_path"):
        EspeakWrapper.set_data_path(espeakng_loader.get_data_path())
    from kittentts import KittenTTS
    m = KittenTTS("KittenML/kitten-tts-mini-0.8")

    def synth(j):
        return m.generate(j["text"], voice=j["voice"], speed=j["speed"], clean_text=True), 24000

elif engine == "pocket":
    from pocket_tts import TTSModel
    model = TTSModel.load_model(language="english")
    states = {}

    def synth(j):
        if j["voice"] not in states:
            states[j["voice"]] = model.get_state_for_audio_prompt(j["voice"])
        a = model.generate_audio(states[j["voice"]], j["text"])
        return (a.detach().cpu().numpy() if hasattr(a, "detach") else a), model.sample_rate

elif engine == "supertonic":
    from supertonic import TTS
    tts = TTS(model="supertonic-3")
    styles = {}

    def synth(j):
        if j["voice"] not in styles:
            styles[j["voice"]] = tts.get_voice_style(j["voice"])
        wav, _ = tts.synthesize(j["text"], voice_style=styles[j["voice"]], lang="en", speed=1.05 * j["speed"])
        return wav, getattr(tts, "sample_rate", 44100)
else:
    raise SystemExit(f"unknown engine {engine}")

t0 = time.time()
fails = 0
for i, j in enumerate(todo):
    try:
        a, sr = synth(j)
        save(os.path.join(out_dir, j["id"] + ".wav"), a, sr)
    except Exception as e:  # keep going; a missing clip is just skipped later
        fails += 1
        print("FAIL", j["id"], j["voice"], repr(e)[:200], flush=True)
    if i % 200 == 0:
        print(f"{i}/{len(todo)} {time.time() - t0:.0f}s fails={fails}", flush=True)
print("done", engine, f"{time.time() - t0:.0f}s fails={fails}", flush=True)
