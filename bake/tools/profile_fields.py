"""Replace one top-level JSON field while preserving the digitized source tables verbatim."""
import json
from pathlib import Path
import re


def formatted(value):
    numeric_array = r"\[(?:\s*(?:null|-?[0-9.eE+-]+)\s*,?)+\]"
    text = json.dumps(value, indent=2, ensure_ascii=False, allow_nan=False)
    return re.sub(numeric_array, lambda m: json.dumps(json.loads(m[0])), text)


def write_field(path: Path, key: str, value):
    text = path.read_text()
    marker = '\n  ' + json.dumps(key) + ': '
    payload = formatted(value).replace("\n", "\n  ")
    if marker in text:
        start = text.index(marker) + len(marker)
        _, length = json.JSONDecoder().raw_decode(text[start:])
        text = text[:start] + payload + text[start+length:]
    else:
        text = text.rstrip()[:-1].rstrip() + ',' + marker + payload + '\n}\n'
    path.write_text(text)
