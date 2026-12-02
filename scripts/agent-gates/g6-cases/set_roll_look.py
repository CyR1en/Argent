import json
from pathlib import Path


if __name__ == "__main__":
    suite = json.loads(Path(__file__).with_suffix(".json").read_text())
    case = next(case for case in suite["cases"] if case["name"] == case_name)
    status, error = call_tool("status")
    if error is not None or status["busy"] is not None:
        raise RuntimeError("The fixture roll must be open and ready")
    roll = status["roll"]
    arguments = {"opening_id": roll["opening_id"], "revision": roll["look"]["revision"]}
    arguments.update(case.get("arguments", {}))
    if case_name == "missing_stock":
        arguments["stock"] = {"id": "g6-missing-stock-fixture", "revision": "a" * 64}
    print(json.dumps(arguments))
