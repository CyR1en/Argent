#!/bin/zsh
set -euo pipefail
exec python3 -B - "${0:A:h:h}" "$@" <<'PY'
import argparse
from contextlib import contextmanager
import json
from pathlib import Path
import plistlib
import re
import runpy
import subprocess
import sys
import time

parser = argparse.ArgumentParser(description="Measure alternating paired JPEG develops on isolated lanes with the same fixture roll.")
parser.add_argument("gates", type=Path)
parser.add_argument("evidence", type=Path)
parser.add_argument("--drive", required=True, type=Path)
parser.add_argument("--bundle", required=True, type=Path)
parser.add_argument("--baseline-bundle", required=True, type=Path)
parser.add_argument("--head-output", required=True, type=Path)
parser.add_argument("--baseline-output", required=True, type=Path)
args, _ = parser.parse_known_args()
args.evidence.mkdir(parents=True, exist_ok=True)
sys.path.insert(0, str(args.gates))
import timing_scores as timing

wire = runpy.run_path(str(args.gates / "g6-cases" / "wire-gates.py"))
Bridge, tool_reply, era = wire["Bridge"], wire["tool_reply"], wire["MODERN"]


def need(condition, message):
    if not condition:
        raise RuntimeError(message)


class Lane:
    def __init__(self, bundle, name):
        bundle = bundle.resolve()
        with (bundle / "Contents/Info.plist").open("rb") as stream:
            self.identifier = plistlib.load(stream)["CFBundleIdentifier"]
        need(re.fullmatch(r"camera\.argent\.Argent\.[A-Za-z0-9-]+", self.identifier),
             "Use an isolated Argent lane bundle.")
        self.bundle = bundle
        self.binary = bundle / "Contents/MacOS/Argent"
        self.log = args.evidence / f"develop-{name}-drive.log"

    @contextmanager
    def listen(self):
        predicate = (f'subsystem == "camera.argent.Argent" AND category == "drive" '
                     f'AND processImagePath == "{self.binary}"')
        with self.log.open("wb") as log:
            process = subprocess.Popen(
                ["/usr/bin/log", "stream", "--style", "compact", "--level", "info", "--predicate", predicate],
                stdout=log, stderr=subprocess.STDOUT,
            )
            try:
                deadline = time.monotonic() + 10
                while "Filtering the log data" not in self.log.read_text() and time.monotonic() < deadline:
                    need(process.poll() is None, "The isolated drive log stopped.")
                    time.sleep(0.05)
                self.command("state")
                yield
            finally:
                process.terminate()
                process.wait(timeout=5)

    def command(self, text, kind=None, timeout=10):
        kind = kind or text.split()[0]
        offset = self.log.stat().st_size
        subprocess.run([str(args.drive), self.identifier, text], check=True, timeout=5)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            with self.log.open("rb") as stream:
                stream.seek(offset)
                lines = stream.read().decode(errors="replace").splitlines()
            for line in lines:
                need("] drive error: " not in line, f"Drive refused {kind}. Read {self.log.name}.")
                marker = f"] drive {kind}: "
                if marker in line:
                    return line.partition(marker)[2]
            time.sleep(0.05)
        raise RuntimeError(f"No {kind} reply from {self.identifier}.")

    def activate(self):
        subprocess.run(["open", "-a", str(self.bundle)], check=True, timeout=5)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if self.command("active") == "true":
                return
            time.sleep(0.05)
        raise RuntimeError(f"The measurement window for {self.identifier} did not become active.")


