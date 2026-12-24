import argparse
import base64
from contextlib import redirect_stdout
import hashlib
from io import StringIO
import json
import math
import os
from pathlib import Path
import platform
import plistlib
import re
import runpy
import selectors
import stat
import subprocess
import sys
import time
import unicodedata
from uuid import UUID
from xml.parsers.expat import ExpatError


class GateFailure(Exception):
    pass


ROOT = Path(__file__).resolve().parents[3]


def require(condition, message):
    if not condition:
        raise GateFailure(message)


def document(path):
    return json.loads(path.read_text())


def check_schema(value, schema, definitions, path="result"):
    if "$ref" in schema:
        check_schema(value, definitions[schema["$ref"]], definitions, path)
        return
    if "anyOf" in schema:
        for alternate in schema["anyOf"]:
            try:
                check_schema(value, alternate, definitions, path)
                return
            except GateFailure:
                continue
        raise GateFailure(f"{path} matches no allowed shape")
    if "enum" in schema:
        require(any(type(value) is type(item) and value == item for item in schema["enum"]),
                f"{path} is not one of the allowed values")
    types = schema.get("type")
    if types is not None:
        if isinstance(types, str):
            types = [types]
        checks = {
            "object": type(value) is dict,
            "array": type(value) is list,
            "string": type(value) is str,
            "integer": type(value) is int,
            "number": type(value) in (int, float),
            "boolean": type(value) is bool,
            "null": value is None,
        }
        require(any(checks[kind] for kind in types), f"{path} has the wrong type")
    if isinstance(value, dict):
        properties = schema.get("properties", {})
        required = schema.get("required", properties)
        require(set(required) <= value.keys() <= properties.keys(), f"{path} has the wrong fields")
        for key, item in value.items():
            check_schema(item, properties[key], definitions, f"{path}.{key}")
    if isinstance(value, list):
        require(schema.get("minItems", len(value)) <= len(value) <= schema.get("maxItems", len(value)),
                f"{path} has the wrong item count")
        for index, item in enumerate(value):
            check_schema(item, schema["items"], definitions, f"{path}[{index}]")
    if isinstance(value, str):
        if "minLength" in schema:
            require(len(value) >= schema["minLength"], f"{path} is shorter than its minimum length")
        if "maxLength" in schema:
            require(len(value) <= schema["maxLength"], f"{path} exceeds its label length")
            require(not any(unicodedata.category(char) in {"Cc", "Cf", "Zl", "Zp"} for char in value),
                    f"{path} contains a control character")
        if schema.get("pattern"):
            require(re.fullmatch(schema["pattern"], value) is not None, f"{path} has the wrong format")
        if schema.get("format") == "uuid":
            try:
                UUID(value)
            except ValueError as error:
                raise GateFailure(f"{path} is not a UUID") from error
    if type(value) in (int, float):
        require(math.isfinite(value), f"{path} is not finite")
        require(schema.get("minimum", value) <= value <= schema.get("maximum", value),
                f"{path} is outside its range")


MODERN = "2026-07-28"
LEGACY = "2025-06-18"
META = "io.modelcontextprotocol/"
TOOL_TIMEOUT = 25
TOOLS_AT_STAGE = [
    {"status", "view_frame", "adjust_frames"},
    {"list_frames", "get_frame", "view_roll", "compare_frames", "review_frames", "list_stocks",
     "list_presets", "set_roll_look", "paste_adjustments", "reset_frames", "set_flags", "undo"},
    {"add_mask", "update_mask", "delete_mask", "develop", "develop_status"},
]


