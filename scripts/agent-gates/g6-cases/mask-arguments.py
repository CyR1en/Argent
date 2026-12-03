import json
from pathlib import Path
import uuid


LINEAR = {
    "kind": "linear",
    "full": {"x": 0.5, "y": 0.25},
    "zero": {"x": 0.5, "y": 0.75},
    "light": {"exposure": 0.75},
}


def prepare(tool, case, call):
    if tool == "add_mask" and case == "old_opening":
        suite = json.loads(Path(__file__).with_name("add-mask.json").read_text())
        return next(item["arguments"] for item in suite["cases"] if item["name"] == case)

    response, error = call("status", {})
    if error is not None:
        raise ValueError(f"The granted fixture did not return status ({error}).")
    frame = response["open_frame"]
    if frame is None or "revision" not in frame["reference"]:
        raise ValueError("The mask case needs the fixture frame open with a verified RAW.")
    reference = frame["reference"]
    if tool == "add_mask" and case == "linear":
        return {"reference": reference, **LINEAR}

    if (tool, case) in {("update_mask", "rename"), ("delete_mask", "delete")}:
        seeded, error = call("add_mask", {"reference": reference, **LINEAR})
        if error is not None:
            raise ValueError(f"The fixture could not seed a mask ({error}).")
        arguments = {"reference": seeded["reference"], "mask_id": seeded["mask_id"]}
        if tool == "update_mask":
            arguments["name"] = "Foreground"
        return arguments

    if tool in {"update_mask", "delete_mask"} and case == "unknown_mask":
        arguments = {"reference": reference, "mask_id": str(uuid.uuid4())}
        if tool == "update_mask":
            arguments["name"] = "Foreground"
        return arguments

    raise ValueError(f"Unknown mask fixture case {tool}/{case}")
