import json


page, error = call_tool("list_frames", {"page_size": 2})
if error or len(page["frames"]) != 2:
    raise RuntimeError("paste_adjustments needs two frames in the granted fixture")
source, target = (frame["reference"] for frame in page["frames"])
if not source.get("revision") or not target.get("revision"):
    raise RuntimeError("paste_adjustments needs two settled frame revisions")

if case_name == "copy_light":
    seeded, error = call_tool("adjust_frames", {"references": [source], "light": {"exposure": 0.5}})
    if error or seeded["outcomes"][0]["outcome"] not in {"applied", "unchanged"}:
        raise RuntimeError("could not seed Light on the paste source")
    source = seeded["outcomes"][0]["reference"]
elif case_name == "source_is_a_target":
    target = source
else:
    raise RuntimeError(f"unknown paste_adjustments case {case_name}")

print(json.dumps({"source": {"frame": source}, "references": [target], "mode": "only", "parts": ["light"]}))