class Bridge:
    def __init__(self, executable, era, evidence, label):
        self.era = era
        self.wire_path = evidence / f"{label}.jsonl"
        self.wire_path.write_bytes(b"")
        self.stderr_path = evidence / f"{label}.stderr"
        self.stderr = self.stderr_path.open("wb")
        self.process = subprocess.Popen([executable, "--mcp"], stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=self.stderr)
        self.buffer = bytearray()
        self.sequence = 0
        self.readable = selectors.DefaultSelector()
        self.readable.register(self.process.stdout, selectors.EVENT_READ)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.process.stdin.close()
        try:
            self.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
            raise GateFailure("bridge stayed alive after stdin closed")
        finally:
            self.readable.close()
            self.process.stdout.close()
            self.stderr.close()

    def send(self, method, params, request_id=None):
        message = {"jsonrpc": "2.0", "method": method, "params": dict(params)}
        if request_id is not None:
            message["id"] = request_id
        if self.era == MODERN:
            message["params"].setdefault("_meta", {}).update({
                META + "protocolVersion": MODERN,
                META + "clientCapabilities": {},
                META + "clientInfo": {"name": "Argent fixture gate", "version": "1"},
            })
        self.process.stdin.write(json.dumps(message).encode() + b"\n")
        self.process.stdin.flush()

    def begin(self, method, params):
        self.sequence += 1
        self.send(method, params, self.sequence)
        return self.sequence

    def receive(self, timeout=TOOL_TIMEOUT):
        deadline = time.monotonic() + timeout
        while b"\n" not in self.buffer:
            ready = self.readable.select(max(0, deadline - time.monotonic()))
            require(ready, "timed out waiting for a bridge reply")
            data = os.read(self.process.stdout.fileno(), 65_536)
            require(data, "bridge ended before its reply")
            self.buffer += data
            require(len(self.buffer) <= 24 * 1024 * 1024, "bridge reply exceeds the gate limit")
        line, _, self.buffer = self.buffer.partition(b"\n")
        with self.wire_path.open("ab") as stream:
            stream.write(line + b"\n")
        response = json.loads(line)
        require(isinstance(response, dict) and response.get("jsonrpc") == "2.0", "malformed bridge envelope")
        return response

    def reply(self, request_id):
        deadline = time.monotonic() + TOOL_TIMEOUT
        while True:
            remaining = deadline - time.monotonic()
            require(remaining > 0, "timed out waiting for the final reply")
            answer = self.receive(remaining)
            if "id" in answer:
                require(answer["id"] == request_id, "unexpected reply id")
                return answer
            check_progress(answer)

    def request(self, method, params):
        return self.reply(self.begin(method, params))

    def initialize(self):
        if self.era == LEGACY:
            result = self.request("initialize", {
                "protocolVersion": LEGACY, "capabilities": {},
                "clientInfo": {"name": "Argent fixture gate", "version": "1"},
            })
            require(result.get("result", {}).get("protocolVersion") == LEGACY, "legacy handshake failed")
            self.send("notifications/initialized", {})

    def call(self, tool, arguments=None):
        return self.request("tools/call", {"name": tool, "arguments": arguments or {}})


TOOL_ERRORS = {
    "agents_off", "app_unreachable", "internal_error", "bridge_outdated", "waiting_for_person", "not_allowed",
    "no_roll", "roll_changed", "invalid_arguments", "out_of_range", "too_large",
    "unknown_reference", "edit_changed", "not_ready", "timed_out", "source_unavailable",
    "frame_busy", "app_busy", "developing", "no_frame_open", "frame_not_open",
    "previews_not_allowed", "preview_unavailable", "stock_missing", "stock_changed",
    "preset_missing", "preset_changed", "removals_present", "selection_would_move",
    "undo_unavailable", "models_missing", "mask_limit", "mask_pending", "busy", "job_unknown", "save_failed",
}


def wire_id(value):
    return type(value) is str or (type(value) is int and -(2**63) <= value < 2**63)


def finite_number(value):
    return type(value) is int or (type(value) is float and math.isfinite(value))


def check_progress(response):
    require(set(response) == {"jsonrpc", "method", "params"}
            and response["jsonrpc"] == "2.0" and response["method"] == "notifications/progress",
            "unexpected bridge notification")
    params = response["params"]
    require(isinstance(params, dict) and {"progressToken", "progress"} <= params.keys()
            <= {"progressToken", "progress", "total"}, "unexpected fields in progress")
    require(wire_id(params["progressToken"]), "invalid progress token")
    progress = params["progress"]
    require(finite_number(progress) and progress >= 0, "progress must be a finite nonnegative number")
    if "total" in params:
        total = params["total"]
        require(finite_number(total) and total >= progress, "progress total must be finite and at least progress")
    return params["progressToken"]


