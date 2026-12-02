from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import runpy
from tempfile import TemporaryDirectory
import unittest


gate = runpy.run_path(Path(__file__).with_name("wire-gates.py"))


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

    def test_image_base64_is_checked_separately_from_text_paths(self):
        message = reply({"stock_name": "Before/after"})
        content = message["result"]["content"]
        content.insert(0, {"type": "image", "mimeType": "image/jpeg", "data": "/9j/2Q=="})
        gate["scan_wire_reply"](message, [])
        content[-1]["text"] = "/Applications/ArgentFixture/Stock.output"
        with self.assertRaises(gate["GateFailure"]):
            gate["scan_wire_reply"](message, [])


if __name__ == "__main__":
    unittest.main()
