import json
from uuid import UUID


if case_name == "above_limit":
    opening = str(UUID(int=1))
    references = [
        {"opening_id": opening, "frame_id": str(UUID(int=index + 2)), "revision": "a" * 64}
        for index in range(49)
    ]
    flagged = True
else:
    page, error = call_tool("list_frames", {"page_size": 1})
    if error is not None or not page["frames"]:
        raise RuntimeError("Flag case needs the open fixture roll")
    frame = page["frames"][0]
    flagged = case_name == "set"
    if frame["flagged"] == flagged:
        raise RuntimeError("Flag case expected to change the fixture flag")
    references = [frame["reference"]]
print(json.dumps({"references": references, "flagged": flagged}))