def check_tool_error(fields, tool=None):
    code = fields.get("code")
    if tool == "set_roll_look" and code == "not_ready" and fields.get("reason") in ("baseline_outdated", "adjustment_unavailable"):
        suite = document(Path(__file__).with_name("set_roll_look.json"))
        schema = suite["baseline_refusal_schema"]
        check_schema(fields, schema, {})
        refs = fields["references"]
        cap = schema["properties"]["references"]["maxItems"]
        require(len(refs) == min(fields["frame_count"], cap), "blocking reference count does not match frame_count")
        identifier = r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
        require(all(re.fullmatch(identifier, ref[key]) for ref in refs for key in ("opening_id", "frame_id")),
                "invalid blocking frame reference UUID")
        pairs = {(UUID(ref["opening_id"]), UUID(ref["frame_id"])) for ref in refs}
        require(len(pairs) == len(refs), "duplicate blocking frame reference")
        return code
    text_fields = {"message", "next", "busy", "field", "reason"}
    require(type(code) is str and code in TOOL_ERRORS, "tool error has unknown code")
    bounds = {"minimum", "maximum"} if code == "out_of_range" else set()
    require(fields.keys() <= text_fields | bounds | {"code", "reference", "job_id", "limit"},
            "unexpected field in tool error")
    require(all(finite_number(fields[key]) for key in bounds & fields.keys()), "invalid tool error bounds")
    if bounds and bounds <= fields.keys():
        require(fields["minimum"] <= fields["maximum"], "tool error bounds are reversed")
    require(all(type(fields[key]) is str for key in text_fields & fields.keys()), "tool error text must be a string")
    if code == "internal_error":
        require(fields.keys() == {"code", "next"} and fields["next"].strip(), "invalid internal error guidance")
    if "limit" in fields:
        limit = fields["limit"]
        require(code == "too_large" and fields.get("field", "").strip()
                and type(limit) is int and limit > 0, "invalid tool error limit")
    if "job_id" in fields:
        check_schema(fields["job_id"], {"type": "string", "format": "uuid"}, {})
    if "reference" in fields:
        identifier = {"type": "string", "format": "uuid"}
        reference = {"type": "object", "required": ["opening_id", "frame_id"], "properties": {
            "opening_id": identifier, "frame_id": identifier,
            "revision": {"type": "string", "pattern": "[0-9a-f]{64}"},
        }}
        check_schema(fields["reference"], reference, {})
    return code


def decode_tool_reply(response, era):
    require(isinstance(response, dict) and set(response) == {"jsonrpc", "id", "result"}
            and response["jsonrpc"] == "2.0" and wire_id(response["id"]), "unexpected tool response envelope")
    result = response["result"]
    allowed = {"isError", "content", "structuredContent"}
    if era == MODERN:
        allowed |= {"resultType", "_meta"}
    require(isinstance(result, dict) and result.keys() <= allowed, "unexpected field in tool response")
    is_error = result.get("isError", False)
    require(type(is_error) is bool, "isError must be Boolean")
    if era == MODERN:
        require(result.get("resultType") == "complete", "modern tool result is incomplete")
        metadata = result.get("_meta")
        require(isinstance(metadata, dict) and set(metadata) == {META + "serverInfo"}, "unexpected modern tool metadata")
        server = metadata[META + "serverInfo"]
        require(isinstance(server, dict) and set(server) == {"name", "version"}
                and all(type(value) is str and value for value in server.values()), "invalid server identity")
    content = result.get("content")
    require(isinstance(content, list) and content, "missing tool result data")
    text = content[-1]
    require(isinstance(text, dict) and set(text) == {"type", "text"} and text["type"] == "text"
            and type(text["text"]) is str, "tool result lacks its text copy")
    images = content[:-1]
    for image in images:
        require(isinstance(image, dict) and set(image) == {"type", "mimeType", "data"}
                and image["type"] == "image" and image["mimeType"] == "image/jpeg"
                and type(image["data"]) is str, "tool result has unexpected content")
    try:
        fields = json.loads(text["text"])
        require(isinstance(fields, dict), "tool result text must encode an object")
        payload = json.dumps(fields, sort_keys=True, allow_nan=False)
        if images:
            require("structuredContent" not in result, "image reply includes structuredContent")
        else:
            structured = result.get("structuredContent")
            require(isinstance(structured, dict), "tool result lacks its structured copy")
            require(json.dumps(structured, sort_keys=True, allow_nan=False) == payload,
                    "tool result and text copy differ")
    except ValueError as error:
        raise GateFailure("invalid JSON in tool result text") from error
    if is_error:
        require(not images, "tool error contains an image")
    return fields, images, is_error


