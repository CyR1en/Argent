"""Replay recorded slider samples without a lane app. Run with python3 -B."""

from random import Random

import timing_scores as timing

SEED = 20261203
TRIALS = 50_000
FRAME_MS = 1000 / 120
PASS_BAR = 19 * TRIALS // 20
DETECTION_BAR = 9 * TRIALS // 10

SAME_TREE = {
    "S2 FINAL quiet/quiet": (
        [34.9, 38.1, 45.0, 41.6, 54.1, 35.5, 54.0, 41.6, 45.6, 41.6],
        [46.3, 29.8, 41.5, 41.6, 51.5, 29.7, 41.6, 29.6, 40.2, 41.6],
    ),
    "S2 FINAL quiet/pictures": (
        [35.9, 43.8, 29.9, 41.4, 34.4, 41.6, 50.2, 35.6, 29.3, 35.1],
        [32.8, 33.5, 54.3, 29.9, 41.1, 41.6, 33.2, 34.4, 36.4, 35.1],
    ),
    "G4 view-frame smoke": ([32.4, 32.4, 32.4, 32.4, 32.3, 32.4], [32.4, 32.2, 30.9, 24.4, 24.2, 32.4]),
    "G4 view-roll smoke": ([32.5, 32.5, 32.5, 32.5, 32.5, 32.5], [24.3, 32.3, 32.4, 31.6, 24.4, 28.1]),
}
HISTORICAL = {
    "row 06 historical": ([43.9, 45.3, 41.1, 44.7, 34.9], [28.6, 38.2, 45.9, 28.6, 40.0]),
    "row 06 retake": ([42.4, 41.0, 41.0, 41.0, 41.0], [44.5, 42.2, 28.2, 29.6, 38.4]),
    "row 30 main/FINAL": ([47.0, 41.1, 63.0, 45.1, 30.3], [52.0, 28.7, 42.4, 28.5, 36.1]),
    "row 30 retake": ([58.8, 48.0, 40.9, 29.6, 46.5], [37.5, 37.9, 36.2, 27.5, 37.3]),
}


def by_condition(quiet, loaded):
    pairs = list(zip(quiet, loaded))
    return pairs[::2], pairs[1::2]


def by_position(quiet, loaded):
    # Keep each recorded first and second observation together and reassign
    # them to opposite conditions on every other future pair.
    pairs = [(b, a) if i % 2 else (a, b) for i, (a, b) in enumerate(zip(quiet, loaded))]
    return pairs, [(b, a) for a, b in pairs]


def share(count):
    return f"{count}/{TRIALS} ({100 * count / TRIALS:.3f}%)"


def slider_replay(name, strata):
    random = Random(SEED)
    hard, old, old_five = 0, 0, 0
    slack = []
    for _ in range(TRIALS):
        quiet, loaded = zip(*(random.choice(strata[i % 2]) for i in range(timing.SLIDER_PAIRS)))
        cap, spread = timing.slider_clauses(quiet, loaded)
        hard += cap.passed
        old += max(loaded) <= min(100, max(quiet))
        old_five += max(loaded[:5]) <= min(100, max(quiet[:5]))
        slack.append(spread.limit - spread.value)

    passed = sum(value >= 0 for value in slack)
    frames = next(frames for frames in range(1, 13)
                  if sum(value < frames * FRAME_MS for value in slack) >= DETECTION_BAR)
    delay = frames * FRAME_MS
    before = sum(value < (frames - 1) * FRAME_MS for value in slack)
    caught = sum(value < delay for value in slack)
    print(f"{name}, n={timing.SLIDER_PAIRS}, hard {share(hard)}, R1 {share(passed)}, "
          f"old {share(old)}, old first five {share(old_five)}")
    print(f"  detection {frames} display frames ({delay:.12g} ms), "
          f"preceding step {share(before)}, at threshold {share(caught)}")
    assert min(hard, passed) >= PASS_BAR
    assert before < DETECTION_BAR <= caught
    return frames


def planted_changes():
    quiet, loaded = SAME_TREE["S2 FINAL quiet/pictures"]
    hard, spread = timing.slider_clauses(quiet, [value + 3 * FRAME_MS for value in loaded])
    assert hard.passed and not spread.passed
    hard, spread = timing.slider_clauses(quiet, [101, *loaded[1:]])
    assert not hard.passed and spread.passed
    assert all(clause.passed for clause in timing.slider_clauses([100], [100]))
    print("Planted slider failures caught: +3 display frames and one 101 ms sample.")


def main():
    print(f"Seed {SEED}, {TRIALS} resamples per series, {timing.SLIDER_PAIRS} pairs.")
    assert timing.SLIDER_PAIRS == 10
    assert [timing.arm_order(i)[0] for i in range(1, timing.SLIDER_PAIRS + 1)] == ["baseline", "head"] * 5
    for name, (quiet, loaded) in {**SAME_TREE, **HISTORICAL}.items():
        print(name)
        failures = timing.report_slider(quiet, loaded)
        assert not failures, (name, failures)
    planted_changes()
    detection = []
    for name, (quiet, loaded) in SAME_TREE.items():
        for label, stratify in (("by condition", by_condition), ("by position", by_position)):
            detection.append(slider_replay(f"{name}, {label}", stratify(quiet, loaded)))
    print(f"Worst 90% detection threshold: {max(detection)} display frames ({max(detection) * FRAME_MS:.12g} ms).")


if __name__ == "__main__":
    main()
