#!/bin/zsh
set -euo pipefail
exec python3 -B - "${0:A:h:h}" "${VIEW_ROLL_GATE:-g4}" "$@" <<'PY'
import argparse
from contextlib import contextmanager
import json
import os
import plistlib
from pathlib import Path
import re
import runpy
import subprocess
import sys
import threading
import time

parser = argparse.ArgumentParser(description="Compare quiet and loaded runs on isolated stage 2 fixture lanes.")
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
if args.gate == "g4":
    sys.path.insert(0, str(args.gates))
    import timing_scores as timing

wire = runpy.run_path(str(args.gates / "g6-cases" / "wire-gates.py"))


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


class Lane:
    def __init__(self, bundle, label):
        app = bundle.resolve()
        with (app / "Contents/Info.plist").open("rb") as plist:
            self.identifier = plistlib.load(plist)["CFBundleIdentifier"]
        require(re.fullmatch(r"camera\.argent\.Argent\.[A-Za-z0-9-]+", self.identifier), "Use an isolated fixture lane.")
        self.binary = app / "Contents/MacOS/Argent"
        self.log = args.evidence / f"{label}-drive.log"

    @contextmanager
    def listen(self):
        predicate = f'category == "drive" AND processImagePath == "{self.binary}"'
        with self.log.open("wb") as sink:
            process = subprocess.Popen(
                ["/usr/bin/log", "stream", "--style", "compact", "--level", "info", "--predicate", predicate],
                stdout=sink, stderr=subprocess.STDOUT,
            )
            try:
                deadline = time.monotonic() + 10
                while b"Filtering the log data" not in self.log.read_bytes():
                    require(time.monotonic() < deadline and process.poll() is None, "Drive log stream did not start.")
                    time.sleep(0.05)
                self.drive("state", timeout=8)
                yield
            finally:
                process.terminate()
                process.wait(timeout=5)

    def drive(self, command, *, kind=None, timeout=40):
        kind = kind or command.split()[0]
        with self.log.open("rb") as stream:
            offset = stream.seek(0, os.SEEK_END)
            subprocess.run([str(args.drive), self.identifier, command], check=True, timeout=5)
            deadline = time.monotonic() + timeout
            while time.monotonic() < deadline:
                stream.seek(offset)
                for line in stream.readlines():
                    text = line.decode(errors="replace")
                    require("] drive error: " not in text, f"Drive rejected {kind}. See {self.log}.")
                    marker = f"] drive {kind}: "
                    if marker in text:
                        return text.split(marker, 1)[1].strip()
                time.sleep(0.05)
        raise RuntimeError(f"Drive did not answer {kind}. See {self.log}.")


def probe(lane, output, pair):
    if args.gate == "g4":
        report = lane.drive("latency 30")
        match = re.search(r"30 changes: visible .*? p95=([0-9.]+)ms", report)
        require(match, "Expected a slider p95 over 30 changes.")
        return float(match[1]), None
    output = output.resolve() / f"view-roll-{pair}"
    require(" " not in str(output) and not output.exists(), "Use a new develop output path without spaces.")
    output.mkdir(parents=True)
    report = lane.drive(f"develop-measure {output} jpeg", timeout=240)
    frames = re.search(r"(\d+) of (\d+) written", report)
    peak = re.search(r"\bpeak (\d+) MB\b", report)
    require(peak and frames and frames[1] == frames[2] and int(frames[1]) > 0 and "failures 0" in report,
            "Expected a complete fixture develop and its peak.")
    return int(peak[1]), int(frames[1])


def decode_reply(response):
    result = response["result"]
    content = result["content"]
    text = json.loads(content[-1]["text"])
    images = content[:-1]
    require((not images and result.get("structuredContent") == text) or
            (len(images) == 1 and images[0]["type"] == "image" and images[0]["mimeType"] == "image/jpeg"
             and "structuredContent" not in result), "Wrong picture or text result shape.")
    return text, bool(images), text.get("code")