def tool_reply(response, era, tool=None):
    fields, images, is_error = decode_tool_reply(response, era)
    return fields, images, check_tool_error(fields, tool) if is_error else None


def check_jpeg(image, forbidden, evidence):
    data = base64.b64decode(image["data"], validate=True)
    require(not any(marker.encode() in data for marker in forbidden), "fixture marker in JPEG")
    checker = Path(__file__).resolve().parents[1] / "jpeg-segments.py"
    inspect = runpy.run_path(checker)["list_segments"]
    with evidence.open("w") as log, redirect_stdout(log):
        inspect(data)


FORBIDDEN_KEYS = {"gps", "exif", "iptc", "xmp", "path", "folder", "source_path", "capture_time",
                  "capture_date", "camera_serial", "lens_serial", "camera_name", "lens_name", "recipe"}
ABSOLUTE_PATH = re.compile(r"""file://|(?<![\w./:-])/+[^\s/'"\\]""", re.IGNORECASE)
COLON_PATH = re.compile(r"""(?<=:)/[^\s/'"\\]""")
SCHEMA_REFERENCE = re.compile(r"#/(?:properties|\$defs)(?:/\w+)+")
HTTP_URL = re.compile(r"""(?<![\w+.-])https?://[^\s<>'"\\]+""", re.IGNORECASE)


def scan_result(value, forbidden):
    if isinstance(value, dict):
        require(not (set(value) & FORBIDDEN_KEYS), "private field in reply")
        for key, item in value.items():
            if key == "$ref" and isinstance(item, str) and SCHEMA_REFERENCE.fullmatch(item):
                continue
            scan_result(item, forbidden)
    elif isinstance(value, list):
        for item in value:
            scan_result(item, forbidden)
    elif isinstance(value, str):
        require(not any(marker in value for marker in forbidden), "fixture marker in reply or log")
        require(ABSOLUTE_PATH.search(value) is None and COLON_PATH.search(HTTP_URL.sub(" ", value)) is None,
                "filesystem path in reply or log")


def scan_wire_reply(reply, forbidden):
    result = reply.get("result")
    if isinstance(result, dict) and isinstance(result.get("content"), list):
        content = []
        for item in result["content"]:
            if isinstance(item, dict) and item.keys() == {"type", "mimeType", "data"} \
                    and item["type"] == "image" and item["mimeType"] == "image/jpeg":
                item = {"type": item["type"], "mimeType": item["mimeType"]}
            content.append(item)
        reply = {**reply, "result": {**result, "content": content}}
    scan_result(reply, forbidden)


def fixture_driver(args, action, *values):
    require(args.driver is not None, "set ARGENT_AGENT_GATE_DRIVER to the isolated fixture driver")
    call = subprocess.run([args.driver, action, *map(str, values)], check=True, capture_output=True,
                          timeout=TOOL_TIMEOUT)
    observed = json.loads(call.stdout)
    require(isinstance(observed, dict), "fixture driver returned no observation")
    with (args.evidence / "fixture-driver.jsonl").open("a") as stream:
        stream.write(json.dumps({"action": action, "observed": observed}) + "\n")
    return observed


