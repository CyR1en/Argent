"""Compares runs of `argent-spike ready`: medians, how sure the difference is, and whether what was made is the same."""
import glob
import json
import random
import statistics as st
import sys


def load(paths):
    times, digests, notes = {}, {}, {}
    for path in paths:
        run = json.load(open(path))
        for name, values in run["times"].items():
            times.setdefault(name, []).extend(values)
        for name, value in run["digests"].items():
            digests.setdefault(name, set()).add(value)
        notes.update(run["notes"])
    return times, digests, notes


def interval(base, new, rounds=2000):
    """The middle 95 % of new/base over resampled medians. Few samples give a wide one, which is the point."""
    pick = random.Random(1)
    ratios = sorted(st.median(pick.choices(new, k=len(new))) / st.median(pick.choices(base, k=len(base))) for _ in range(rounds))
    return ratios[int(0.025 * rounds)], ratios[int(0.975 * rounds)]


def show(path):
    times, digests, notes = load([path])
    for name, values in sorted(times.items()):
        print(f"{name:34} {st.median(values):10.1f} ms   min {min(values):9.1f}  max {max(values):9.1f}  n {len(values)}")
    for name, value in sorted({**{k: ' '.join(v) for k, v in digests.items()}, **notes}.items()):
        print(f"{name:34} {value}")


def ab(folder):
    base, new = (load(sorted(glob.glob(f"{folder}/{side}-*.json"))) for side in ("base", "new"))
    print(f"{'':34} {'base':>9} {'new':>9}   new/base (95 %)          n")
    for name in sorted(set(base[0]) | set(new[0])):
        a, b = base[0].get(name), new[0].get(name)
        if not a or not b:
            print(f"{name:34} {'only in ' + ('new' if b else 'base')}")
            continue
        low, high = interval(a, b)
        few = min(len(a), len(b)) < 4
        verdict = "few samples" if few else "FASTER" if high < 0.97 else "SLOWER" if low > 1.03 else "same"
        print(f"{name:34} {st.median(a):9.1f} {st.median(b):9.1f}   {st.median(b) / st.median(a):5.2f} ({low:4.2f} to {high:4.2f})  {len(a)}/{len(b)}  {verdict}")
    changed = False
    for name in sorted(set(base[1]) | set(new[1])):
        a, b = base[1].get(name, set()), new[1].get(name, set())
        same = a == b and len(a) == 1 and "UNSTABLE" not in a
        changed |= not same
        print(f"{name:34} {'identical' if same else f'DIFFERENT  base {sorted(a)}  new {sorted(b)}'}")
    for name in sorted(set(base[2]) | set(new[2])):
        print(f"{name:34} base {base[2].get(name)}  |  new {new[2].get(name)}")
    print("OUTPUT CHANGED" if changed else "output identical")
    return 3 if changed else 0


if __name__ == "__main__":
    sys.exit(show(sys.argv[2]) if sys.argv[1] == "show" else ab(sys.argv[2]))
