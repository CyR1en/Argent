"""The canary of a converted mask model: its output hash on one fixed picture, which names what the model computes when the file's own hash cannot
(conversions are not byte-deterministic).
"""
import argparse, asyncio, hashlib, sys, warnings
warnings.filterwarnings("ignore")
import numpy as np
from pathlib import Path
from PIL import Image

MEAN = np.array([0.485, 0.456, 0.406], np.float32)[:, None, None]
STD = np.array([0.229, 0.224, 0.225], np.float32)[:, None, None]


def tensor(kind, picture):
    rgb = np.asarray(Image.open(picture).convert("RGB"))
    if rgb.shape != (512, 768, 3):
        sys.exit(f"the canary picture is {rgb.shape[1]} x {rgb.shape[0]}, not 768 x 512")
    if kind == "eomt":
        content, side = rgb, 768
    else:
        content, side = rgb[4:508, 6:762], 756
    top = (side - content.shape[0]) // 2
    square = np.concatenate([np.repeat(content[:1], top, 0), content, np.repeat(content[-1:], side - top - content.shape[0], 0)], 0)
    planar = square.transpose(2, 0, 1).astype(np.float32)
    x = (((planar / np.float32(255)) - MEAN) / STD).astype(np.float16)
    return x.reshape((1, 3, side, side) if kind == "eomt" else (1, 1, 3, side, side))


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--kind", required=True, choices=["da3", "eomt"]); ap.add_argument("--model", required=True); ap.add_argument("--picture", required=True)
    args = ap.parse_args()
    from coreai.runtime import AIModel, NDArray
    x = np.ascontiguousarray(tensor(args.kind, args.picture))
    print("INPUT " + hashlib.sha256(x.tobytes()).hexdigest(), flush=True)
    model = await AIModel.load(Path(args.model)); fn = model.load_function("main")
    names = ["maps"] if args.kind == "eomt" else ["sky", "depth"]
    hashes = set()
    for _ in range(3):
        out = await fn({"image": NDArray(x)}); h = hashlib.sha256()
        for name in names:
            h.update(np.ascontiguousarray(out[name].numpy().astype(np.float16)).tobytes())
        hashes.add(h.hexdigest())
    print(("CANARY " + hashes.pop()) if len(hashes) == 1 else "CANARY unstable: %d distinct hashes" % len(hashes), flush=True)


asyncio.run(main())