def prepare_case(args, case_directory, tool, case, call_tool):
    script = case_directory / case.get("prepare", f"{tool}.py")
    require("prepare" not in case or script.is_file(), f"{tool}/{case['name']} names a missing preparation script")
    if not script.is_file():
        prepared = fixture_driver(args, "g6-case", tool, case["name"])
        return prepared.get("arguments", case.get("arguments", {}))

    label = f"{tool}/{case['name']}"
    print(f"PREPARE {label} with {script.name}")
    output = StringIO()
    try:
        with redirect_stdout(output):
            runpy.run_path(str(script), init_globals={"case_name": case["name"], "call_tool": call_tool},
                           run_name="__main__")
        arguments = json.loads(output.getvalue())
    except (Exception, SystemExit) as error:
        raise GateFailure(f"{label} preparation failed ({error})") from error
    require(isinstance(arguments, dict), f"{label} preparation must print a JSON arguments object")
    return arguments


def allowed(bridge, args, era):
    bridge.initialize()
    fields, _, code = tool_reply(bridge.call("status"), era)
    require(code == "waiting_for_person" and "roll" not in fields, "roll was exposed before Allow")
    fixture_driver(args, "allow", era)
    fields, _, code = tool_reply(bridge.call("status"), era)
    require(code is None and "roll" in fields, "Allow did not grant status")
    return fields


def g2(args, executable):
    socket = args.container / "m.sock"

    def no_socket():
        try:
            socket.lstat()
        except FileNotFoundError:
            return
        raise GateFailure("socket remained present while agents were off")

    def status_code(bridge, expected):
        fields, pictures, code = tool_reply(bridge.call("status"), LEGACY)
        require(code == expected and not pictures and "roll" not in fields, f"expected {expected}")
        return fields

    fixture_driver(args, "off-stopped")
    no_socket()
    with Bridge(executable, LEGACY, args.evidence, "off-stopped") as bridge:
        bridge.initialize()
        status_code(bridge, "agents_off")
        require(fixture_driver(args, "process") == {"running": False}, "a call started Argent while off")
        no_socket()

    fixture_driver(args, "off-running")
    with Bridge(executable, LEGACY, args.evidence, "knock") as bridge:
        bridge.initialize()
        status_code(bridge, "agents_off")
        require(fixture_driver(args, "knock") == {"visible": True}, "the knock did not offer Settings")
        no_socket()
    fixture_driver(args, "on-empty")
    socket_mode = socket.lstat().st_mode
    require(stat.S_ISSOCK(socket_mode) and stat.S_IMODE(socket_mode) == 0o600,
            "enabled app has no owner-only socket")
    with Bridge(executable, LEGACY, args.evidence, "no-roll") as bridge:
        bridge.initialize()
        status_code(bridge, "no_roll")
        require(fixture_driver(args, "questions") == {"count": 0}, "no-roll call asked for consent")

    fixture_driver(args, "open-fixture")
    with Bridge(executable, LEGACY, args.evidence, "decline") as bridge:
        bridge.initialize()
        status_code(bridge, "waiting_for_person")
        status_code(bridge, "waiting_for_person")
        require(fixture_driver(args, "questions") == {"count": 1}, "repeated calls made another question")
        fixture_driver(args, "decline", LEGACY)
        status_code(bridge, "not_allowed")

    for event, code in [
        ("disconnect", "not_allowed"), ("off-running", "agents_off"),
        ("reopen-fixture", "roll_changed"), ("stop", "no_roll"),
    ]:
        fixture_driver(args, "on-fixture")
        with Bridge(executable, LEGACY, args.evidence, f"end-{event}") as bridge:
            initial = allowed(bridge, args, LEGACY)
            fixture_driver(args, event)
            if event == "stop":
                require(fixture_driver(args, "process") == {"running": False}, "Argent did not quit")
            fields = status_code(bridge, code)
            if event == "off-running":
                no_socket()
            elif event == "stop":
                require(fields.keys() == {"code", "next"}
                        and initial["roll"]["opening_id"].casefold() not in fields["next"].casefold(),
                        "post-quit status disclosed the old opening or returned other data")
                require(fixture_driver(args, "process") == {"running": True}, "the call did not restart Argent")
                require(socket.is_socket(), "restarted Argent has no socket")
                require(fixture_driver(args, "questions") == {"count": 0}, "empty restart asked for consent")
            # Another opening, or agents turned on again, asks once more on the same bridge. A refusal stands.
            fixture_driver(args, "on-fixture")
            if event == "disconnect":
                status_code(bridge, "not_allowed")
            else:
                status_code(bridge, "waiting_for_person")
                require(fixture_driver(args, "questions") == {"count": 1}, "a later opening was not asked for")
        fixture_driver(args, "on-fixture")
        with Bridge(executable, LEGACY, args.evidence, f"reconnect-{event}") as bridge:
            renewed = allowed(bridge, args, LEGACY)
            if event in {"reopen-fixture", "stop"}:
                require(initial["roll"]["opening_id"] != renewed["roll"]["opening_id"], "opening id was reused")

    for mode, tool in [("read", "status"), ("render", "view_frame"), ("write", "adjust_frames")]:
        fixture_driver(args, "on-fixture")
        with Bridge(executable, LEGACY, args.evidence, f"held-{mode}") as bridge:
            allowed(bridge, args, LEGACY)
            held = fixture_driver(args, "hold", mode)
            require(held.get("tool") == tool, f"fixture did not hold {tool}")
            prior = fixture_driver(args, "target")
            require(isinstance(prior.get("revision"), str) and len(prior["revision"]) == 64, "missing target digest")
            call_id = bridge.begin("tools/call", {
                "name": held["tool"], "arguments": held.get("arguments", {}),
                "_meta": {"progressToken": call_token(mode)},
            })
            require(check_progress(bridge.receive()) == call_token(mode), "no in-flight call receipt")
            fixture_driver(args, "disconnect")
            fixture_driver(args, "release", mode)
            fields, _, code = tool_reply(bridge.reply(call_id), LEGACY)
            require(code == "not_allowed" and "roll" not in fields, "held result was published")
            require(fixture_driver(args, "target") == prior, "held call changed the target")
            status_code(bridge, "not_allowed")


