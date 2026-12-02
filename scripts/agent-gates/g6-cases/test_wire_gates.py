import json
from pathlib import Path
import runpy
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
