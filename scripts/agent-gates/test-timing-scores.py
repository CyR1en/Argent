"""Replay recorded timing samples without a lane app. Run with python3 -B."""

from math import ceil
from random import Random
from statistics import median

import timing_scores as timing

SEED = 20261203
TRIALS = 50_000
FRAME_MS = 1000 / 120
PASS_BAR = 19 * TRIALS // 20
DETECTION_BAR = 9 * TRIALS // 10

SLIDER = {
    "S2 FINAL quiet/quiet": (
        [34.9, 38.1, 45.0, 41.6, 54.1, 35.5, 54.0, 41.6, 45.6, 41.6],
        [46.3, 29.8, 41.5, 41.6, 51.5, 29.7, 41.6, 29.6, 40.2, 41.6],
    ),
    "S2 FINAL quiet/pictures": (
        [35.9, 43.8, 29.9, 41.4, 34.4, 41.6, 50.2, 35.6, 29.3, 35.1],
        [32.8, 33.5, 54.3, 29.9, 41.1, 41.6, 33.2, 34.4, 36.4, 35.1],
    ),
    "row 06 historical": ([43.9, 45.3, 41.1, 44.7, 34.9], [28.6, 38.2, 45.9, 28.6, 40.0]),
    "row 06 retake": ([42.4, 41.0, 41.0, 41.0, 41.0], [44.5, 42.2, 28.2, 29.6, 38.4]),
    "row 30 main/FINAL": ([47.0, 41.1, 63.0, 45.1, 30.3], [52.0, 28.7, 42.4, 28.5, 36.1]),
    "row 30 retake": ([58.8, 48.0, 40.9, 29.6, 46.5], [37.5, 37.9, 36.2, 27.5, 37.3]),
}
PEAK = {
    "S3 FINAL quiet/pictures": ([1019, 1027, 1021, 1019, 1021, 1018], [948, 953, 948, 945, 965, 958]),
    "S3 P18 quiet/pictures": ([1020, 1019, 1016, 1023, 1020, 1018], [951, 953, 950, 946, 963, 954]),
    "row 08 P18 same-tree": ([933, 941, 975], [1087, 898, 932]),
    "row 08 historical": ([917, 928, 950], [1089, 932, 925]),
    "row 31 main/FINAL": ([1222, 1220, 1454], [1223, 1224, 1237]),
    "row 37 P07 by hand": ([1371, 1608, 1564], [1439, 1246, 1238]),
}
# (Peak MiB, elapsed seconds) from the five-frame receipts. Divide by the
# recorded elapsed value as the gate does, leaving the resulting fps unrounded.
DEVELOP = {
    "S4 FINAL hand/hand": (
        [(1244, 6.83), (1248, 6.60), (1249, 6.76), (1245, 6.64), (1233, 6.73),
         (1264, 6.61), (1227, 6.80), (1234, 6.79), (1256, 6.64), (1248, 6.61)],
        [(1241, 6.83), (1241, 6.59), (1251, 6.75), (1219, 6.63), (1229, 6.82),
         (1231, 6.65), (1230, 6.64), (1240, 6.88), (1227, 6.85), (1237, 6.82)],
    ),
    "S4 FINAL hand/agent": (
        [(1295, 6.49), (1246, 6.84), (1241, 6.86), (1225, 6.83), (1228, 6.84),
         (1257, 6.67), (1233, 6.83), (1232, 6.78), (1496, 6.36), (1236, 6.80)],
        [(1251, 6.78), (1256, 6.71), (1234, 6.78), (1229, 6.86), (1229, 6.59),
         (1228, 6.70), (1226, 6.66), (1232, 6.70), (1262, 6.84), (1248, 6.58)],
    ),
    "S4 P20 parent/head": (
        [(1206, 7.50), (1196, 7.63), (1201, 7.64), (1213, 7.58), (1211, 7.54),
         (1210, 7.65), (1422, 7.18), (1218, 7.56), (1243, 6.63), (1248, 6.61)],
        [(1200, 7.67), (1239, 7.70), (1204, 7.67), (1205, 7.52), (1231, 7.64),
         (1235, 7.55), (1222, 7.35), (1431, 7.10), (1235, 6.66), (1217, 6.63)],
    ),
    "row 26 P20 parent/head": (
        [(1168, 7.77), (1191, 7.22), (1203, 7.32)],
        [(1294, 7.25), (1432, 6.70), (1217, 7.68)],
    ),
}


def score_recordings():
    for cases, score in ((SLIDER, timing.slider_clauses), (PEAK, timing.peak_clauses)):
        for name, (baseline, head) in cases.items():
            failures = timing.report(name, baseline, head, score(baseline, head))
            assert not failures, (name, failures)
    for name, (baseline, head) in DEVELOP.items():
        base_peaks, base_rates = develop_metrics(baseline)
        head_peaks, head_rates = develop_metrics(head)
        clauses = timing.peak_clauses(base_peaks, head_peaks)
        # This three-pair comparison used different trees and still fails the
        # relative clause. Preserve it alongside the longer same-tree replay.
        expected = [clauses[1].name] if name == "row 26 P20 parent/head" else []
        assert timing.report(name + " peak", base_peaks, head_peaks, clauses) == expected
        assert not timing.report(name + " rate", base_rates, head_rates, timing.rate_clauses(base_rates, head_rates))


