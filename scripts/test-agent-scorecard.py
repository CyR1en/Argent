import base64
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parent
SCORECARD = SCRIPTS / "agent-scorecard.py"
GATES = SCRIPTS / "agent-gates.zsh"


def capture(*command):
    return subprocess.run(command, text=True, capture_output=True, timeout=10)


def wire_bytes(message):
    return len(json.dumps(message, ensure_ascii=False, separators=(",", ":")).encode("utf-8"))


class ScorecardTests(unittest.TestCase):
    def test_owner_decline_passes_with_a_note_that_no_file_was_written(self):
        template = capture(SCORECARD, "owner-template", "--stage", "3")
        template.check_returncode()
        owner = json.loads(template.stdout)
        develop = owner["tasks"]["develop-selected-frames"]
        self.assertIn("decline", develop.get("passes_when", ""))
        self.assertIn("no file was written", develop["passes_when"])

        owner["signed_by"] = "Synthetic owner"
        for case in owner["cases"].values():
            case.update(status="pass", evidence="Synthetic observation")
        for task in owner["tasks"].values():
            task.update(status="pass", note="Synthetic observation", calls=1, replies=1,
                        pictures=0, picture_bytes=0, request_bytes=1, reply_bytes=1, seconds=1)
        develop["note"] = "I declined. The job reported declined and no file was written."
        owner["cases"]["decline-develop-without-writing"]["evidence"] = develop["note"]

        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "owner-scorecard.json"
            path.write_text(json.dumps(owner), encoding="utf-8")
            result = capture(GATES, "g8", directory, "--stage", "3")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("owner scorecard: pass, stage 3", result.stdout)

            develop["note"] = ""
            path.write_text(json.dumps(owner), encoding="utf-8")
            result = capture(GATES, "g8", directory, "--stage", "3")
            self.assertEqual(result.returncode, 1)
            self.assertIn("develop-selected-frames requires a passing result and owner note", result.stdout)

    def test_bad_late_reply_keeps_observed_counts_and_bytes(self):
        requests = [{"jsonrpc": "2.0", "id": index, "method": "tools/call",
                     "params": {"name": "view_frame", "arguments": {}}} for index in (1, 2)]
        image_bytes = b"\xff\xd8\xff\xd9"
        image = {"type": "image", "mimeType": "image/jpeg", "data": base64.b64encode(image_bytes).decode()}
        text = {"type": "text", "text": '{"measured":true}'}
        replies = [
            {"jsonrpc": "2.0", "id": 1, "result": {"content": [image, text]}},
            {"jsonrpc": "2.0", "id": 2, "result": {"content": [text], "structuredContent": {"measured": False}}},
        ]
        events = [dict(direction=direction, message=message)
                  for request, reply in zip(requests, replies)
                  for direction, message in (("request", request), ("reply", reply))]
        driver = """
import json, sys
from pathlib import Path
task = json.load(sys.stdin)
Path(task['trace']).write_text(''.join(json.dumps(event) + '\\n' for event in json.loads(sys.argv[1])))
print(json.dumps(dict(status='pass', note='Synthetic task verdict.')))
"""
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "scorecard.json"
            result = capture(SCORECARD, "run", "--stage", "1", "--task", "lift-midtones", "--output", path,
                             "--driver", sys.executable, "-c", driver, json.dumps(events))
            row = json.loads(path.read_text())["tasks"]["lift-midtones"]
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(row["status"], "fail")
        self.assertIn("structuredContent must match the JSON text", row["note"])
        expected = dict(calls=2, replies=2, pictures=1, picture_bytes=len(image_bytes),
                        request_bytes=sum(map(wire_bytes, requests)), reply_bytes=sum(map(wire_bytes, replies)))
        self.assertEqual({name: row[name] for name in expected}, expected)
        self.assertEqual(result.stdout.splitlines()[-1].split(), [
            "lift-midtones", "2", "2", "1", str(expected["request_bytes"]), str(expected["reply_bytes"]), "fail",
        ])


if __name__ == "__main__":
    unittest.main()
