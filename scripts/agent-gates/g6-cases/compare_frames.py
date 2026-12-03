import json
from pathlib import Path


suite = json.loads(Path(__file__).with_suffix(".json").read_text())
arguments = next(case["arguments"] for case in suite["cases"] if case["name"] == case_name)
if "reference" not in arguments:
    page, error = call_tool("list_frames", {"page_size": 3})
    if error is not None or len(page["frames"]) < 3:
        raise RuntimeError("compare_frames requires three frames in the granted fixture")
    arguments["reference"] = page["frames"][1]["reference"]
if arguments["mode"] == "stocks" and "stocks" not in arguments:
    library, error = call_tool("list_stocks")
    if error is not None or len(library["stocks"]) < 3:
        raise RuntimeError("compare_frames requires three installed stocks")
    arguments["stocks"] = [{key: stock[key] for key in ("id", "revision")} for stock in library["stocks"][:3]]
print(json.dumps(arguments))
