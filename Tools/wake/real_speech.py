"""Real-audio negatives -> embedding sequences (audio is not kept, only features + small context pools).

usage:
  python -I real_speech.py speech <emb_onnx> <out_dir> <name> <src> [--augment P] [--pool-min M] [--seed S] [--noise DIR]
      src: LibriSpeech HF parquet (openslr/librispeech_asr) or FLEURS audio tar.gz (google/fleurs)
  python -I real_speech.py demand <out_dir> <noise|noise_test> <parquet ...>
      DEMAND noise parquet(s) -> 16 kHz mono .npy noise files (train and held-out rooms come from different shards)

Utterances are concatenated into ~60 s streams with short gaps so windows straddle utterance boundaries,
like a live microphone. Output: <out_dir>/<name>.emb.npy (float16 [N,96]) + <name>.idx.npy (int64 [S,2]
start,len per stream) + <name>.pool.npy (first M minutes of raw 16 kHz audio, for context/babble).
"""
import io
import os
import sys
import tarfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import soundfile as sf

import augment as A
import features as F


def utterances(src):
    if src.endswith(".parquet"):
        import pyarrow.parquet as pq
        pf = pq.ParquetFile(src)
        for b in pf.iter_batches(batch_size=64, columns=["audio"]):
            for item in b.column("audio").to_pylist():
                a, sr = sf.read(io.BytesIO(item["bytes"]), dtype="float32")
                if a.ndim > 1:
                    a = a.mean(1)
                yield A.resample(a, sr)
    elif src.endswith(".tar.gz"):
        with tarfile.open(src, "r:gz") as tf:
            for m in tf:
                if m.isfile() and m.name.endswith(".wav"):
                    a, sr = sf.read(io.BytesIO(tf.extractfile(m).read()), dtype="float32")
                    if a.ndim > 1:
                        a = a.mean(1)
                    yield A.resample(a, sr)
    else:
        raise SystemExit("unknown source " + src)


def streams(src, rng, seconds=60.0):
    buf, n = [], 0
    for u in utterances(src):
        gap = np.zeros(int(rng.uniform(0.15, 1.0) * F.SR), np.float32)
        buf += [u, gap]
        n += len(u) + len(gap)
        if n >= seconds * F.SR:
            yield np.concatenate(buf)
            buf, n = [], 0
    if n > 3 * F.SR:
        yield np.concatenate(buf)


def speech(argv):
    emb_onnx, out_dir, name, src = argv[:4]
    opts = dict(zip(argv[4::2], argv[5::2]))
    p_aug = float(opts.get("--augment", 0.6))
    pool_min = float(opts.get("--pool-min", 0))
    rng = np.random.default_rng(int(opts.get("--seed", 0)))
    os.makedirs(out_dir, exist_ok=True)
    emb = F.Embedder(emb_onnx, threads=4)
    bank = A.NoiseBank(opts.get("--noise", os.path.join(out_dir, "noise")))
    embs, idx, pool, total, pos = [], [], [], 0.0, 0
    for s in streams(src, rng):
        if pool_min and sum(map(len, pool)) < pool_min * 60 * F.SR:
            pool.append(s.copy())
        a = s
        lvl = rng.uniform(-42, -14)
        if rng.random() < p_aug:
            if rng.random() < 0.4:
                a = A.reverb(a, rng)
            if rng.random() < 0.4:
                a = A.colour(a, rng)
            a = A.set_level(a, lvl)
            noise, _ = bank.sample(len(a), rng)
            a = A.mix_noise(a, noise, rng.uniform(0, 30), lvl)
        else:
            a = A.set_level(a, lvl)
            a = a + rng.standard_normal(len(a)).astype(np.float32) * 10 ** (rng.uniform(-80, -60) / 20)
        a = np.clip(a, -1, 1)
        e = emb.clip(a).astype(np.float16)
        embs.append(e)
        idx.append((pos, len(e)))
        pos += len(e)
        total += len(s) / F.SR
        if len(idx) % 20 == 0:
            print(f"{name}: {total / 3600:.2f} h", flush=True)
    np.save(os.path.join(out_dir, f"{name}.emb.npy"), np.concatenate(embs))
    np.save(os.path.join(out_dir, f"{name}.idx.npy"), np.array(idx, np.int64))
    if pool:
        np.save(os.path.join(out_dir, f"{name}.pool.npy"), np.concatenate(pool).astype(np.float32))
    print(f"done {name}: {total / 3600:.2f} h, {pos} embeddings", flush=True)


def demand(argv):
    """demand <out_dir> <sub> <parquet ...>: every 3rd channel recording (channels of one room are near copies)."""
    import pyarrow.parquet as pq
    out_dir, sub, srcs = argv[0], argv[1], argv[2:]
    os.makedirs(os.path.join(out_dir, sub), exist_ok=True)
    k = 0
    for src in srcs:
        pf = pq.ParquetFile(src)
        for b in pf.iter_batches(batch_size=2, columns=["audio", "file_name"]):
            for item, name in zip(b.column("audio").to_pylist(), b.column("file_name").to_pylist()):
                k += 1
                if k % 3:
                    continue
                a, sr = sf.read(io.BytesIO(item["bytes"]), dtype="float32")
                if a.ndim > 1:
                    a = a[:, 0]
                a = A.resample(a, sr)
                np.save(os.path.join(out_dir, sub, f"demand{k:03d}.npy"), a)
                print(sub, k, name, f"{len(a) / F.SR:.0f}s", flush=True)


def noise(argv):
    """noise <emb_onnx> <out_dir> <name> <noise_dir> <minutes> <seed>: 60 s streams of room noise, synthetic music
    and coloured noise at random levels (no speech) -> <name>.emb/.idx."""
    emb_onnx, out_dir, name, noise_dir, minutes, seed = argv[:6]
    rng = np.random.default_rng(int(seed))
    emb = F.Embedder(emb_onnx, threads=4)
    bank = A.NoiseBank(noise_dir)
    embs, idx, pos = [], [], 0
    for _ in range(int(float(minutes))):
        a, _ = bank.sample(60 * F.SR, rng)
        a = A.set_level(a, rng.uniform(-50, -15))
        if rng.random() < 0.3:
            a = A.colour(a, rng)
        e = emb.clip(np.clip(a, -1, 1)).astype(np.float16)
        embs.append(e)
        idx.append((pos, len(e)))
        pos += len(e)
    np.save(os.path.join(out_dir, f"{name}.emb.npy"), np.concatenate(embs))
    np.save(os.path.join(out_dir, f"{name}.idx.npy"), np.array(idx, np.int64))
    print(f"done {name}: {minutes} min", flush=True)


if __name__ == "__main__":
    {"speech": speech, "demand": demand, "noise": noise}[sys.argv[1]](sys.argv[2:])
