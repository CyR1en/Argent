import os
import subprocess
import sys
from pathlib import Path

import numpy as np

KIT = Path(__file__).resolve().parents[1] / "lightroom-probe"
sys.path.insert(0, str(KIT))
import fit_colour as C  # noqa: E402

SCENE_STAGES = {"--dehaze": KIT / "fit_dehaze.py", "--clarity": KIT / "fit_clarity_round2.py",
                "--texture": KIT / "fit_clarity_round2.py"}
PRINT_STAGES = ("saturation", "vibrance")


def launcher(folder):
    path = Path(folder) / "argent-spike"
    path.write_text(f"#!/bin/sh\nexec {sys.executable} -I {Path(__file__).resolve()} \"$@\"\n")
    path.chmod(0o755)
    return path


def print_stage(args):
    slider = next(s for s in PRINT_STAGES if f"--{s}" in args)
    i = args.index(f"--{slider}")
    value = int(float(args[i + 1]))
    del args[i:i + 2]
    run = subprocess.run([str(C.SPIKE), *args])
    if run.returncode or not value:
        return run.returncode
    path = args[args.index("--print-out") + 1]
    stock = Path(args[args.index("--stock") + 1]).name
    v = C.stage_variant(slider, value, stock, C.fitted_strengths())
    P = C.vibrance_constants()["hsv"]["constants"]
    np.save(path, C.chunked(lambda c: next(iter(C.METHODS[v[2]](c, value / 100, [v[3]], P))), np.load(path)))
    return 0


def main(args):
    for flag, script in SCENE_STAGES.items():
        if flag in args:
            os.execv(sys.executable, [sys.executable, "-I", str(script), "emulate-spike", *args])
    if any(f"--{s}" in args for s in PRINT_STAGES):
        return print_stage(list(args))
    os.execv(str(C.SPIKE), [str(C.SPIKE), *args])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
