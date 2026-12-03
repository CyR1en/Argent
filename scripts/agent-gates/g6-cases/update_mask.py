import json
from pathlib import Path
import runpy


prepare = runpy.run_path(str(Path(__file__).with_name("mask-arguments.py")))["prepare"]
print(json.dumps(prepare("update_mask", case_name, call_tool)))
