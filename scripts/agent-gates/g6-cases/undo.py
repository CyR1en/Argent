import json


if case_name == "unknown_step":
    step = "11111111-1111-4111-8111-111111111111"
else:
    page, error = call_tool("list_frames", {"page_size": 1})
    if error is not None or not page["frames"]:
        raise RuntimeError("Undo case needs the open fixture roll")
    frame = page["frames"][0]
    change, error = call_tool("set_flags", {
        "references": [frame["reference"]], "flagged": not frame["flagged"],
    })
    if error is not None or not change.get("step_id"):
        raise RuntimeError("Undo case failed to create a change")
    step = change["step_id"]
print(json.dumps({"step_id": step}))
