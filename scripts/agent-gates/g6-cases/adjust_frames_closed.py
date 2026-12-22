import json


# A frame has no revision until Argent has read its file, which looking at it does.
_, error = call_tool("view_roll", {"page_size": 2})
if error:
    raise RuntimeError("adjust_frames needs the fixture's contact sheet")
status, error = call_tool("status")
if error:
    raise RuntimeError("adjust_frames needs the granted fixture's status")
page, error = call_tool("list_frames", {"page_size": 2})
opened = (status.get("open_frame") or {}).get("reference", {}).get("frame_id")
references = [] if error else [frame["reference"] for frame in page["frames"]]
closed = [reference for reference in references if reference["frame_id"] != opened and reference.get("revision")]
if not closed:
    raise RuntimeError("adjust_frames needs a settled frame that is not open")

print(json.dumps({"reference": closed[0], "light": {"contrast": 5}}))
