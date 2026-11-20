"""Convert the speech-embedding CNN (openWakeWord's embedding_model.onnx = Google speech_embedding, Apache-2.0)
to Core ML, and check parity against onnxruntime and the mel recipe in features.py.

usage: python -I convert_embedding.py <embedding_model.onnx> <melspectrogram.onnx> <out_dir>
Writes <out_dir>/WakeEmbedding.mlpackage (fp32 ML program, input "mel" [B,76,32,1] -> "embedding" [B,96]).
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import numpy as np
import torch
import coremltools as ct
import onnx
from onnx import numpy_helper as nh
import onnxruntime as ort

import features as F

emb_onnx, mel_onnx, out_dir = sys.argv[1:4]
os.makedirs(out_dir, exist_ok=True)
rng = np.random.default_rng(0)

# 1) mel recipe parity vs openWakeWord's ONNX mel (ignoring its top-db clamp, which only touches near-silence)
audio = (rng.standard_normal(16000 * 2) * 0.05).astype(np.float32)
t = np.arange(len(audio)) / 16000
audio += 0.3 * np.sin(2 * np.pi * 440 * t).astype(np.float32)
ref = ort.InferenceSession(mel_onnx).run(None, {"input": (audio * 32767)[None]})[0].squeeze() / 10 + 2
ours = F.mel(audio)
print("mel frames", ref.shape, ours.shape, "max |diff|", float(np.abs(ref - ours).max()))
assert ref.shape == ours.shape and np.abs(ref - ours).max() < 1e-3

# 2) ONNX -> torch -> Core ML
def build_torch(path):
    """The graph is a plain chain (Reshape, [Conv, LeakyRelu, Max(-0.4)] x 19, 5 MaxPools, Conv, Reshape):
    rebuild it as a torch Sequential that coremltools converts cleanly."""
    g = onnx.load(path).graph
    init = {t.name: nh.to_array(t) for t in g.initializer}
    layers = []
    for n in g.node:
        a = {x.name: onnx.helper.get_attribute_value(x) for x in n.attribute}
        if n.op_type == "Conv":
            w = init[n.input[1]]
            b = init[n.input[2]] if len(n.input) > 2 else None
            pads = a.get("pads", [0, 0, 0, 0])
            assert pads[0] == pads[2] and pads[1] == pads[3] and a.get("strides", [1, 1]) == [1, 1]
            c = torch.nn.Conv2d(w.shape[1], w.shape[0], tuple(w.shape[2:]), padding=(pads[0], pads[1]), bias=b is not None)
            c.weight.data = torch.from_numpy(w.copy())
            if b is not None:
                c.bias.data = torch.from_numpy(b.copy())
            layers.append(c)
        elif n.op_type == "LeakyRelu":
            layers.append(torch.nn.LeakyReLU(a["alpha"]))
        elif n.op_type == "Max":
            v = float(init[n.input[1]].reshape(-1)[0])
            layers.append(Floor(v))
        elif n.op_type == "MaxPool":
            assert sum(a.get("pads", [0] * 4)) == 0
            layers.append(torch.nn.MaxPool2d(tuple(a["kernel_shape"]), tuple(a["strides"])))
        elif n.op_type == "Reshape":
            pass
        else:
            raise SystemExit(f"unexpected op {n.op_type}")
    return torch.nn.Sequential(*layers)


class Floor(torch.nn.Module):
    def __init__(self, v):
        super().__init__()
        self.v = v

    def forward(self, x):
        return torch.clamp(x, min=self.v)


class Wrap(torch.nn.Module):
    def __init__(self, m):
        super().__init__()
        self.m = m

    def forward(self, x):  # [B,76,32,1] -> [B,1,76,32] (a reshape in the original graph)
        return self.m(x.reshape(-1, 1, 76, 32)).reshape(-1, F.EMB_DIM)

tm = Wrap(build_torch(emb_onnx)).eval()
x = torch.from_numpy(rng.standard_normal((4, 76, 32, 1)).astype(np.float32))
sess = ort.InferenceSession(emb_onnx)
r = sess.run(None, {sess.get_inputs()[0].name: x.numpy()})[0].reshape(-1, 96)
with torch.no_grad():
    y = tm(x).numpy()
print("torch vs onnx", float(np.abs(y - r).max()))
traced = torch.jit.trace(tm, x[:1])
mlm = ct.convert(
    traced,
    inputs=[ct.TensorType(name="mel", shape=(ct.RangeDim(1, 64, default=1), 76, 32, 1))],
    outputs=[ct.TensorType(name="embedding")],
    convert_to="mlprogram",
    compute_precision=ct.precision.FLOAT32,
    minimum_deployment_target=ct.target.macOS14,
)
mlm.short_description = "Speech embedding (Google speech_embedding via openWakeWord, Apache-2.0): 76x32 log-mel -> 96-d"
path = os.path.join(out_dir, "WakeEmbedding.mlpackage")
mlm.save(path)
cm = ct.models.MLModel(path, compute_units=ct.ComputeUnit.CPU_ONLY)
z = cm.predict({"mel": x.numpy()})["embedding"].reshape(-1, 96)
print("coreml vs onnx", float(np.abs(z - r).max()))
assert np.abs(z - r).max() < 1e-3
print("saved", path)
