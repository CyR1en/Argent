import json
from pathlib import Path


if case_name == "none_flagged":
    page, error = call_tool("list_frames", {"only": "flagged"})
    if error is not None or page != {"frames": [], "next_cursor": None}:
        raise RuntimeError("The empty sheet needs a fixture roll with no flagged frame")
suite = json.loads(Path(__file__).with_name("view_roll.json").read_text())
print(json.dumps(next(case["arguments"] for case in suite["cases"] if case["name"] == case_name)))
