"""CAM++ (PyTorch) -> Core ML ML Program with a flexible time axis, plus parity + latency checks.

usage: convert.py <root> <scripts> <model: vox|zhen> <precision: fp32|fp16> <out_dir>
Input  `feats`: [1, T, 80] mean-normalised Kaldi fbank, T in 40...6000 frames (0.42-60 s).
Output `embedding`: [1, D] (not normalised).
"""
import sys, time, os, json
import numpy as np
import torch
import coremltools as ct

root, scripts, name, prec, out = sys.argv[1:6]
sys.path.insert(0, scripts)
import campplus as C

model = C.load(name, root)
dim = C.MODELS[name][1]
example = torch.randn(1, 300, 80)
with torch.no_grad():
    traced = torch.jit.trace(model, example)

mlmodel = ct.convert(
    traced,
    inputs=[ct.TensorType(name="feats", shape=(1, ct.RangeDim(40, 6000, default=200), 80), dtype=np.float32)],
    outputs=[ct.TensorType(name="embedding", dtype=np.float32)],
    convert_to="mlprogram",
    compute_precision=ct.precision.FLOAT32 if prec == "fp32" else ct.precision.FLOAT16,
    minimum_deployment_target=ct.target.macOS14,
)
mlmodel.short_description = f"CAM++ speaker embedding ({name}, 3D-Speaker, Apache-2.0). feats [1,T,80] -> embedding [1,{dim}]"
mlmodel.author = "3D-Speaker (Alibaba DAMO); Core ML conversion for Omi"
mlmodel.license = "Apache-2.0"
os.makedirs(out, exist_ok=True)
pkg = f"{out}/CAMPPlus_{name}_{prec}.mlpackage"
mlmodel.save(pkg)

# Parity over many lengths (random fbank-like features and real speech).
import soundfile as sf
wav = torch.tensor(sf.read(f"{root}/dl/w_vox/speaker1_a_en_16k.wav", dtype="float32")[0])
results = {}
for cu_name, cu in [("cpu", ct.ComputeUnit.CPU_ONLY), ("cpu_gpu", ct.ComputeUnit.CPU_AND_GPU), ("all", ct.ComputeUnit.ALL)]:
    m = ct.models.MLModel(pkg, compute_units=cu)
    worst = 1.0
    for secs in [0.45, 0.6, 0.9, 1.0, 1.37, 1.5, 2.0, 2.02, 2.5, 3.0, 3.99, 5.0, 7.3]:
        n = int(secs * 16000)
        w = wav[:n] if n <= len(wav) else wav.repeat(int(np.ceil(n / len(wav))))[:n]
        f = C.fbank(w).unsqueeze(0)
        with torch.no_grad():
            ref = model(f)[0].numpy()
        got = m.predict({"feats": f.numpy()})["embedding"][0]
        cos = float(ref @ got / np.linalg.norm(ref) / np.linalg.norm(got))
        worst = min(worst, cos)
    f2 = C.fbank(wav[:32000]).unsqueeze(0).numpy()
    for _ in range(3):
        m.predict({"feats": f2})
    t = time.time()
    for _ in range(20):
        m.predict({"feats": f2})
    ms = (time.time() - t) / 20 * 1000
    results[cu_name] = {"worst_cos": worst, "ms_2s": round(ms, 2)}
    print(cu_name, results[cu_name], flush=True)
json.dump(results, open(f"{out}/parity_{name}_{prec}.json", "w"), indent=1)
