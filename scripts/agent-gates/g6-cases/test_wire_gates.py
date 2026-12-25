from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import json
from pathlib import Path
import plistlib
import re
import runpy
from subprocess import CompletedProcess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from uuid import UUID


gate = runpy.run_path(Path(__file__).with_name("wire-gates.py"))
STUB = {"code": "not_built", "next": "Use a tool available in this build of Argent."}


def reply(fields, is_error=False, identity=None):
    result = {
        "isError": is_error,
        "structuredContent": fields,
        "content": [{"type": "text", "text": json.dumps(fields)}],
    }
    if identity is not None:
        result.update(resultType="complete", _meta={gate["META"] + "serverInfo": identity})
    return {"jsonrpc": "2.0", "id": 1, "result": result}


class WireGateTests(unittest.TestCase):
    def test_roll_look_refusal_requires_multiple_frame_fields(self):
        fixture = Path(__file__).with_name("fixtures") / "set-roll-look-baseline-refusal.json"
        new = json.loads(fixture.read_bytes())
        check = gate["check_tool_error"]
        failure = gate["GateFailure"]
        self.assertEqual(check(new, "set_roll_look"), "not_ready")
        old = {key: value for key, value in new.items() if key not in {"frame_count", "references"}}
        old["reference"] = new["references"][0]
        for invalid in (old, {**new, "extra": True}, {**new, "frame_count": 1},
                        {**new, "frame_count": True}, {**new, "references": []},
                        {**new, "frame_count": 4, "references": new["references"] * 2},
                        {**new, "references": [new["references"][0]] * 2},
                        {**new, "references": [{"frame_id": "invalid"}]}):
            with self.subTest(invalid=invalid), self.assertRaises(failure):
                check(invalid, "set_roll_look")
        self.assertEqual(check(old, "adjust_frames"), "not_ready")
        with self.assertRaises(failure):
            check(new, "adjust_frames")

    def test_roll_look_refusal_rejects_truncated_or_unusable_references_in_both_eras(self):
        fixtures = Path(__file__).with_name("fixtures")
        for name in ("baseline", "neutral"):
            fields = json.loads((fixtures / f"set-roll-look-{name}-refusal.json").read_bytes())
            first, *remaining = fields["references"]
            for era in (gate["MODERN"], gate["LEGACY"]):
                identity = {"name": "Argent", "version": "1"} if era == gate["MODERN"] else None
                with self.subTest(era=era, fixture=name):
                    self.assertEqual(gate["tool_reply"](reply(fields, True, identity), era, "set_roll_look"),
                                     (fields, [], "not_ready"))
                invalid_cases = [
                    ("set_roll_look", "truncated", {**fields, "references": remaining}),
                    ("set_roll_look", "third reason", {**fields, "reason": "saved_adjustments_unreadable"}),
                    ("adjust_frames", "wrong tool", fields),
                ]
                for key in ("opening_id", "frame_id"):
                    invalid = {**first, key: first[key].replace("-", "")}
                    invalid_cases.append(("set_roll_look", key, {**fields, "references": [invalid, *remaining]}))
                for tool, label, invalid in invalid_cases:
                    with self.subTest(era=era, fixture=name, control=label), self.assertRaises(gate["GateFailure"]):
                        gate["tool_reply"](reply(invalid, True, identity), era, tool)

    def run_signed_gate(self, *, allow_unbuilt=False, stub_fields=STUB, complete=False, entitlement_output="default"):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            bundle = root / "build/Argent.app"
            executable = bundle / "Contents/MacOS/Argent"
            executable.parent.mkdir(parents=True)
            executable.touch()
            markers = root / "markers.json"
            markers.write_text(json.dumps({key: f"fixture-{key}" for key in
                                          ("capture_time", "exif", "gps", "xmp", "path")}))
            evidence = root / "evidence"
            argv = ["wire-gates.py", "g6", str(evidence), "--bundle", str(bundle), "--stage", "1",
                    "--driver", "fixture-driver", "--markers", str(markers)]
            if allow_unbuilt:
                argv.append("--allow-unbuilt")
            requests = []
            commands = []
            identity = {"name": "Argent", "version": "1"}
            tools = ("status", "view_frame", "adjust_frames")

            class FixtureBridge:
                def __init__(self, _executable, era, evidence, label):
                    self.era = era
                    self.wire_path = evidence / f"{label}.jsonl"
                    self.stderr_path = evidence / f"{label}.stderr"
                    self.wire_path.touch()
                    self.stderr_path.touch()
                    self.first_status = True

                def __enter__(self):
                    return self

                def __exit__(self, *_):
                    return None

                def initialize(self):
                    pass

                def request(self, method, _params):
                    requests.append((self.era, method))
                    return {"result": {"tools": [{"name": name} for name in tools]}}

                def call(self, name, arguments=None):
                    requests.append((self.era, name))
                    fields = {}
                    if name == "status" and self.first_status:
                        fields = {"code": "waiting_for_person"}
                        self.first_status = False
                    elif name != "status":
                        fields = stub_fields
                    return reply(fields, "code" in fields, identity if self.era == gate["MODERN"] else None)

            def run(command, **_kwargs):
                commands.append(command)
                if command[0] == "fixture-driver":
                    return CompletedProcess(command, 0, stdout=b"{}")
                if "--entitlements" in command:
                    output = b"[Dict]\n\t[Key] com.apple.security.app-sandbox\n\t[Value]\n\t\t[Bool] true\n"
                    if entitlement_output == "xml" or (entitlement_output == "default" and "--xml" in command):
                        output = plistlib.dumps({"com.apple.security.app-sandbox": True}, fmt=plistlib.FMT_XML)
                    return CompletedProcess(command, 0, stdout=output)
                return CompletedProcess(command, 0, stderr=b"Authority=Developer ID Application: Fixture\n")

            schema = {"type": "object", "properties": {}}
            cases = {tool: [({"tool": tool, "schema": schema}, {"name": "fixture", "pictures": 0})]
                     for tool in (tools if complete else ("status",))}
            stdout, stderr = StringIO(), StringIO()
            with patch.dict(gate["main"].__globals__, ROOT=root, Bridge=FixtureBridge,
                            cases_for_stage=lambda *_: cases), patch("sys.argv", argv), \
                    patch("subprocess.run", side_effect=run), \
                    patch("subprocess.check_output", return_value="fixture-head\n"), \
                    patch("platform.platform", return_value="fixture-system"), \
                    redirect_stdout(stdout), redirect_stderr(stderr):
                try:
                    status = gate["main"]()
                except SystemExit as error:
                    status = error.code
            receipt = evidence / "run.json"
            return (status, stdout.getvalue(), stderr.getvalue(),
                    json.loads(receipt.read_text()) if receipt.exists() else {}, requests, commands)

    def test_requests_xml_entitlements_after_strict_signature_check(self):
        status, _, error, _, _, commands = self.run_signed_gate()
        self.assertIn("a shipped tool has no G6 cases", error)
        self.assertEqual(status, 1)
        self.assertEqual(commands[0][:-1], ["codesign", "--verify", "--deep", "--strict"])
        self.assertEqual(commands[1][:-1], ["codesign", "-dv", "--verbose=4"])
        self.assertEqual(commands[2][:-1], ["codesign", "-d", "--entitlements", "-", "--xml"])

    def test_a_schema_reference_is_not_taken_for_a_path(self):
        scan = gate["scan_result"]
        for reference in ("#/properties/reference", "#/$defs/point",
                          "#/properties/geometry/properties/quad/anyOf/0/properties/top_left"):
            scan({"$ref": reference}, [])
            with self.subTest(reference=reference), self.assertRaises(gate["GateFailure"]):
                scan({"name": f" {reference[1:]}"}, [])
        for path in ("/Users/someone/roll", "#/Users/someone/roll", "#/properties/a.b/../roll", "file:///roll"):
            with self.subTest(path=path), self.assertRaises(gate["GateFailure"]):
                scan({"$ref": path}, [])

    def test_refuses_human_readable_entitlements_with_clear_error(self):
        status, _, error, _, requests, _ = self.run_signed_gate(entitlement_output="human")
        self.assertEqual(status, 1)
        self.assertIn("codesign did not return XML entitlements", error)
        self.assertEqual(requests, [])

    def test_names_live_stubs_in_partial_output_and_evidence(self):
        status, output, error, receipt, requests, _ = self.run_signed_gate(allow_unbuilt=True)
        self.assertEqual(status, 0, error)
        self.assertEqual(output.splitlines()[-1], "PARTIAL g6 (unbuilt tools: adjust_frames, view_frame)")
        self.assertIs(receipt["partial"], True)
        self.assertEqual(receipt["unbuilt_tools"], ["adjust_frames", "view_frame"])
        for era in (gate["LEGACY"], gate["MODERN"]):
            self.assertIn((era, "view_frame"), requests)
            self.assertIn((era, "adjust_frames"), requests)

    def test_rejects_a_tool_without_cases_that_returns_a_result(self):
        status, _, error, _, requests, _ = self.run_signed_gate(allow_unbuilt=True, stub_fields={})
        self.assertEqual(status, 1)
        self.assertIn("view_frame has no G6 cases and returned a result", error)
        self.assertIn((gate["LEGACY"], "view_frame"), requests)

    def test_only_full_output_matches_full_pass_patterns(self):
        partial_status, partial, partial_error, _, _, _ = self.run_signed_gate(allow_unbuilt=True)
        full_status, full, full_error, _, _, _ = self.run_signed_gate(complete=True, stub_fields={})
        self.assertEqual(partial_status, 0, partial_error)
        self.assertEqual(full_status, 0, full_error)
        for pattern in ("^PASS g6$", "PASS g6"):
            with self.subTest(pattern=pattern):
                self.assertIsNone(re.search(pattern, partial, re.MULTILINE))
                self.assertIsNotNone(re.search(pattern, full, re.MULTILINE))

    def test_unbuilt_reply_requires_only_code_and_next(self):
        for fields in [dict(STUB, job_id="11111111-2222-4333-8444-555555555555"),
                       {"code": "not_built"}]:
            with self.subTest(fields=fields):
                status, _, error, _, _, _ = self.run_signed_gate(allow_unbuilt=True, stub_fields=fields)
                self.assertEqual(status, 1)
                self.assertIn("invalid not_built stub fields", error)

    def test_shared_tool_reply_does_not_recognize_not_built(self):
        for era in (gate["LEGACY"], gate["MODERN"]):
            identity = {"name": "Argent", "version": "1"} if era == gate["MODERN"] else None
            with self.subTest(era=era), self.assertRaisesRegex(gate["GateFailure"], "tool error has unknown code"):
                gate["tool_reply"](reply(STUB, True, identity), era)

    def test_default_still_rejects_a_stage_with_missing_cases(self):
        status, _, error, receipt, requests, _ = self.run_signed_gate(entitlement_output="xml")
        self.assertEqual(status, 1)
        self.assertIn("a shipped tool has no G6 cases", error)
        self.assertNotIn("partial", receipt)
        self.assertEqual(requests, [(gate["LEGACY"], "tools/list")])

    def test_rejects_bad_result_types(self):
        error = {"code": "not_allowed", "message": "Permission needed", "next": "Ask the person"}
        self.assertEqual(gate["tool_reply"](reply(error, True), gate["LEGACY"])[2], "not_allowed")
        for fields, flag in [(error, "true"), (dict(error, message={"detail": "raw error"}), True)]:
            with self.subTest(fields=fields, flag=flag), self.assertRaises(gate["GateFailure"]):
                gate["tool_reply"](reply(fields, flag), gate["LEGACY"])

    def test_modern_reply_requires_server_identity(self):
        identity = {"name": "Argent", "version": "1"}
        self.assertIsNone(gate["tool_reply"](reply({}, identity=identity), gate["MODERN"])[2])
        for malformed in [{}, {"name": "Argent"}, {"name": "Argent", "version": 1}]:
            with self.subTest(identity=malformed), self.assertRaises(gate["GateFailure"]):
                gate["tool_reply"](reply({}, identity=malformed), gate["MODERN"])

    def test_accepts_fixed_internal_error(self):
        fields = {"code": "internal_error", "next": "Tell the person Argent encountered a fault."}
        self.assertEqual(gate["tool_reply"](reply(fields, True), gate["LEGACY"]), (fields, [], "internal_error"))
        for malformed in [
            {"code": "internal_error"},
            dict(fields, next=""),
            dict(fields, detail="unexpected fault detail"),
            dict(fields, reason="unexpected fault detail"),
        ]:
            with self.subTest(fields=malformed), self.assertRaises(gate["GateFailure"]):
                gate["tool_reply"](reply(malformed, True), gate["LEGACY"])

    def test_picture_result_uses_text_without_a_structured_copy(self):
        fields = {"name": "Example frame"}
        image = {"type": "image", "mimeType": "image/jpeg", "data": "/9j/2Q=="}
        for era in (gate["LEGACY"], gate["MODERN"]):
            with self.subTest(era=era):
                identity = {"name": "Argent", "version": "1"} if era == gate["MODERN"] else None
                message = reply(fields, identity=identity)
                result = message["result"]
                result["content"].insert(0, image)
                with self.assertRaises(gate["GateFailure"]):
                    gate["tool_reply"](message, era)
                result["structuredContent"] = None
                with self.assertRaises(gate["GateFailure"]):
                    gate["tool_reply"](message, era)
                del result["structuredContent"]
                self.assertEqual(gate["tool_reply"](message, era), (fields, [image], None))
                result["content"][-1]["text"] = "[]"
                with self.assertRaises(gate["GateFailure"]):
                    gate["tool_reply"](message, era)

    def test_nonpicture_result_requires_both_matching_copies(self):
        fields = {"count": 1}
        for era in (gate["LEGACY"], gate["MODERN"]):
            with self.subTest(era=era):
                identity = {"name": "Argent", "version": "1"} if era == gate["MODERN"] else None
                message = reply(fields, identity=identity)
                result = message["result"]
                self.assertEqual(gate["tool_reply"](message, era), (fields, [], None))
                result["structuredContent"] = {"count": True}
                with self.assertRaises(gate["GateFailure"]):
                    gate["tool_reply"](message, era)
                del result["structuredContent"]
                with self.assertRaises(gate["GateFailure"]):
                    gate["tool_reply"](message, era)

    def test_cases_skip_below_and_above_their_stage_span(self):
        with TemporaryDirectory() as folder:
            first = Path(folder) / "status.json"
            first.write_text(json.dumps({"tool": "status", "cases": [
                {"name": "default"},
                {"name": "stage_one_only", "max_stage": 1},
                {"name": "through_stage_two", "max_stage": 2},
            ]}))
            second = Path(folder) / "status_stage_three.json"
            second.write_text(json.dumps({"tool": "status", "cases": [
                {"name": "stage_three", "stage": 3},
            ]}))

            third = Path(folder) / "list_frames.json"
            third.write_text(json.dumps({"tool": "list_frames", "cases": [{"name": "default"}]}))
            paths = [first, second, third]
            with redirect_stdout(StringIO()) as lower:
                stage_one = gate["cases_for_stage"](paths, 1)
            self.assertNotIn("list_frames", stage_one)
            self.assertIn("SKIP list_frames/default at stage 1", lower.getvalue())

            receipts = StringIO()
            with redirect_stdout(receipts):
                stage_two = gate["cases_for_stage"](paths, 2)
            self.assertEqual([case["name"] for _, case in stage_two["status"]], ["default", "through_stage_two"])
            self.assertEqual([case["name"] for _, case in stage_two["list_frames"]], ["default"])
            self.assertIn("SKIP status/stage_one_only at stage 2", receipts.getvalue())
            self.assertIn("SKIP status/stage_three at stage 2", receipts.getvalue())

            with redirect_stdout(StringIO()):
                stage_three = gate["cases_for_stage"](paths, 3)["status"]
            self.assertEqual([case["name"] for _, case in stage_three], ["default", "stage_three"])

    def test_limit_requires_a_named_field_and_positive_integer_on_too_large(self):
        fields = {"code": "too_large", "field": "arguments.frames", "limit": 32}
        self.assertEqual(gate["tool_reply"](reply(fields, True), gate["LEGACY"])[2], "too_large")
        self.assertEqual(gate["tool_reply"](reply({"code": "too_large"}, True), gate["LEGACY"])[2], "too_large")
        for malformed in [
            dict(fields, code="out_of_range"),
            {"code": "too_large", "limit": 32},
            dict(fields, field=" "),
            *(dict(fields, limit=value) for value in (0, -1, 1.5, True, "32")),
        ]:
            with self.subTest(fields=malformed), self.assertRaises(gate["GateFailure"]):
                gate["tool_reply"](reply(malformed, True), gate["LEGACY"])

    def test_range_error_bounds_are_finite_ordered_and_specific_to_the_code(self):
        fields = {"code": "out_of_range", "field": "arguments.light.contrast", "minimum": -100, "maximum": 100}
        self.assertEqual(gate["tool_reply"](reply(fields, True), gate["LEGACY"]), (fields, [], "out_of_range"))
        for malformed in [
            dict(fields, code="invalid_arguments"),
            dict(fields, maximum=True),
            dict(fields, minimum=101),
            dict(fields, maximum=float("inf")),
        ]:
            with self.subTest(fields=malformed), self.assertRaises(gate["GateFailure"]):
                gate["check_tool_error"](malformed)

    def test_error_case_schema_requires_the_declared_bounds(self):
        suite = json.loads(Path(__file__).with_name("adjust_frames.json").read_text())
        case = next(item for item in suite["cases"] if item["name"] == "contrast_out_of_range")
        fields = {"code": "out_of_range", "field": "arguments.light.contrast", "minimum": -100, "maximum": 100,
                  "next": "Use a value within the range in the tool's input schema."}
        gate["check_case_error"](fields, suite, case)
        for malformed in [dict(fields, maximum=101), {key: value for key, value in fields.items() if key != "minimum"}]:
            with self.subTest(fields=malformed), self.assertRaises(gate["GateFailure"]):
                gate["check_case_error"](malformed, suite, case)

    def test_tool_preparation_requests_live_arguments_through_the_bridge(self):
        with TemporaryDirectory() as folder:
            cases = Path(folder)
            (cases / "throwaway.py").write_text(
                "import json\n"
                "status, code = call_tool('status')\n"
                "assert code is None\n"
                "reference = status['open_frame']['reference']\n"
                "frame, code = call_tool('get_frame', {'reference': reference})\n"
                "assert code is None and case_name == 'seeded_mask'\n"
                "print(json.dumps({'reference': reference, 'mask_id': frame['masks'][0]['id']}))\n"
            )
            requests = []
            reference = {"opening_id": "live-opening", "frame_id": "live-frame", "revision": "live-revision"}

            def call_tool(name, arguments=None):
                requests.append((name, arguments))
                if name == "status":
                    return {"open_frame": {"reference": reference}}, None
                return {"masks": [{"id": "seeded-mask"}]}, None

            case = {"name": "seeded_mask", "arguments": {"reference": "stale"}}
            result = gate["prepare_case"](None, cases, "throwaway", case, call_tool)
            self.assertEqual(requests, [("status", None), ("get_frame", {"reference": reference})])
            self.assertEqual(result, {"reference": reference, "mask_id": "seeded-mask"})

    def test_adjust_frames_edits_case_sends_a_crop_for_each_live_frame(self):
        folder = Path(__file__).parent
        suite = json.loads((folder / "adjust_frames.json").read_text())
        case = next(item for item in suite["cases"] if item["name"] == "crop_each_frame")
        references = [{"opening_id": str(UUID(int=1)), "frame_id": str(UUID(int=index)), "revision": "a" * 64} for index in (2, 3)]

        looked = []

        def call_tool(name, arguments=None):
            self.assertEqual(arguments, {"page_size": 2})
            looked.append(name)
            # An unread frame has no revision yet.
            read = "view_roll" in looked
            return {"frames": [{"reference": dict(reference, revision=reference["revision"] if read else None)}
                               for reference in references]}, None

        arguments = gate["prepare_case"](None, folder, "adjust_frames", case, call_tool)
        self.assertEqual(looked, ["view_roll", "list_frames"])
        self.assertEqual([edit["reference"] for edit in arguments["edits"]], references)
        self.assertEqual(len({json.dumps(edit["geometry"]) for edit in arguments["edits"]}), 2)
        with self.assertRaisesRegex(gate["GateFailure"], "missing preparation script"):
            gate["prepare_case"](None, folder, "adjust_frames", dict(case, prepare="absent.py"), call_tool)

        fields = {"step_id": str(UUID(int=4)), "outcomes": [
            {"reference": reference, "outcome": "applied", "save": "saved", "published": True} for reference in references]}
        gate["check_case_success"](fields, suite, case)
        skipped = {"reference": references[0], "outcome": "skipped", "code": "edit_changed", "next": "Read the frame again."}
        for malformed in [dict(fields, outcomes=fields["outcomes"][:1]), dict(fields, outcomes=[skipped, fields["outcomes"][1]])]:
            with self.subTest(fields=malformed), self.assertRaises(gate["GateFailure"]):
                gate["check_case_success"](malformed, suite, case)

    def test_adjust_frames_closed_case_names_a_frame_that_is_not_open(self):
        folder = Path(__file__).parent
        suite = json.loads((folder / "adjust_frames.json").read_text())
        case = next(item for item in suite["cases"] if item["name"] == "set_contrast_on_a_frame_that_is_not_open")
        references = [{"opening_id": str(UUID(int=1)), "frame_id": str(UUID(int=index)), "revision": "a" * 64} for index in (2, 3)]
        unread = dict(references[0], revision=None)
        for opened, first, expected in [(references[0], references[0], references[1]), (references[1], references[0], references[0]),
                                        (None, references[0], references[0]), (None, unread, references[1])]:
            replies = {"view_roll": {}, "status": {"open_frame": opened and {"reference": opened}},
                       "list_frames": {"frames": [{"reference": reference} for reference in (first, references[1])]}}
            with self.subTest(opened=opened, first=first):
                arguments = gate["prepare_case"](None, folder, "adjust_frames", case, lambda name, _=None: (replies[name], None))
                self.assertEqual(arguments["reference"], expected)

    def test_adjust_frames_edits_cases_name_the_entry_refused(self):
        suite = json.loads(Path(__file__).with_name("adjust_frames.json").read_text())
        cases = {item["name"]: item for item in suite["cases"]}
        refused = {
            "edit_value_out_of_range": {"code": "out_of_range", "field": "arguments.edits[1].geometry.crop_to.center.x",
                                        "minimum": 0, "maximum": 1, "next": "Use a value within the range in the tool's input schema."},
            "edit_group_given_twice": {"code": "invalid_arguments", "field": "arguments.edits[1].light",
                                       "next": "Give this group beside edits for every frame, or in each entry that needs it."},
        }
        for name, fields in refused.items():
            with self.subTest(case=name):
                gate["check_case_error"](fields, suite, cases[name])
                with self.assertRaises(gate["GateFailure"]):
                    gate["check_case_error"](dict(fields, field=fields["field"].replace("edits[1].", "")), suite, cases[name])

    def test_progress_requires_a_token_and_finite_numbers(self):
        def receive_progress(params):
            bridge = gate["Bridge"].__new__(gate["Bridge"])
            notifications = iter([{"jsonrpc": "2.0", "method": "notifications/progress", "params": params}, reply({})])
            bridge.receive = lambda _: next(notifications)
            return bridge.reply(1)

        self.assertEqual(receive_progress({"progressToken": "fixture", "progress": 1}), reply({}))
        for params in [
            {"progress": 1},
            {"progressToken": {}, "progress": 1},
            {"progressToken": "fixture", "progress": 1, "total": True},
            {"progressToken": "fixture", "progress": float("inf")},
        ]:
            with self.subTest(params=params), self.assertRaises(gate["GateFailure"]):
                receive_progress(params)

    def test_rejects_unseeded_absolute_paths_in_labels(self):
        gate["scan_result"]({"stock_name": "Before/after"}, [])
        url = "https://example.invalid/stock:/comparison"
        gate["scan_result"]({"stock_name": url}, [])
        for label in [
            "/Applications/ArgentFixture/Stock.output",
            "source:/Users/example/roll.raw",
            f"{url} source:/Users/example/roll.raw",
            f"{url}?source=file:///Users/example/roll.raw",
        ]:
            with self.subTest(label=label), self.assertRaises(gate["GateFailure"]):
                gate["scan_result"]({"stock_name": label}, [])

    def test_a_schema_reference_is_not_a_path(self):
        gate["scan_result"]({"inputSchema": {"properties": {"amount": {"$ref": "#/properties/amount"}}}}, [])
        for value in ("/Users/fixture/roll", "#/Users/fixture/roll", "#/properties/amount /Users/fixture"):
            with self.subTest(value=value), self.assertRaises(gate["GateFailure"]):
                gate["scan_result"]({"$ref": value}, [])
        with self.assertRaises(gate["GateFailure"]):
            gate["scan_result"]({"name": "#/properties/amount"}, [])

    def test_image_base64_is_checked_separately_from_text_paths(self):
        message = reply({"stock_name": "Before/after"})
        content = message["result"]["content"]
        content.insert(0, {"type": "image", "mimeType": "image/jpeg", "data": "/9j/2Q=="})
        gate["scan_wire_reply"](message, [])
        content[-1]["text"] = "/Applications/ArgentFixture/Stock.output"
        with self.assertRaises(gate["GateFailure"]):
            gate["scan_wire_reply"](message, [])

    def test_range_error_can_report_the_only_bound_declared_in_an_input_schema(self):
        for key, value in (("minimum", -0.5), ("maximum", 0)):
            with self.subTest(bound=key):
                fields = {"code": "out_of_range", "field": "arguments.exposure", key: value}
                self.assertEqual(gate["check_tool_error"](fields), "out_of_range")
                for invalid in (True, "0", float("nan"), float("inf"), float("-inf")):
                    with self.subTest(value=invalid), self.assertRaisesRegex(gate["GateFailure"], "invalid tool error bounds"):
                        gate["check_tool_error"](dict(fields, **{key: invalid}))

    def test_case_error_schema_can_require_both_bounds(self):
        suite = {"definitions": {"range_error": {"type": "object", "properties": {
            "code": {"enum": ["out_of_range"]},
            "field": {"enum": ["arguments.long_side_px"]},
            "minimum": {"enum": [1]},
            "maximum": {"enum": [1536]},
            "next": {"type": "string"},
        }}}}
        case = {"error_schema": {"$ref": "range_error"}}
        fields = {"code": "out_of_range", "field": "arguments.long_side_px", "minimum": 1, "maximum": 1536,
                  "next": "Use a value within the range in the tool's input schema."}
        gate["check_case_error"](fields, suite, case)
        for missing in ("minimum", "maximum"):
            single_bound = {key: value for key, value in fields.items() if key != missing}
            with self.subTest(missing=missing), self.assertRaisesRegex(gate["GateFailure"], "wrong fields"):
                gate["check_case_error"](single_bound, suite, case)
        with self.assertRaises(gate["GateFailure"]):
            gate["check_case_error"](dict(fields, maximum=1537), suite, case)


    def test_array_counts_accept_both_bounds(self):
        schema = {"type": "array", "minItems": 2, "maxItems": 4, "items": {"type": "integer"}}
        for count in (2, 4):
            with self.subTest(count=count):
                gate["check_schema"]([0] * count, schema, {})

    def test_array_counts_reject_values_outside_either_bound(self):
        schema = {"type": "array", "minItems": 2, "maxItems": 4, "items": {"type": "integer"}}
        for count in (1, 5):
            with self.subTest(count=count), self.assertRaises(gate["GateFailure"]):
                gate["check_schema"]([0] * count, schema, {})


if __name__ == "__main__":
    unittest.main()