def develop_metrics(samples):
    return [peak for peak, _ in samples], [5 / seconds for _, seconds in samples]


def by_condition(baseline, head):
    pairs = list(zip(baseline, head))
    return pairs[::2], pairs[1::2]


def by_position(baseline, head, *, alternated=True):
    # Under an order-only null, keep first and second together. Assign the
    # positions to opposite conditions on every other future pair.
    pairs = [(b, a) if alternated and i % 2 else (a, b) for i, (a, b) in enumerate(zip(baseline, head))]
    return pairs, [(b, a) for a, b in pairs]


def resample(strata, count, random):
    return zip(*(random.choice(strata[i % 2]) for i in range(count)))


def share(count):
    return f"{count}/{TRIALS} ({100 * count / TRIALS:.3f}%)"


def slider_replay(name, strata, count):
    random = Random(SEED)
    hard, old, old_five = 0, 0, 0
    r1, r2 = [], []
    for _ in range(TRIALS):
        a, b = resample(strata, count, random)
        cap, spread = timing.slider_clauses(a, b)
        hard += cap.passed
        old += max(b) <= min(100, max(a))
        old_five += max(b[:5]) <= min(100, max(a[:5]))
        r1.append(spread.limit - spread.value)
        r2.append(1.10 * median(a) - median(b))

    print(f"{name}, n={count}, slider hard {share(hard)}, old {share(old)}, old first five {share(old_five)}")
    assert hard >= PASS_BAR
    for rule, slack in (("R1", r1), ("R2", r2)):
        passed = sum(value >= 0 for value in slack)
        frames = next(frames for frames in range(1, 13)
                      if sum(value < frames * FRAME_MS for value in slack) >= DETECTION_BAR)
        before = sum(value < (frames - 1) * FRAME_MS for value in slack)
        caught = sum(value < frames * FRAME_MS for value in slack)
        print(f"  {rule} pass {share(passed)}, detection {frames} display frames, "
              f"preceding step {share(before)}, at threshold {share(caught)}")
        yield rule, passed, frames


def overlap_effects():
    effects = []
    for title, arm, overlap in (("S4 FINAL hand/agent", 0, (0, 8)),
                                ("S4 P20 parent/head", 0, (6,)),
                                ("S4 P20 parent/head", 1, (7,))):
        peaks, rates = develop_metrics(DEVELOP[title][arm])
        typical_peak = median(p for i, p in enumerate(peaks) if i not in overlap)
        typical_rate = median(r for i, r in enumerate(rates) if i not in overlap)
        effects.extend((peaks[i] - typical_peak, rates[i] / typical_rate) for i in overlap)
    return effects


def with_second_mode(samples, random, effects):
    for peak, rate in samples:
        if random.randrange(60) < 4:
            peak_rise, speedup = random.choice(effects)
            peak += peak_rise
            rate *= speedup
        yield peak, rate


def detection(label, thresholds):
    # Report the first 0.01 percentage point step that exceeds the empirical
    # 90th-percentile boundary. Equality passes the production comparison.
    boundary = sorted(thresholds)[ceil(0.9 * TRIALS) - 1]
    step = max(0, int(boundary * 10_000))
    while step / 10_000 <= boundary:
        step += 1
    before = sum(value < (step - 1) / 10_000 for value in thresholds)
    caught = sum(value < step / 10_000 for value in thresholds)
    eight = sum(value < 0.08 for value in thresholds)
    assert before < DETECTION_BAR <= caught
    print(f"  {label} detection {step / 100:.2f}%, preceding step {share(before)}, "
          f"at threshold {share(caught)}, at 8% {share(eight)}")
    return step


