"""Replay recorded G4 slider and G5 develop timing samples and verify gate scripts. Run with python3 -B."""

import ast
from collections import Counter
from contextlib import contextmanager, redirect_stdout
from io import StringIO
from pathlib import Path
from random import Random
import subprocess
from types import SimpleNamespace

import timing_scores as timing

SEED = 20261203
TRIALS = 50_000
FRAME_MS = 1000 / 120
PASS_BAR = 19 * TRIALS // 20
DETECTION_BAR = 9 * TRIALS // 10
GATES = Path(__file__).resolve().parent

G4_SAME_TREE = {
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
G4_HISTORICAL = {
    "row 06 historical": ([43.9, 45.3, 41.1, 44.7, 34.9], [28.6, 38.2, 45.9, 28.6, 40.0]),
    "row 06 retake": ([42.4, 41.0, 41.0, 41.0, 41.0], [44.5, 42.2, 28.2, 29.6, 38.4]),
    "row 30 main/FINAL": ([47.0, 41.1, 63.0, 45.1, 30.3], [52.0, 28.7, 42.4, 28.5, 36.1]),
    "row 30 retake": ([58.8, 48.0, 40.9, 29.6, 46.5], [37.5, 37.9, 36.2, 27.5, 37.3]),
}
G4_LIVE_SERIES_A = {
    "A01 view-frame": ([36.9, 41.6, 36.3, 34.3, 29.7, 36.4, 36.5, 36.5, 35.7, 37.3], [35.8, 42.4, 38.1, 40.4, 49.4, 28.3, 36.0, 28.3, 37.2, 28.8]),
    "A01 view-roll": ([36.9, 36.6, 40.8, 39.9, 45.2, 38.1, 36.6, 37.5, 38.0, 39.8], [48.9, 49.7, 33.7, 48.5, 50.7, 42.4, 34.8, 34.7, 38.2, 35.4]),
    "A02 view-frame": ([34.5, 40.1, 34.7, 36.8, 39.1, 36.8, 32.5, 61.4, 36.7, 39.4], [40.0, 41.6, 36.4, 41.6, 50.4, 36.5, 35.0, 41.5, 51.0, 33.5]),
    "A02 view-roll": ([37.2, 36.5, 36.4, 30.0, 53.0, 38.2, 35.8, 37.9, 36.6, 37.8], [32.8, 42.9, 35.6, 29.9, 33.3, 44.8, 36.8, 38.0, 41.6, 43.7]),
    "A03 view-frame": ([45.8, 37.1, 36.6, 40.9, 32.5, 36.5, 35.8, 37.2, 39.0, 36.1], [28.5, 37.9, 53.1, 36.8, 46.3, 45.3, 27.8, 35.0, 38.1, 30.8]),
    "A03 view-roll": ([36.4, 37.6, 36.1, 37.1, 37.8, 37.4, 36.2, 38.0, 40.7, 37.0], [46.3, 43.0, 41.6, 38.0, 44.0, 38.6, 50.4, 29.0, 41.6, 34.5]),
    "A04 view-frame": ([56.1, 62.1, 29.7, 37.0, 40.8, 47.9, 46.1, 62.6, 36.5, 39.9], [34.5, 36.8, 44.2, 29.2, 36.5, 36.4, 39.7, 37.0, 60.1, 45.8]),
    "A04 view-roll": ([62.5, 36.8, 37.1, 37.8, 45.8, 36.5, 40.9, 38.6, 38.1, 31.5], [53.7, 44.3, 38.2, 35.1, 41.1, 37.7, 41.6, 40.1, 45.0, 31.2]),
    "A05 view-frame": ([36.6, 36.4, 36.3, 34.8, 36.9, 36.6, 37.3, 32.0, 40.8, 38.6], [35.5, 37.8, 30.4, 35.4, 27.8, 49.9, 35.5, 28.2, 35.7, 38.1]),
    "A05 view-roll": ([38.0, 37.7, 35.6, 38.2, 37.8, 37.7, 42.4, 36.0, 37.9, 37.7], [45.4, 38.1, 41.6, 45.7, 41.6, 37.7, 33.3, 35.6, 34.4, 46.4]),
    "A06 view-frame": ([47.5, 36.3, 37.0, 36.4, 39.7, 34.8, 31.2, 36.7, 37.1, 45.3], [28.5, 38.0, 42.5, 41.6, 28.6, 35.3, 29.5, 35.9, 44.2, 28.6]),
    "A06 view-roll": ([53.9, 37.6, 36.4, 46.7, 37.6, 38.0, 35.9, 46.6, 45.0, 36.7], [41.5, 46.5, 44.2, 31.2, 41.6, 43.5, 52.4, 35.6, 41.6, 46.1]),
    "A07 view-frame": ([36.5, 38.0, 35.4, 30.5, 35.7, 35.5, 36.9, 49.4, 32.4, 36.8], [33.5, 29.2, 55.2, 49.4, 56.2, 34.4, 35.6, 37.9, 35.1, 35.8]),
    "A07 view-roll": ([36.9, 36.4, 36.1, 37.4, 38.2, 29.8, 29.1, 35.3, 40.8, 37.7], [46.3, 36.0, 41.6, 29.8, 53.9, 29.8, 43.3, 28.9, 41.6, 38.3]),
    "A08 view-frame": ([36.7, 37.5, 36.5, 36.4, 36.9, 36.2, 29.2, 38.1, 36.6, 35.9], [49.4, 49.4, 37.8, 36.2, 29.6, 28.6, 49.9, 49.4, 30.1, 28.2]),
    "A08 view-roll": ([36.6, 36.5, 37.9, 36.4, 38.7, 36.1, 37.9, 36.8, 62.0, 45.6], [45.1, 43.9, 41.1, 36.0, 33.3, 43.6, 42.0, 35.3, 33.3, 32.1]),
}
G4_LIVE_RECOVERIES = {
    "B-view-frame-recovery": ([36.3, 36.8, 32.5, 36.5, 37.2, 29.9, 36.3, 36.5, 36.2, 37.1], [49.9, 44.2, 38.0, 43.0, 49.4, 41.0, 38.0, 40.8, 37.7, 37.9]),
    "B-view-roll-recovery": ([36.6, 29.6, 40.8, 36.7, 36.7, 34.5, 40.8, 36.6, 53.5, 37.5], [41.5, 42.4, 35.3, 43.2, 37.3, 34.6, 40.1, 35.1, 52.4, 32.1]),
    "B-view-frame-recovery-extra": ([37.8, 49.9, 36.6, 49.9, 36.0, 35.7, 40.8, 37.6, 38.1, 37.5], [43.1, 44.2, 37.2, 38.1, 41.0, 36.5, 41.0, 31.9, 28.5, 43.1]),
}
G4_LIVE_SLOWDOWNS = {
    "B-view-frame-strong": ([36.0, 36.8, 35.9, 45.9, 36.3, 38.0, 36.1, 37.0, 36.4, 42.2], [107.7, 90.5, 100.3, 140.4, 124.5, 137.8, 132.8, 131.0, 101.6, 146.9]),
    "B-view-frame-one-frame-01": ([45.1, 46.2, 32.4, 36.8, 36.3, 35.9, 32.5, 63.1, 38.9, 36.4], [67.9, 64.6, 65.2, 62.8, 62.7, 59.0, 75.0, 54.6, 59.6, 56.2]),
    "B-view-frame-one-frame-02": ([37.0, 38.3, 40.7, 35.9, 36.3, 36.0, 36.5, 37.9, 40.7, 64.5], [59.8, 49.9, 67.2, 52.4, 45.2, 44.4, 53.0, 43.9, 40.0, 40.4]),
    "B-view-roll-strong": ([36.9, 45.3, 40.8, 37.1, 40.8, 37.2, 40.8, 36.3, 40.9, 63.2], [99.1, 144.0, 90.9, 89.4, 132.0, 103.8, 90.8, 130.4, 133.7, 93.7]),
    "B-view-roll-one-frame-01": ([37.6, 38.7, 40.8, 36.8, 36.1, 36.3, 37.2, 34.6, 38.1, 38.6], [61.6, 60.2, 79.9, 58.3, 58.3, 54.1, 68.1, 59.8, 72.0, 59.5]),
    "B-view-roll-one-frame-02": ([37.6, 37.7, 35.9, 36.4, 40.8, 37.9, 36.4, 35.8, 37.6, 38.1], [57.6, 53.1, 49.2, 48.2, 48.4, 48.1, 45.7, 41.1, 48.0, 53.7]),
}

G5_PEAKS = {
    "S3 FINAL": ([1019, 1027, 1021, 1019, 1021, 1018], [948, 953, 948, 945, 965, 958]),
    "S3 P18": ([1020, 1019, 1016, 1023, 1020, 1018], [951, 953, 950, 946, 963, 954]),
    "row 08 P18": ([933, 941, 975], [1087, 898, 932]),
    "smoke-g5-view-frame": ([1458, 1460, 1226, 1258, 1239, 1232, 1267], [1615, 1226, 1221, 1242, 1220, 1227, 1231]),
    "smoke-g5-view-roll": ([950, 902, 973, 894, 946, 915, 952], [953, 1016, 924, 942, 916, 968, 950]),
    "S4 hand/agent": ([1295, 1246, 1241, 1225, 1228, 1257, 1233, 1232, 1496, 1236], [1251, 1256, 1234, 1229, 1229, 1228, 1226, 1232, 1262, 1248]),
    "S4 hand/hand": ([1244, 1248, 1249, 1245, 1233, 1264, 1227, 1234, 1256, 1248], [1241, 1241, 1251, 1219, 1229, 1231, 1230, 1240, 1227, 1237]),
    "S4 P20": ([1206, 1196, 1201, 1213, 1211, 1210, 1422, 1218, 1243, 1248], [1200, 1239, 1204, 1205, 1231, 1235, 1222, 1431, 1235, 1217]),
    "smoke-g5-develop": ([1419, 1389, 1220, 1256, 1214, 1437], [1283, 1239, 1237, 1227, 1265, 1230]),
}
G5_SMOKE_RATES = (
    [5 / 6.71, 5 / 6.60, 5 / 7.60, 5 / 7.11, 5 / 7.52, 5 / 6.53],
    [5 / 7.26, 5 / 7.55, 5 / 7.26, 5 / 7.58, 5 / 7.34, 5 / 7.59],
)


def share(count):
    return f"{count}/{TRIALS} ({100 * count / TRIALS:.3f}%)"


def test_recorded_g4():
    for name, (quiet, loaded) in {**G4_SAME_TREE, **G4_HISTORICAL, **G4_LIVE_SERIES_A, **G4_LIVE_RECOVERIES}.items():
        clauses = timing.slider_clauses(quiet, loaded)
        assert all(c.passed for c in clauses), (name, clauses)
    for name, (quiet, loaded) in G4_LIVE_SLOWDOWNS.items():
        clauses = timing.slider_clauses(quiet, loaded)
        assert not clauses[1].passed, (name, clauses)
    print(f"G4 recorded: 27/27 same-tree & historical PASS, {len(G4_LIVE_SLOWDOWNS)}/{len(G4_LIVE_SLOWDOWNS)} live slowdowns CAUGHT.")


def test_g4_replays():
    rng = Random(SEED)
    worst_frames = 0
    for name, (quiet, loaded) in G4_SAME_TREE.items():
        pairs = list(zip(quiet, loaded))
        n = len(pairs)
        iid_pass = block_pass = 0
        slacks = []
        for _ in range(TRIALS):
            draw = [rng.choice(pairs) for _ in range(timing.SLIDER_PAIRS)]
            q, l = zip(*draw)
            cap, rel = timing.slider_clauses(q, l)
            iid_pass += cap.passed and rel.passed
            slacks.append(rel.limit - rel.value)

            bdraw = []
            for _ in range(timing.SLIDER_PAIRS // 2):
                i = rng.randrange(n)
                bdraw.extend((pairs[i], pairs[(i + 1) % n]))
            bq, bl = zip(*bdraw)
            bcap, brel = timing.slider_clauses(bq, bl)
            block_pass += bcap.passed and brel.passed

        frames = next(f for f in range(1, 13) if sum(s < f * FRAME_MS for s in slacks) >= DETECTION_BAR)
        worst_frames = max(worst_frames, frames)
        print(f"G4 replay {name}: IID={share(iid_pass)}, block2={share(block_pass)}, 90% detect={frames} frames")
        assert iid_pass >= PASS_BAR and block_pass >= PASS_BAR
    assert worst_frames <= 2, f"Expected <= 2 frames 90% detection, got {worst_frames}"


def test_g5_scores():
    for name, (base, head) in G5_PEAKS.items():
        clauses = timing.develop_peak_clauses(base, head)
        assert all(c.passed for c in clauses), (name, clauses)
    assert all(c.passed for c in timing.develop_rate_clauses(*G5_SMOKE_RATES))

    # Planted failures: +200 MiB leak, >2000 MiB hard cap, -15% rate drop
    base, head = G5_PEAKS["S4 hand/agent"]
    cap, rel = timing.develop_peak_clauses(base, [v + 200 for v in head])
    assert cap.passed and not rel.passed
    cap, rel = timing.develop_peak_clauses(base, [2001, *head[1:]])
    assert not cap.passed and rel.passed
    rate_clause = timing.develop_rate_clauses(G5_SMOKE_RATES[0], [r * 0.85 for r in G5_SMOKE_RATES[1]])[0]
    assert not rate_clause.passed
    print(f"G5 recorded: {len(G5_PEAKS)}/{len(G5_PEAKS)} peak sets + smoke rate PASS; planted leak, cap & rate drops CAUGHT.")


def extract_case(path):
    source = path.read_text()
    subprocess.run(["zsh", "-n", str(path)], check=True)
    body = source.split("<<'PY'\n", 1)[1].rsplit("\nPY", 1)[0]
    tree = ast.parse(body, filename=str(path))
    checks = [n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name in {"need", "require"}]
    run = next(n for n in tree.body if isinstance(n, ast.With))
    loop_idx = next(i for i, n in enumerate(run.body) if isinstance(n, ast.For))
    setup = [n for n in run.body[max(0, loop_idx - 1):loop_idx] if isinstance(n, ast.Assign)]
    loop = run.body[loop_idx]
    final_checks = tree.body[tree.body.index(run) + 1:]
    return compile(ast.Module(body=[*checks, *setup, loop, *final_checks], type_ignores=[]), str(path), "exec")


def test_case_scripts():
    timing_dict = {name: getattr(timing, name) for name in dir(timing) if not name.startswith("__")}
    for case in ("view-frame", "view-roll"):
        code = extract_case(GATES / "g4-cases" / f"{case}.zsh")
        for gate, n_pairs, samples, expect_err in (
            ("g4", timing.SLIDER_PAIRS, ([36.0] * 10, [40.0] * 10), None),
            ("g4", timing.SLIDER_PAIRS, ([36.0] * 10, [45.0] * 10), "Failed timing clauses: slider median shift"),
            ("g4", timing.SLIDER_PAIRS, ([36.0] * 10, [101.0] + [36.0] * 9), "Failed timing clauses: slider hard limit"),
            ("g5", timing.DEVELOP_PAIRS, ([1200] * 6, [1250] * 6), None),
            ("g5", timing.DEVELOP_PAIRS, ([1200] * 6, [1400] * 6), "Failed timing clauses: develop relative peak"),
            ("g5", timing.DEVELOP_PAIRS, ([1200] * 6, [2001] + [1200] * 5), "Failed timing clauses: develop hard peak limit"),
        ):
            inputs = dict(zip(("baseline", "head"), map(iter, samples)))
            order = []
            t = 0.0

            def clock():
                nonlocal t
                t += 1.0
                return t

            def read(lane):
                order.append(lane)
                return next(inputs[lane])

            def develop(lane, output, pair):
                return read(lane), 5

            def probe(lane, output, pair):
                return (read(lane), None) if gate == "g4" else develop(lane, output, pair)

            @contextmanager
            def viewing(bridge):
                yield Counter(picture=2, developing=1), [(1024, t + 1.1, t + 1.8)]

            @contextmanager
            def load(bridge, calls, pair):
                yield [("view_roll", t + 1.1, t + 1.4, "picture"),
                       ("compare_frames", t + 1.5, t + 1.9, "developing" if gate == "g5" else "picture")]

            scope = dict(
                args=SimpleNamespace(gate=gate, baseline_output="base", head_output="head"),
                baseline="baseline", base="baseline", head="head", probe=probe, develop=develop,
                latency=read, quiet=[], loaded=[], viewing=viewing, load=load, calls=[], bridge=None,
                overlaps=set(), timing=timing_dict,
                time=SimpleNamespace(monotonic=clock), os=SimpleNamespace(getloadavg=lambda: (2.0, 2.0, 2.0)),
            )
            buf, err = StringIO(), None
            with redirect_stdout(buf):
                try:
                    exec(code, scope)
                except RuntimeError as exc:
                    err = str(exc)
            expected_order = ["baseline", "head", "head", "baseline"] * (n_pairs // 2)
            assert order == expected_order, (case, gate, order)
            if expect_err is None:
                assert err is None, (case, gate, err)
            else:
                assert err and err.startswith(expect_err), (case, gate, err, expect_err)

    # Syntax-check develop.zsh too
    subprocess.run(["zsh", "-n", str(GATES / "g5-cases" / "develop.zsh")], check=True)
    ast.parse((GATES / "g5-cases" / "develop.zsh").read_text().split("<<'PY'\n", 1)[1].rsplit("\nPY", 1)[0])
    print("Case scripts verified: view-frame.zsh, view-roll.zsh, develop.zsh syntax, alternation & guards OK.")


def main():
    assert timing.SLIDER_PAIRS == 10 and timing.DEVELOP_PAIRS == 6
    assert [timing.arm_order(i)[0] for i in range(1, 11)] == ["baseline", "head"] * 5
    test_recorded_g4()
    test_g4_replays()
    test_g5_scores()
    test_case_scripts()
    print("ALL TIMING GATE CHECKS PASSED.")


if __name__ == "__main__":
    main()
