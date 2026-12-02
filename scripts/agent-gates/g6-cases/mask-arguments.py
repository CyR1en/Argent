import uuid


LINEAR = {
    "kind": "linear",
    "full": {"x": 0.5, "y": 0.25},
    "zero": {"x": 0.5, "y": 0.75},
    "light": {"exposure": 0.75},
}


def prepare(tool, case, call):
    if tool == "add_mask" and case == "old_opening":
        return None

    frame = call("status", {})["open_frame"]
    if frame is None or "revision" not in frame["reference"]:
        raise ValueError("The mask case needs the fixture frame open with a verified RAW.")
    reference = frame["reference"]
    if tool == "add_mask" and case == "linear":
        return {"reference": reference, **LINEAR}

    if (tool, case) in {("update_mask", "rename"), ("delete_mask", "delete")}:
        seeded = call("add_mask", {"reference": reference, **LINEAR})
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
