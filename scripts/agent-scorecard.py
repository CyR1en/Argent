#!/usr/bin/env python3
"""Run the Argent trial tasks and check the G7 and G8 records."""

import argparse
import base64
from contextlib import suppress
import json
import math
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
from uuid import UUID


TASKS = Path(__file__).with_name("agent-scorecard-tasks.json")
HOSTS = ("claude-desktop", "claude-code", "codex")
REVISIONS = ("2025-06-18", "2025-11-25", "2026-07-28")
OUTCOMES = ("pass", "fail", "timeout", "skipped")
HOST_CASES = (
    ("settings-setup", "list-cost", "picture-limit", "text-limit", "model-delivery", "random-word",
     "edit-and-command-z", "cancel", "timeout-retry", "update-reconnect"),
    ("roll-comparison", "preset", "flags-and-undo"),
    ("mask", "approve-develop-on-develop-page"),
)
OWNER_CASES = (
    ("open-frame-result", "command-z"),
    ("sequence-result", "frame-stock-survives"),
    ("mask-result", "decline-develop-without-writing"),
)
HOST_FIELDS = {
    "list-cost": ("tools_json_bytes", "host_tools_json_bytes"),
    "picture-limit": ("reply_bytes", "model_image_bytes", "width_px", "height_px"),
    "text-limit": ("reply_text_bytes", "model_text_bytes"),
    "timeout-retry": ("timeout_ms", "delay_ms", "tool_calls"),
}
TEXT_DELIVERY_BASELINE = {
    ("claude-code", "2026-07-28"): "structuredContent",
    ("codex", "2025-06-18"): "structuredContent",
    ("codex", "2026-07-28"): "structuredContent",
}
COUNTS = ("calls", "replies", "pictures", "request_bytes", "reply_bytes", "picture_bytes")


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def json_bytes(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode("utf-8")


def tasks_for(stage):
    return [task for task in read_json(TASKS) if task["stage"] <= stage]


def cases_for(groups, stage):
    return [case for group in groups[:stage] for case in group]


def text(value):
    return isinstance(value, str) and bool(value.strip())


def object_value(value, name):
    if not isinstance(value, dict):
        raise ValueError(f"{name} must be an object")
    return value


def entries(record, name, required):
    items = object_value(record.get(name), name)
    missing = [key for key in required if key not in items]
    if missing:
        raise ValueError(f"missing {name}: {', '.join(missing)}")
    for key in required:
        yield key, object_value(items[key], key)


def passing_cases(record, required):
    cases = dict(entries(record, "cases", required))
    for name, result in cases.items():
        if result.get("status") != "pass" or not text(result.get("evidence")):
            raise ValueError(f"{name} requires a passing result and evidence")
    return cases


def check_record(record, kind, stage):
    object_value(record, "record")
    if not text(record.get("signed_by")):
        raise ValueError("record is unsigned")
    if record.get("kind") != kind or type(record.get("stage")) is not int or record["stage"] != stage:
        raise ValueError(f"expected a {kind} record for stage {stage}")


def build_stamp(value):
    try:
        stamp = str(UUID(value))
    except ValueError:
        raise ValueError("expected the embedded Argent build UUID") from None
    if value.lower() != stamp:
        raise ValueError("expected the embedded Argent build UUID")
    return stamp


def check_host(record, host, stage):
    check_record(record, "host", stage)
    if record.get("host") != host:
        raise ValueError(f"expected a record for {host}")
    for name in ("host_version", "argent_version", "argent_build"):
        if not text(record.get(name)):
            raise ValueError(f"missing {name}")
    if record.get("revision") not in REVISIONS:
        raise ValueError("missing or unsupported MCP revision")
    cases = passing_cases(record, cases_for(HOST_CASES, stage))
    for name, fields in HOST_FIELDS.items():
        for field in fields:
            value = cases[name].get(field)
            if type(value) is not int or value <= 0:
                raise ValueError(f"{name} requires a positive {field}")

    word = cases["random-word"]
    if not text(word.get("word")) or word.get("answer") != word["word"]:
        raise ValueError("random-word requires the word read from the picture")
    delivery = cases["model-delivery"]
    text_source = delivery.get("text_source")
    if text_source not in ("text", "structuredContent", "both"):
        raise ValueError("model-delivery requires a received text copy for a picture-free result")
    if delivery.get("picture_reply_source") != "release-bridge" or delivery.get("picture_structured_content") is not False:
        raise ValueError("model-delivery requires an unmodified release-bridge picture reply without structuredContent")
    if delivery.get("picture_received") is not True or delivery.get("picture_text_source") != "text":
        raise ValueError("model-delivery requires the picture and its JSON text to reach the model")
    retry = cases["timeout-retry"]
    if (type(retry.get("repeated")) is not bool or retry["repeated"] != (retry["tool_calls"] > 1)
            or retry["delay_ms"] <= retry["timeout_ms"]):
        raise ValueError("timeout-retry requires a delay beyond the timeout and a matching call count")
    revision = record["revision"]
    baseline = TEXT_DELIVERY_BASELINE.get((host, revision))
    drift = f" (changed from {baseline})" if baseline and baseline != text_source else ""
    return (f"{host}: pass, {record['host_version']}, {revision}, text source={text_source}{drift}, "
            f"picture received with text, timeout repeated={str(retry['repeated']).lower()}")


def check_owner(record, stage):
    check_record(record, "owner", stage)
    passing_cases(record, cases_for(OWNER_CASES, stage))
    for name, result in entries(record, "tasks", [task["id"] for task in tasks_for(stage)]):
        if result.get("status") != "pass" or not text(result.get("note")):
            raise ValueError(f"{name} requires a passing result and owner note")
        for field in COUNTS:
            value = result.get(field)
            if type(value) is not int or value < 0:
                raise ValueError(f"{name} requires a nonnegative {field}")
        seconds = result.get("seconds")
        if type(seconds) not in (int, float) or not 0 < seconds < math.inf:
            raise ValueError(f"{name} requires a positive duration in seconds")
        if (not 0 < result["replies"] <= result["calls"] or not result["request_bytes"]
                or not result["reply_bytes"] or bool(result["pictures"]) != bool(result["picture_bytes"])):
            raise ValueError(f"{name} has inconsistent call or picture counts")
    return f"owner scorecard: pass, stage {stage}"


def gate(args):
    args.evidence.mkdir(parents=True, exist_ok=True)
    if args.command == "g7":
        hosts = (args.host,) if args.host else HOSTS
        name = f"g7-{args.host}" if args.host else "g7"
        checks = [(args.evidence / f"host-{host}.json", host) for host in hosts]
    else:
        name = "g8"
        checks = [(args.scorecard or args.evidence / "owner-scorecard.json", None)]

    lines = []
    pending = False
    builds = set()
    for path, host in checks:
        try:
            record = read_json(path)
            result = check_host(record, host, args.stage) if host else check_owner(record, args.stage)
            if host:
                build = build_stamp(record["argent_build"])
                expected_build = build_stamp(args.argent_build) if args.argent_build is not None else None
                if expected_build is not None and build != expected_build:
                    raise ValueError(f"expected Argent build {expected_build}, found {build}")
                builds.add((record["argent_version"], build))
                result += f", Argent {record['argent_version']} build {build}"
        except (OSError, ValueError) as error:
            result = f"pending, {path.name}: {error}"
            pending = True
        lines.append(result)
    if len(builds) > 1:
        lines.append("pending: mixed Argent builds in host records")
        pending = True
    report = "\n".join(lines) + "\n"
    (args.evidence / f"{name}.log").write_text(report, encoding="utf-8")
    print(report, end="")
    return int(pending)


def template(args):
    stage = args.stage
    if args.command == "host-template":
        record = dict(kind="host", stage=stage, host=args.host, host_version="", argent_version="", argent_build="",
                      revision="")
        groups = HOST_CASES
    else:
        record = dict(kind="owner", stage=stage, tasks={
            task["id"]: dict.fromkeys((*COUNTS, "seconds", "status", "note"))
            | {"passes_when": task.get("owner_passes_when", task["passes_when"])}
            for task in tasks_for(stage)
        })
        groups = OWNER_CASES
    record["signed_by"] = None
    cases = {case: {"status": None, "evidence": ""} for case in cases_for(groups, stage)}
    if args.command == "host-template":
        for case, fields in HOST_FIELDS.items():
            cases[case].update(dict.fromkeys(fields))
        cases["model-delivery"].update(text_source=None, picture_received=None, picture_text_source=None,
                                       picture_reply_source=None, picture_structured_content=None)
        cases["random-word"].update(word="", answer="")
        cases["timeout-retry"]["repeated"] = None
    record["cases"] = cases
    print(json.dumps(record, indent=2))
    return 0


def result_pictures(result):
    blocks = object_value(result, "tool result").get("content")
    if not isinstance(blocks, list) or not blocks:
        raise ValueError("tool result requires a JSON text block")
    *pictures, text_block = (object_value(block, "content block") for block in blocks)
    if text_block.get("type") != "text" or not text(text_block.get("text")):
        raise ValueError("tool result must end with a JSON text block")
    fields = object_value(json.loads(text_block["text"]), "tool result text")
    if pictures:
        if "structuredContent" in result or any(block.get("type") != "image" for block in pictures):
            raise ValueError("picture results require images and JSON text alone")
    else:
        structured = object_value(result.get("structuredContent"), "structuredContent")
        if json.dumps(fields, sort_keys=True) != json.dumps(structured, sort_keys=True):
            raise ValueError("structuredContent must match the JSON text")
    return pictures


def trace_counts(path, without_instructions, *, counts=None):
    if counts is None:
        counts = dict.fromkeys(COUNTS, 0)
    outstanding = set()
    descriptions = False
    with path.open(encoding="utf-8") as trace:
        for line in trace:
            event = object_value(json.loads(line), "wire event")
            message = object_value(event.get("message"), "wire message")
            identity = message.get("id")
            direction = event.get("direction")
            if direction == "request" and message.get("method") == "tools/call":
                if type(identity) not in (int, str) or identity in outstanding:
                    raise ValueError("tools/call needs a unique request id")
                outstanding.add(identity)
                counts["calls"] += 1
                counts["request_bytes"] += len(json_bytes(message))
            if direction != "reply":
                continue
            if "method" in message:
                continue
            result = message.get("result", {})
            if without_instructions and isinstance(result, dict):
                if "instructions" in result:
                    raise ValueError("the host received instructions")
                tools = result.get("tools", [])
                descriptions |= bool(tools) and all(text(tool.get("description")) for tool in tools)
            if type(identity) not in (int, str) or identity not in outstanding:
                continue
            outstanding.remove(identity)
            counts["replies"] += 1
            counts["reply_bytes"] += len(json_bytes(message))
            if "error" in message:
                continue
            for block in result_pictures(result):
                picture = base64.b64decode(block.get("data", ""), validate=True)
                if not picture:
                    raise ValueError("empty image in tool reply")
                counts["pictures"] += 1
                counts["picture_bytes"] += len(picture)
    if without_instructions and not descriptions:
        raise ValueError("the trace has no tool descriptions")
    return counts


def drive(command, request, timeout):
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, start_new_session=True) as driver:
        try:
            output, _ = driver.communicate(json_bytes(request) + b"\n", timeout=timeout)
        except (subprocess.TimeoutExpired, KeyboardInterrupt) as error:
            with suppress(ProcessLookupError):
                os.killpg(driver.pid, signal.SIGKILL)
            driver.wait()
            if isinstance(error, KeyboardInterrupt):
                raise
            return {"status": "timeout", "note": f"Driver exceeded {timeout:g} seconds."}
    if driver.returncode != 0:
        return {"status": "fail", "note": f"Driver exited {driver.returncode}."}
    result = object_value(json.loads(output), "driver verdict")
    if result.get("status") not in OUTCOMES or not text(result.get("note")):
        raise ValueError("expected a driver status and note")
    return {"status": result["status"], "note": result["note"]}


