import hashlib
import json
from pathlib import Path
import sys

import numpy as np
import onnxruntime as ort
from tokenizers import Tokenizer

root = Path(sys.argv[1])
for name, digest in {
    "tokenizer.json": "da0e79933b9ed51798a3ae27893d3c5fa4a201126cef75586296df9b4d2c62a0",
    "model.onnx": "759c3cd2b7fe7e93933ad23c4c9181b7396442a2ed746ec7c1d46192c469c46e",
}.items():
    with (root / name).open("rb") as source:
        if hashlib.file_digest(source, "sha256").hexdigest() != digest:
            raise ValueError(f"Unexpected MiniLM file: {name}")

tokenizer = Tokenizer.from_file(str(root / "tokenizer.json"))
tokenizer.enable_padding()
tokenizer.enable_truncation(max_length=256)
options = ort.SessionOptions()
options.intra_op_num_threads = 1
model = ort.InferenceSession(root / "model.onnx", options, providers=["CPUExecutionProvider"])

while header := sys.stdin.buffer.read(4):
    texts = json.loads(sys.stdin.buffer.read(int.from_bytes(header, "big")))
    batch = tokenizer.encode_batch(texts)
    mask = np.array([row.attention_mask for row in batch], dtype=np.int64)
    hidden = model.run(None, {
        "input_ids": np.array([row.ids for row in batch], dtype=np.int64),
        "attention_mask": mask,
        "token_type_ids": np.zeros_like(mask),
    })[0]
    vectors = (hidden * mask[..., None]).sum(axis=1) / mask.sum(axis=1, keepdims=True)
    vectors /= np.linalg.norm(vectors, axis=1, keepdims=True)
    data = json.dumps(vectors.tolist()).encode()
    sys.stdout.buffer.write(len(data).to_bytes(4, "big") + data)
    sys.stdout.buffer.flush()