def measure(lane, folder, job_id=None):
    need(not any(character.isspace() for character in str(folder)), "Use an output path without whitespace.")
    command = f"develop-measure {folder} jpeg timeline"
    if job_id:
        command += f" agent:{job_id}"
    deadline = time.monotonic() + 5
    while True:
        report = lane.command(command, timeout=300)
        if not (job_id and report == "no reviewed agent develop for that job and folder" and time.monotonic() < deadline):
            break
        time.sleep(0.1)
    print(report, flush=True)
    counts = re.search(r"(\d+) of (\d+) written jpeg srgb grain natural", report, flags=re.IGNORECASE)
    elapsed = re.search(r", ([\d.]+) s, [\d.]+ frames/s", report)
    peak = re.search(r"\bpeak (\d+) MB\b", report)
    need(counts and int(counts[1]) == int(counts[2]) > 0 and elapsed and float(elapsed[1]) > 0 and peak
         and re.search(r"\bfailures 0\b", report), "Expected a complete JPEG develop with its elapsed time and peak.")
    if job_id:
        need(f"approved job {job_id}" in report, "The measurement did not approve the bridge's job.")
    names = {file.name for file in folder.glob("*.jpg") if file.is_file()}
    need(len(names) == int(counts[1]), "The output folder did not contain every measured JPEG.")
    return int(peak[1]), len(names) / float(elapsed[1]), names


head = Lane(args.bundle, "head")
baseline = Lane(args.baseline_bundle, "baseline")
head_root = args.head_output.resolve()
baseline_root = args.baseline_output.resolve()
need(head.identifier != baseline.identifier and head_root != baseline_root,
     "Give head and baseline distinct lanes and output roots.")


def measure_baseline(index):
    baseline_folder = baseline_root / f"develop-{index}"
    need(not baseline_folder.exists(), "Use a fresh baseline output folder for each develop.")
    baseline.activate()
    return measure(baseline, baseline_folder)


def measure_head(bridge, index):
    head_parent = head_root / f"develop-{index}"
    need(not head_parent.exists(), "Use a fresh head output folder for each develop.")
    head.activate()
    head_parent.mkdir(parents=True)
    head.command(f"develop-page folder {head_parent}")
    page = json.loads(head.command("develop-page state"))
    head_folder = Path(page["folder"]).resolve()
    need(head_folder == head_parent or head_folder.is_relative_to(head_parent),
         "The head lane chose a destination outside the fixture output folder.")
    fields, _, code = tool_reply(bridge.call("develop", {"target": {"scope": "shown"}}), era)
    need(code is None and fields["state"] == "asked", "The bridge did not ask for a develop.")
    need(not any(head_folder.glob("*.jpg")), "A JPEG appeared before approval.")
    job_id = fields["job_id"]
    peak, rate, names = measure(head, head_folder, job_id)
    result, _, code = tool_reply(bridge.call("develop_status", {"job_id": job_id}), era)
    return peak, rate, names, result, code


base_peaks, head_peaks = [], []
base_rates, head_rates = [], []
with baseline.listen(), head.listen(), Bridge(head.binary, era, args.evidence, "develop") as bridge:
    bridge.initialize()
    _, _, code = tool_reply(bridge.call("status"), era)
    need(code == "waiting_for_person", "Expected a new connection on an open fixture roll.")
    need(head.command("agent allow edits", kind="agent") == "allowed", "Grant Change edits in the head lane.")
    baseline.command("develop-page show")
    head.command("develop-page show")
    for index in range(1, timing.AGENT_DEVELOP_PAIRS + 1):
        order = timing.arm_order(index)
        for arm in order:
            if arm == "baseline":
                base_peak, base_rate, base_names = measure_baseline(index)
            else:
                head_peak, head_rate, head_names, result, code = measure_head(bridge, index)
        need(code is None and result["state"] == "done" and result["completed"] == result["total"] == len(base_names)
             and {row["file_name"] for row in result["outcomes"] if row["state"] == "written"} == head_names == base_names,
             "Both lanes must write the same frame names and the job must report them.")
        print(f"pair {index}: {len(base_names)} JPEGs, peak {base_peak} -> {head_peak} MiB, "
              f"rate {base_rate:.3f} -> {head_rate:.3f} frames/s, {order[0]} first", flush=True)
        base_peaks.append(base_peak)
        head_peaks.append(head_peak)
        base_rates.append(base_rate)
        head_rates.append(head_rate)

failures = timing.report("develop peak (MiB)", base_peaks, head_peaks, timing.peak_clauses(base_peaks, head_peaks))
failures += timing.report("develop rate (frames/s)", base_rates, head_rates, timing.rate_clauses(base_rates, head_rates))
need(not failures, "Failed timing clauses: " + ", ".join(failures))
PY
