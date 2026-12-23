import json


# A frame has no revision until Argent has read its file, which looking at it does.
_, error = call_tool("view_roll", {"page_size": 2})
if error:
    raise RuntimeError("adjust_frames needs the fixture's contact sheet")
page, error = call_tool("list_frames", {"page_size": 2})
if error or len(page["frames"]) != 2:
    raise RuntimeError("adjust_frames needs two frames in the granted fixture")
references = [frame["reference"] for frame in page["frames"]]
if not all(reference.get("revision") for reference in references):
    raise RuntimeError("adjust_frames needs two settled frame revisions")

print(json.dumps({
    "light_offset": {"contrast": 3},
    "edits": [
        {"reference": reference, "geometry": {"crop_to": {"aspect": "1:1", "center": {"x": x, "y": 0.5}}}}
        for reference, x in zip(references, (0.35, 0.65))
    ],
}))