def develop_replay(name, strata, count, effects, *, score_rate=False):
    random = Random(SEED)
    cap, peak, rate = 0, 0, 0
    old_peak, old_peak_three, old_rate, old_rate_three = 0, 0, 0, 0
    peak_thresholds, rate_thresholds = [], []
    for _ in range(TRIALS):
        a, b = resample(strata, count, random)
        ap, ar = zip(*with_second_mode(a, random, effects))
        bp, br = zip(*with_second_mode(b, random, effects))
        hard, relative = timing.peak_clauses(ap, bp)
        cap += hard.passed
        peak += relative.passed
        peak_thresholds.append(relative.limit / relative.value - 1)
        paired_peak = [y <= min(2000, 1.05 * x) for x, y in zip(ap, bp)]
        old_peak += all(paired_peak)
        old_peak_three += all(paired_peak[:3])
        if score_rate:
            (relative_rate,) = timing.rate_clauses(ar, br)
            rate += relative_rate.passed
            rate_thresholds.append(1 - relative_rate.limit / relative_rate.value)
            paired_rate = [y >= 0.95 * x for x, y in zip(ar, br)]
            old_rate += all(paired_rate)
            old_rate_three += all(paired_rate[:3])

    print(f"{name}, n={count}, peak hard {share(cap)}, peak relative {share(peak)}, "
          f"old peak {share(old_peak)}, old peak first three {share(old_peak_three)}")
    peak_detection = detection("peak rise", peak_thresholds)
    rate_detection = None
    if score_rate:
        print(f"  rate relative {share(rate)}, old rate {share(old_rate)}, old rate first three {share(old_rate_three)}")
        rate_detection = detection("rate drop", rate_thresholds)
    return min(cap, peak, rate if score_rate else TRIALS), peak_detection, rate_detection


def planted_changes():
    quiet, loaded = SLIDER["S2 FINAL quiet/pictures"]
    quiet, loaded = quiet[:timing.SLIDER_PAIRS], loaded[:timing.SLIDER_PAIRS]
    hard, spread = timing.slider_clauses(quiet, [value + 2 * FRAME_MS for value in loaded])
    assert hard.passed and not spread.passed
    hard, spread = timing.slider_clauses(quiet, [101, *loaded[1:]])
    assert not hard.passed and spread.passed

    arm = DEVELOP["S4 FINAL hand/hand"][0][:timing.AGENT_DEVELOP_PAIRS]
    peaks, rates = develop_metrics(arm)
    hard, relative = timing.peak_clauses(peaks, [peak * 1.08 for peak in peaks])
    assert hard.passed and not relative.passed
    for baseline, head in ((peaks, [2001, *peaks[1:]]), ([2001, *peaks[1:]], peaks)):
        hard, relative = timing.peak_clauses(baseline, head)
        assert not hard.passed and relative.passed
    (rate,) = timing.rate_clauses(rates, [fps * 0.92 for fps in rates])
    assert not rate.passed
    assert all(clause.passed for clause in timing.slider_clauses([100], [100]))
    assert all(clause.passed for clause in timing.peak_clauses([2000], [2000]))
    assert all(clause.passed for clause in timing.peak_clauses([1000], [1050]))
    assert all(clause.passed for clause in timing.rate_clauses([1], [0.95]))
    print("Planted failures caught: +2 display frames, +8% peak, -8% rate, 101 ms, 2,001 MiB in either arm.")


def main():
    print(f"Seed {SEED}, {TRIALS} resamples per series and pair count.")
    assert [timing.arm_order(i)[0] for i in range(1, 7)] == ["baseline", "head"] * 3
    score_recordings()
    planted_changes()
    slider_detection = []
    for name in ("S2 FINAL quiet/quiet", "S2 FINAL quiet/pictures"):
        for label, stratify in (("by condition", by_condition), ("by position", by_position)):
            for count in (timing.SLIDER_PAIRS, 10, 15):
                for rule, passed, frames in slider_replay(f"{name}, {label}", stratify(*SLIDER[name]), count):
                    if count == timing.SLIDER_PAIRS and rule == "R1":
                        assert passed >= PASS_BAR
                        slider_detection.append(frames)

    effects = overlap_effects()
    print(f"Observed second-mode (MiB rise, rate multiplier) deltas at 4/60 per arm: {effects}")
    peak_detection = []
    for name in ("S3 FINAL quiet/pictures", "S3 P18 quiet/pictures", "row 08 P18 same-tree"):
        baseline, head = ([(p, 1) for p in side] for side in PEAK[name])
        if name == "row 08 P18 same-tree":
            strata = by_position(baseline, head, alternated=False)
            for count in range(6, timing.LOADED_DEVELOP_PAIRS):
                passed, _, _ = develop_replay(name, strata, count, effects)
                assert passed < PASS_BAR
        else:
            strata = by_condition(baseline, head)
        passed, power, _ = develop_replay(name, strata, timing.LOADED_DEVELOP_PAIRS, effects)
        assert passed >= PASS_BAR
        peak_detection.append(power)

    name = "S4 FINAL hand/hand"
    baseline, head = (list(zip(*develop_metrics(side))) for side in DEVELOP[name])
    passed, agent_peak, agent_rate = develop_replay(
        name, by_condition(baseline, head), timing.AGENT_DEVELOP_PAIRS, effects, score_rate=True)
    assert passed >= PASS_BAR
    print(f"90% detection: slider {max(slider_detection)} frames, loaded develop peak "
          f"{max(peak_detection) / 100:.2f}%, agent develop peak {agent_peak / 100:.2f}%, "
          f"agent develop rate {agent_rate / 100:.2f}%.")


if __name__ == "__main__":
    main()
