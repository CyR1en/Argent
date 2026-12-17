import struct
import sys
import tempfile
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import probe  # noqa: E402

D65 = (0.3127, 0.3290)
# The ICC connection space's white, which Lightroom's ProPhoto profile states as its own (wtpt).
D50 = np.array([0.9642, 1.0, 0.8249])
REC2020 = [(0.708, 0.292), (0.170, 0.797), (0.131, 0.046)]
BRADFORD = np.array([[0.8951, 0.2664, -0.1614], [-0.7502, 1.7135, 0.0367], [0.0389, -0.0685, 1.0296]])


def _rgb_to_xyz(primaries, white_xy):
    P = np.array([[x / y, 1, (1 - x - y) / y] for x, y in primaries]).T
    W = np.array([white_xy[0] / white_xy[1], 1, (1 - white_xy[0] - white_xy[1]) / white_xy[1]])
    return P * np.linalg.solve(P, W)


def _bradford(source, target):
    s, t = BRADFORD @ source, BRADFORD @ target
    return np.linalg.inv(BRADFORD) @ np.diag(t / s) @ BRADFORD


_D65_TO_XYZ = _rgb_to_xyz(REC2020, D65)
REC2020_TO_XYZ_D50 = _bradford(_D65_TO_XYZ @ np.ones(3), D50) @ _D65_TO_XYZ


def scene_of(raw, stock, *flags, binary=None, out=None):
    with tempfile.TemporaryDirectory() as temporary:
        folder = Path(out or temporary)
        probe.spike(raw, folder, stock, *flags, "--scene-out", folder / "scene.npy", binary=binary)
        return np.load(folder / "scene.npy")


def print_of(raw, stock, scene, *flags, binary=None, out=None):
    with tempfile.TemporaryDirectory() as temporary:
        folder = Path(out or temporary)
        folder.mkdir(parents=True, exist_ok=True)
        np.save(folder / "scene.npy", np.ascontiguousarray(scene, dtype=np.float32))
        probe.spike(raw, folder, stock, *flags, "--scene-in", folder / "scene.npy", "--print-out", folder / "print.npy",
                    binary=binary)
        return np.load(folder / "print.npy")


def print_xyz(print_array):
    return print_array @ REC2020_TO_XYZ_D50.astype(np.float32).T


def lightroom_xyz(path):
    image, icc = probe.read_tiff(path)
    gamma = probe.icc_gamma(icc) if icc else None
    if gamma is None:
        raise SystemExit(f"{path}: expected an export with a pure-gamma matrix profile, such as ProPhoto RGB")
    count = struct.unpack(">I", icc[128:132])[0]
    tags = {}
    for i in range(count):
        signature, offset, _ = struct.unpack(">4sII", icc[132 + 12 * i:144 + 12 * i])
        tags[signature] = offset
    columns = [[v / 65536 for v in struct.unpack(">3i", icc[tags[s] + 8:tags[s] + 20])] for s in (b"rXYZ", b"gXYZ", b"bXYZ")]
    return np.power(image, gamma) @ np.array(columns, dtype=np.float32)
