import json


page, error = call_tool("list_frames", {"page_size": 1})
if error or not page["frames"]:
    raise RuntimeError("reset_frames needs a frame in the granted fixture")
target = page["frames"][0]["reference"]
if not target.get("revision"):
    raise RuntimeError("reset_frames needs a settled frame revision")

if case_name == "reset_original":
    arguments = {"references": [target], "mode": "original"}
elif case_name == "reset_light":
    seeded, error = call_tool("adjust_frames", {"references": [target], "light": {"exposure": 0.75}})
    if error or seeded["outcomes"][0]["outcome"] not in {"applied", "unchanged"}:
        raise RuntimeError("could not seed Light on the reset target")
    arguments = {"references": [seeded["outcomes"][0]["reference"]], "mode": "part", "part": "light"}
else:
    raise RuntimeError(f"unknown reset_frames case {case_name}")

print(json.dumps(arguments))