def call_token(mode):
    return f"p08-held-{mode}"


def cases_for_stage(paths, stage):
    tool_stages = {tool: level for level, tools in enumerate(TOOLS_AT_STAGE, 1) for tool in tools}
    active = {}
    for path in paths:
        suite = document(path)
        tool = suite["tool"]
        require(tool in tool_stages and suite["cases"], f"unknown tool or empty cases in {path.name}")
        tool_stage = tool_stages[tool]
        for case in suite["cases"]:
            name = case["name"]
            first = case.get("stage", tool_stage)
            last = case.get("max_stage")
            require(type(first) is int and tool_stage <= first <= len(TOOLS_AT_STAGE)
                    and (last is None or type(last) is int and first <= last <= len(TOOLS_AT_STAGE)),
                    f"invalid stage span for {tool}/{name}")
            if stage < first or (last is not None and stage > last):
                maximum = f" through {last}" if last is not None else " and above"
                print(f"SKIP {tool}/{name} at stage {stage} (applies to stage {first}{maximum})")
                continue
            selected = active.setdefault(tool, [])
            require(all(existing["name"] != name for _, existing in selected),
                    f"duplicate case {tool}/{name} at stage {stage}")
            selected.append((suite, case))
    return active


def check_case_success(fields, suite, case):
    schema = case["schema"] if "schema" in case else suite["schema"]
    check_schema(fields, schema, suite.get("definitions", {}))
    if suite["tool"] == "status" and "open_frame" in case:
        require((fields["open_frame"] is not None) == case["open_frame"],
                f"status/{case['name']} has an unexpected frame state")


def check_case_error(fields, suite, case):
    if "error_schema" in case:
        check_schema(fields, case["error_schema"], suite.get("definitions", {}))


def check_status_probe(reply, active_cases):
    require(reply.get("code") is None and reply.get("pictureBytes") == [], "status probe did not succeed")
    fields = reply["fields"]
    failure = None
    for suite, case in active_cases:
        if case.get("error") is not None:
            continue
        try:
            check_case_success(fields, suite, case)
        except GateFailure as error:
            failure = error
            continue
        return fields
    if failure is not None:
        raise failure
    raise GateFailure("status probe has no active successful case")


