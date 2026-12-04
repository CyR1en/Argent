#!/bin/zsh
set -euo pipefail
if (( $# < 1 )); then
  print -u2 'usage: view-frame.zsh EVIDENCE --drive DRIVE --bundle HEAD_APP --baseline-bundle BASE_APP'
  exit 64
fi
exec python3 -B - "${0:A:h:h}" "${VIEW_FRAME_GATE:-g4}" "$@" <<'PY'
import argparse
from collections import Counter
from contextlib import contextmanager
import datetime
import os
import plistlib
from pathlib import Path
import re
import runpy
import subprocess
import threading
import time

parser = argparse.ArgumentParser(description="Measure view_frame against a quiet isolated fixture lane.")
parser.add_argument("gates", type=Path)
parser.add_argument("gate", choices=["g4", "g5"])
parser.add_argument("evidence", type=Path)
parser.add_argument("--drive", required=True, type=Path)
parser.add_argument("--bundle", required=True, type=Path)
parser.add_argument("--baseline-bundle", required=True, type=Path)
parser.add_argument("--head-output", type=Path)
parser.add_argument("--baseline-output", type=Path)
args, _ = parser.parse_known_args()
args.evidence.mkdir(parents=True, exist_ok=True)

wire = runpy.run_path(str(args.gates / "g6-cases" / "wire-gates.py"))
timing = runpy.run_path(str(args.gates / "timing_scores.py"))
Bridge = wire["Bridge"]
tool_reply = wire["tool_reply"]
era = wire["MODERN"]


def need(condition, message):
    if not condition:
        raise RuntimeError(message)


class Lane:
    def __init__(self, app, label):
        app = app.resolve()
        with (app / "Contents/Info.plist").open("rb") as info:
            self.identifier = plistlib.load(info)["CFBundleIdentifier"]
        need(self.identifier.startswith("camera.argent.Argent.") and self.identifier.count(".") == 3,
             "Use an isolated Argent lane bundle.")
        self.binary = app / "Contents/MacOS/Argent"
        self.log = args.evidence / f"{label}-drive.log"
        self.offset = 0

    @contextmanager
    def listen(self):
        predicate = f'subsystem == "camera.argent.Argent" AND category == "drive" AND processImagePath == "{self.binary}"'
        with self.log.open("wb") as out:
            process = subprocess.Popen(["/usr/bin/log", "stream", "--style", "compact", "--level", "info",
                                        "--predicate", predicate], stdout=out, stderr=subprocess.STDOUT)
            try:
                deadline = time.monotonic() + 10
                while "Filtering the log data" not in self.log.read_text() and time.monotonic() < deadline:
                    need(process.poll() is None, "Could not start the isolated log stream.")
                    time.sleep(0.05)
                self.command("state", timeout=8)
                yield
            finally:
                process.terminate()
                process.wait(timeout=5)

    def command(self, text, kind=None, timeout=40):
        kind = kind or text.split()[0]
        self.offset = self.log.stat().st_size
        subprocess.run([str(args.drive), self.identifier, text], check=True, timeout=5)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            with self.log.open("rb") as handle:
                handle.seek(self.offset)
                lines = handle.read().decode(errors="replace").splitlines()
            for line in lines:
                if "] drive error: " in line:
                    raise RuntimeError(f"Drive rejected {kind}. See {self.log.name}.")
                if f"] drive {kind}: " in line:
                    return line.partition(f"] drive {kind}: ")[2]
            time.sleep(0.05)
        raise RuntimeError(f"No {kind} reply from {self.identifier}.")


def latency(lane):
    report = lane.command("latency 30")
    found = re.search(r"30 changes: visible .*? p95=([0-9.]+)ms", report)
    need(found is not None, "Expected 30 measured slider changes.")
    return float(found[1])


def develop(lane, root, index):
    output = root.resolve() / f"view-frame-{index}"
    need(not output.exists() and " " not in str(output), "Use a new develop output path without spaces.")
    output.mkdir(parents=True)
    report = lane.command(f"develop-measure {output} jpeg", timeout=240)
    frames = re.search(r"(\d+) of (\d+) written", report)
    peak = re.search(r"\bpeak (\d+) MB\b", report)
    need(frames is not None and frames[1] == frames[2] and int(frames[1]) > 0 and peak is not None
         and "failures 0" in report, "Expected a complete fixture develop with a recorded peak.")
    return int(peak[1]), int(frames[1])


@contextmanager
def viewing(bridge):
    stop = threading.Event()
    results = Counter()
    picture_timing = []
    failures = []
    started = threading.Event()

    def load():
        index = 0
        try:
            while not stop.is_set():
                size = (1024, 1536)[index % 2]
                sent = time.monotonic()
                _, pictures, code = tool_reply(bridge.call("view_frame", {"long_side_px": size}), era)
                if args.gate == "g4" and pictures:
                    picture_timing.append((size, sent, time.monotonic()))
                need((code is None and len(pictures) == 1) or (code == "developing" and not pictures),
                     f"Unexpected view_frame reply ({code}).")
                results[code or "picture"] += 1
                started.set()
                index += 1
        except Exception as error:
            failures.append(error)
            started.set()

    worker = threading.Thread(target=load, daemon=True)
    worker.start()
    try:
        need(started.wait(timeout=25), "No result from view_frame.")
        if failures:
            raise failures[0]
        yield results, picture_timing
    finally:
        stop.set()
        worker.join(timeout=25)
        need(not worker.is_alive(), "A view stuck after the probe.")
        if failures:
            raise failures[0]


head = Lane(args.bundle, "head")
baseline = Lane(args.baseline_bundle, "baseline")
need(head.identifier != baseline.identifier, "Use different head and baseline lane bundles.")
if args.gate == "g5":
    need(args.head_output and args.baseline_output and args.head_output.resolve() != args.baseline_output.resolve(),
         "Give distinct --head-output and --baseline-output roots for the fixture develops.")

print(f"{args.gate} view_frame {datetime.datetime.now(datetime.timezone.utc).isoformat()}", flush=True)
quiet, loaded = [], []
with baseline.listen(), head.listen(), Bridge(head.binary, era, args.evidence, "view-frame") as bridge:
    bridge.initialize()
    _, _, code = tool_reply(bridge.call("status"), era)
    need(code == "waiting_for_person", "Expected a fresh connection on an open fixture roll.")
    need(head.command("agent allow previews", "agent") == "allowed", "Preview consent failed.")
    _, pictures, code = tool_reply(bridge.call("view_frame"), era)
    need(code is None and len(pictures) == 1, "The head fixture must produce a JPEG before the probe.")
    bridge.wire_path = Path(os.devnull)
    pair_count = timing["SLIDER_PAIRS"] if args.gate == "g4" else timing["DEVELOP_PAIRS"]
    for index in range(1, pair_count + 1):
        order = timing["arm_order"](index)
        if args.gate == "g4":
            quiet_value = loaded_value = quiet_load = loaded_load = None
            replies = picture_timing = slider_start = slider_end = None
            for arm in order:
                if arm == "baseline":
                    quiet_load = os.getloadavg()[0]
                    quiet_value = latency(baseline)
                else:
                    with viewing(bridge) as (replies, picture_timing):
                        loaded_load = os.getloadavg()[0]
                        slider_start = time.monotonic()
                        loaded_value = latency(head)
                        slider_end = time.monotonic()
            quiet.append(quiet_value)
            loaded.append(loaded_value)
            overlapping = [(size, sent, received) for size, sent, received in picture_timing
                           if sent <= slider_end and received >= slider_start]
            durations = [f"{size}px {(received - sent) * 1000:.1f} ms"
                         + (" entirely during slider run" if slider_start <= sent and received <= slider_end
                            else " overlapping slider run")
                         for size, sent, received in overlapping]
            print(f"pair {index} ({order[0]}/{order[1]}): quiet {quiet[-1]}, loaded {loaded[-1]}, "
                  f"replies {dict(replies)}, quiet load {quiet_load:.2f}, loaded load {loaded_load:.2f}, "
                  f"picture timings {durations}", flush=True)
            need(any(received <= slider_end for _, _, received in overlapping),
                 "No picture replies arrived during the slider run.")
        else:
            base_peak = base_frames = head_peak = head_frames = replies = None
            for arm in order:
                if arm == "baseline":
                    base_peak, base_frames = develop(baseline, args.baseline_output, index)
                else:
                    with viewing(bridge) as (replies, _):
                        head_peak, head_frames = develop(head, args.head_output, index)
                        need(replies["developing"] > 0, "No cache miss was refused during the develop.")
            need(base_frames == head_frames, "Baseline and head developed different fixture counts.")
            quiet.append(base_peak)
            loaded.append(head_peak)
            print(f"pair {index} ({order[0]}/{order[1]}): quiet {quiet[-1]}, loaded {loaded[-1]}, "
                  f"replies {dict(replies)}", flush=True)

if args.gate == "g4":
    failed = timing["report_slider"](quiet, loaded)
    need(not failed, f"Failed timing clauses: {', '.join(failed)}")
else:
    failed = timing["report_develop_peaks"](quiet, loaded)
    need(not failed, f"Failed timing clauses: {', '.join(failed)}")
PY