@contextmanager
def load(bridge, calls, first):
    stop = threading.Event()
    started = threading.Event()
    intervals = []
    errors = []

    def run():
        index = first
        try:
            while not stop.is_set():
                name, args_ = calls[index % len(calls)]
                begin = time.monotonic()
                request = bridge.begin("tools/call", {"name": name, "arguments": args_})
                started.set()
                _, image, code = decode_reply(bridge.reply(request))
                intervals.append((name, begin, time.monotonic(), code or "picture"))
                require((code is None and image) or (args.gate == "g5" and code == "developing" and not image),
                        f"{name} returned {code} during {args.gate}.")
                index += 1
        except Exception as error:
            errors.append(error)

    worker = threading.Thread(target=run, daemon=True)
    worker.start()
    try:
        require(started.wait(timeout=5), "No preview call started.")
        yield intervals
    finally:
        stop.set()
        worker.join(timeout=30)
        require(not worker.is_alive(), "Preview call did not finish.")
        if errors:
            raise errors[0]


head = Lane(args.bundle, "head")
base = Lane(args.baseline_bundle, "baseline")
require(head.identifier != base.identifier, "Use different fixture lane IDs.")
if args.gate == "g5":
    require(args.head_output and args.baseline_output and args.head_output.resolve() != args.baseline_output.resolve(),
            "Give distinct --head-output and --baseline-output roots.")
print(f"{args.gate} view_roll and compare_frames", flush=True)
quiet, loaded = [], []
overlaps = set()
with head.listen(), base.listen(), wire["Bridge"](head.binary, wire["MODERN"], args.evidence, "views") as bridge:
    bridge.initialize()
    _, _, code = decode_reply(bridge.call("status"))
    require(code == "waiting_for_person", "Expected a fresh fixture grant.")
    require(head.drive("agent allow previews", kind="agent") == "allowed", "Preview consent failed.")
    sheet = {"page_size": 48}
    fields, image, code = decode_reply(bridge.call("view_roll", sheet))
    require(code is None and image and len(fields["tiles"]) == 48, "Start head with at least 48 fixture frames.")
    references = [tile["reference"] for tile in fields["tiles"]]
    comparison = {"reference": references[1], "mode": "neighbours"}
    fields, image, code = decode_reply(bridge.call("compare_frames", comparison))
    require(code is None and image and len(fields["panels"]) == 3, "The three neighbouring fixture frames must compare.")
    bridge.wire_path = Path(os.devnull)
    calls = [("view_roll", sheet), ("compare_frames", comparison)]
    if args.gate == "g5":
        # Keep asking for new panels so the case exercises Develop admission even with a warm sheet.
        calls = [call for index in range(4, len(references) - 1, 3)
                 for call in (("view_roll", sheet),
                              ("compare_frames", {"reference": references[index], "mode": "neighbours"}))]
    for index in range(timing.SLIDER_PAIRS if args.gate == "g4" else 3):
        baseline_first = args.gate == "g5" or timing.arm_order(index + 1)[0] == "baseline"
        if baseline_first:
            baseline, base_count = probe(base, args.baseline_output, index)
            quiet.append(baseline)
        with load(bridge, calls, index) as intervals:
            begin = time.monotonic()
            value, head_count = probe(head, args.head_output, index)
            end = time.monotonic()
        loaded.append(value)
        if not baseline_first:
            baseline, base_count = probe(base, args.baseline_output, index)
            quiet.append(baseline)
        matched = [(name, start - begin, finish - begin, code) for name, start, finish, code in intervals
                   if start < end and finish > begin]
        require(matched and base_count == head_count, "The paired probes need overlapping calls and the same fixture.")
        overlaps.update(name for name, _, _, _ in matched)
        if args.gate == "g5":
            require(any(code == "developing" for _, _, _, code in matched), "No uncached view was refused during Develop.")
        report = f"pair {index + 1} baseline={baseline} loaded={value} probe_seconds={end - begin:.3f} calls={matched}"
        if args.gate == "g4":
            report += ", baseline first" if baseline_first else ", head first"
        print(report, flush=True)

require(overlaps == {"view_roll", "compare_frames"}, "The loaded runs must overlap both tools.")
if args.gate == "g4":
    failures = timing.report_slider(quiet, loaded)
    require(not failures, "Failed timing clauses: " + ", ".join(failures))
else:
    require(all(value <= min(2000, baseline * 1.05) for baseline, value in zip(quiet, loaded)),
            "Loaded develop peak rose more than 5 percent or exceeded 2,000 MiB.")
PY