def g6(args, executable):
    require(args.markers is not None, "provide a manifest of the fixture markers with --markers")
    markers = document(args.markers)
    require(set(markers) >= {"capture_time", "exif", "gps", "xmp", "path"}, "missing fixture marker category")
    require(all(isinstance(value, str) and len(value) >= 8 for value in markers.values()), "invalid fixture marker")
    forbidden = list(markers.values())
    case_directory = Path(__file__).parent
    cases = cases_for_stage(sorted(case_directory.glob("*.json")), args.stage)
    if args.status_probe:
        fields = check_status_probe(document(args.status_probe), cases.get("status", []))
        scan_result(fields, forbidden)
        return
    unbuilt = set()
    for era in (LEGACY, MODERN):
        fixture_driver(args, "g6-fixture", era)
        with Bridge(executable, era, args.evidence, era) as bridge:
            bridge.initialize()
            catalogue = bridge.request("tools/list", {}).get("result", {}).get("tools", [])
            tools = [item["name"] for item in catalogue]
            require(len(tools) == len(set(tools)) and set(tools) == set.union(*TOOLS_AT_STAGE[:args.stage]),
                    "the shipped tool list does not match the gate's stage")
            missing = set(tools) - cases.keys()
            require(args.allow_unbuilt or not missing, "a shipped tool has no G6 cases")
            fields, _, code = tool_reply(bridge.call("status"), era)
            require(code == "waiting_for_person" and "roll" not in fields, "unapproved status exposed data")
            fixture_driver(args, "allow", era)

            def check_content(fields, images, label):
                scan_result(fields, forbidden)
                for index, image in enumerate(images):
                    log = args.evidence / f"{era}-{label}-{index}.segments"
                    check_jpeg(image, forbidden, log)

            for tool in tools:
                if tool in missing:
                    fields, images, is_error = decode_tool_reply(bridge.call(tool), era)
                    if not is_error or fields.get("code") != "not_built":
                        reported = check_tool_error(fields) if is_error else "a result"
                        raise GateFailure(f"{era} {tool} has no G6 cases and returned {reported}")
                    require(fields.keys() == {"code", "next"} and type(fields["next"]) is str
                            and fields["next"].strip(), f"{era} {tool} has invalid not_built stub fields")
                    check_content(fields, images, tool)
                    unbuilt.add(tool)
                    print(f"UNBUILT {era} {tool} returned not_built")
                    continue
                for suite, case in cases[tool]:
                    label = f"{tool}-{case['name']}"
                    prep_calls = 0

                    def call_tool(name, arguments=None):
                        nonlocal prep_calls
                        require(name in tools and (arguments is None or isinstance(arguments, dict)),
                                "preparation must call a listed tool with object arguments")
                        prep_calls += 1
                        fields, images, code = tool_reply(bridge.call(name, arguments), era, name)
                        check_content(fields, images, f"{label}-prepare-{prep_calls}")
                        return fields, code

                    arguments = prepare_case(args, case_directory, tool, case, call_tool)
                    fields, images, code = tool_reply(bridge.call(tool, arguments), era, tool)
                    require(code == case.get("error"), f"{tool}/{case['name']} returned an unexpected code")
                    if code is None:
                        check_case_success(fields, suite, case)
                    else:
                        check_case_error(fields, suite, case)
                    require(len(images) == case["pictures"], f"{tool}/{case['name']} returned the wrong image count")
                    check_content(fields, images, label)
                    if args.allow_unbuilt:
                        print(f"PASS {era} {tool}/{case['name']}")
        for line in bridge.wire_path.read_text().splitlines():
            scan_wire_reply(json.loads(line), forbidden)
        scan_result(bridge.stderr_path.read_text(), forbidden)
    return sorted(unbuilt)