def run_task(args, task, work):
    started = time.monotonic()
    path = work / "wire.jsonl"
    request = dict(task=task, stage=args.stage, expose_instructions=not args.without_instructions,
                   trace=str(path))
    try:
        verdict = drive(args.driver, request, args.timeout)
    except (OSError, ValueError) as error:
        verdict = {"status": "fail", "note": f"Driver could not report a verdict. {error}"}

    counts = dict.fromkeys(COUNTS, 0)
    try:
        trace_counts(path, args.without_instructions, counts=counts)
        if verdict["status"] == "pass" and not counts["replies"]:
            raise ValueError("no tool replies")
    except (OSError, ValueError, AttributeError, TypeError) as error:
        if verdict["status"] == "pass":
            verdict["status"] = "fail"
        verdict["note"] += f" Wire evidence incomplete. {error}"
    return dict(verdict, **counts, seconds=round(time.monotonic() - started, 3))


def list_tasks(args):
    print(f"{'Task':<25} {'Fixture':<35} Prompt")
    for task in tasks_for(args.stage):
        print(f"{task['id']:<25} {task['fixture']:<35} {task['prompt']}")
    return 0


def run_trial(args):
    tasks = tasks_for(args.stage)
    if args.task:
        tasks = [task for task in tasks if task["id"] == args.task]
    if not tasks or not args.driver or not 0 < args.timeout < math.inf:
        raise ValueError("supply a driver, a positive timeout, and a task in the selected stage")
    if not args.replace and os.path.lexists(args.output):
        raise ValueError(f"{args.output} already exists. Choose a new output or use --replace.")

    rows = {}
    print(f"{'Task':<25} {'Calls':>5} {'Replies':>7} {'Pictures':>8} {'Request B':>10} {'Reply B':>10} Outcome")
    for task in tasks:
        with tempfile.TemporaryDirectory(prefix="argent-trial-") as directory:
            result = run_task(args, task, Path(directory))
        rows[task["id"]] = result
        print(f"{task['id']:<25} {result['calls']:>5} {result['replies']:>7} {result['pictures']:>8} "
              f"{result['request_bytes']:>10} {result['reply_bytes']:>10} {result['status']}", flush=True)

    record = {"kind": "fixture", "stage": args.stage, "instructions_exposed": not args.without_instructions,
              "tasks": rows}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=args.output.parent, mode="w", encoding="utf-8", delete=False) as output:
        temporary = Path(output.name)
        try:
            json.dump(record, output, indent=2)
            output.write("\n")
            output.close()
            if args.replace:
                temporary.replace(args.output)
            else:
                os.link(temporary, args.output)
        finally:
            temporary.unlink(missing_ok=True)
    return int(any(row["status"] != "pass" for row in rows.values()))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command")
    stage_env = os.environ.get("ARGENT_AGENT_STAGE")
    stage = int(stage_env) if stage_env in ("2", "3") else 1
    for command, action in (("tasks", list_tasks), ("run", run_trial), ("host-template", template),
                            ("owner-template", template), ("g7", gate), ("g8", gate)):
        sub = commands.add_parser(command)
        sub.add_argument("--stage", type=int, choices=(1, 2, 3), default=stage)
        sub.set_defaults(action=action)
        if command in ("g7", "g8"):
            sub.add_argument("evidence", type=Path)
        if command in ("g7", "host-template"):
            sub.add_argument("--host", required=command == "host-template", choices=HOSTS)
        if command == "g7":
            sub.add_argument("--argent-build", help="Expected embedded build UUID for all records.")
        if command == "g8":
            sub.add_argument("--scorecard", type=Path)
        if command == "run":
            sub.add_argument("--output", type=Path, required=True)
            sub.add_argument("--replace", action="store_true", help="Replace an existing scorecard at --output.")
            sub.add_argument("--task")
            sub.add_argument("--without-instructions", action="store_true")
            sub.add_argument("--timeout", type=float, default=120)
            sub.add_argument("--driver", nargs=argparse.REMAINDER, required=True)
    args = parser.parse_args()
    try:
        return args.action(args) if args.command else list_tasks(argparse.Namespace(stage=stage))
    except KeyboardInterrupt:
        return 130
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    sys.exit(main())
