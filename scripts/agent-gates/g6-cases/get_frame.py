import json
from pathlib import Path


if case_name == "frame_reference":
    page, error = call_tool("list_frames", {"page_size": 1})
    if error is not None or not page["frames"]:
        raise RuntimeError("get_frame requires a frame in the granted fixture")
    arguments = {"reference": page["frames"][0]["reference"]}
else:
    suite = json.loads(Path(__file__).with_name("get-frame.json").read_text())
    arguments = next(case["arguments"] for case in suite["cases"] if case["name"] == case_name)
print(json.dumps(arguments))