def main():
    parser = argparse.ArgumentParser(
        description="Run Argent's release wire gates on an isolated fixture.",
        epilog="The fixture driver takes an action and arguments and prints one JSON observation. "
               "G6 asks it to install the marked fixture (g6-fixture), grant access (allow), "
               "and prepare each tool case (g6-case). The gate sends all bridge requests.",
    )
    parser.add_argument("gate", choices=["g2", "g6"])
    parser.add_argument("evidence", type=Path)
    parser.add_argument("--bundle", type=Path, default=ROOT / "build/Argent.app")
    parser.add_argument("--container", type=Path, default=os.environ.get("ARGENT_AGENT_GATE_CONTAINER"))
    parser.add_argument("--driver", default=os.environ.get("ARGENT_AGENT_GATE_DRIVER"))
    parser.add_argument("--markers", type=Path, default=os.environ.get("ARGENT_AGENT_GATE_MARKERS"))
    parser.add_argument("--stage", type=int, choices=(1, 2, 3), default=1)
    parser.add_argument("--status-probe", type=Path, help="Validate an isolated status probe as partial G6 evidence")
    parser.add_argument("--allow-unbuilt", action="store_true",
                        help="Allow a partial signed G6 run when tools without cases return not_built in both eras")
    args = parser.parse_args()
    if args.allow_unbuilt and (args.gate != "g6" or args.status_probe is not None):
        parser.error("--allow-unbuilt requires a signed G6 run")
    args.evidence.mkdir(parents=True, exist_ok=True)
    (args.evidence / "fixture-driver.jsonl").write_bytes(b"")
    action = g2 if args.gate == "g2" else g6
    receipt = {
        "command": sys.argv,
        "system": platform.platform(),
        "mode": "status-probe" if args.status_probe else "developer-id",
        "head": subprocess.check_output(["git", "rev-parse", "HEAD"], text=True, cwd=ROOT).strip(),
        "stage": args.stage,
    }
    started = time.monotonic()
    try:
        if args.gate == "g6" and args.markers:
            receipt["marker_manifest_sha256"] = hashlib.sha256(args.markers.read_bytes()).hexdigest()
        executable = None
        if args.status_probe is None:
            bundle = args.bundle.resolve()
            require(bundle.is_relative_to((ROOT / "build").resolve()), "use a build from this checkout")
            executable = bundle / "Contents/MacOS/Argent"
            require(executable.is_file(), "build the signed release app before running the gate")
            subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)
            signature = subprocess.run(["codesign", "-dv", "--verbose=4", bundle], check=True, capture_output=True)
            require(b"Authority=Developer ID Application:" in signature.stderr, "the app needs a Developer ID signature")
            entitlements = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", bundle],
                                          check=True, capture_output=True)
            try:
                values = plistlib.loads(entitlements.stdout, fmt=plistlib.FMT_XML)
            except (ExpatError, ValueError) as error:
                raise GateFailure("codesign did not return XML entitlements") from error
            require(isinstance(values, dict) and values.get("com.apple.security.app-sandbox") is True,
                    "the app needs the sandbox entitlement")
            (args.evidence / "codesign.log").write_bytes(signature.stderr)
            require(args.gate != "g2" or args.container is not None, "provide the isolated app container with --container")
            require(args.driver is not None, "provide the isolated fixture driver with --driver")
        else:
            require(args.gate == "g6", "a status probe is only partial G6 evidence")
        unbuilt = action(args, executable)
        message = "PASS status probe (partial G6)" if args.status_probe else f"PASS {args.gate}"
        if unbuilt:
            receipt.update(partial=True, unbuilt_tools=unbuilt)
            message = f"PARTIAL g6 (unbuilt tools: {', '.join(unbuilt)})"
        (args.evidence / f"{args.gate}.log").write_text(message + "\n")
        print(message)
        receipt["exit_status"] = 0
        return 0
    except (GateFailure, OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        message = f"FAIL {args.gate} {error}"
        (args.evidence / f"{args.gate}.log").write_text(message + "\n")
        print(message, file=sys.stderr)
        receipt["exit_status"] = 1
        return 1
    finally:
        receipt["elapsed_seconds"] = time.monotonic() - started
        (args.evidence / "run.json").write_text(json.dumps(receipt, indent=2) + "\n")


if __name__ == "__main__":
    sys.exit(main())
