#!/bin/zsh
set -euo pipefail

if (( $# != 1 )); then
  print -u2 'usage: agent-gates.zsh g1 EVIDENCE'
  exit 64
fi

export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export MCP_DISABLE_TELEMETRY=1
mkdir -p -- "$1"
evidence=$(mktemp -d "${1:A}/g1.XXXXXXXX")
print -r -- "G1 evidence $evidence"
cd -- "${0:A:h:h:h}"
mkdir -p -- "$evidence/wire" "$evidence/inspector"
export ARGENT_G1_EVIDENCE="$evidence/wire"
export MCP_CATALOG_PATH="$evidence/inspector/catalog.json"
export MCP_INSPECTOR_OAUTH_STATE_PATH="$evidence/inspector/oauth.json"

scripts/build-slot.zsh zsh -euc '
  set -o pipefail
  swift test --filter ArgentAgentProtocolTests --xunit-output "$1/g1.xml" 2>&1 | tee "$1/unit.log"
  swift build --product argent-agent-fixture 2>&1 | tee "$1/fixture-build.log"
  swift build --show-bin-path > "$1/fixture-path.txt"
' zsh "$evidence" </dev/null
bin=$(<"$evidence/fixture-path.txt")
fixture="$bin/argent-agent-fixture"
if [[ -n ${ARGENT_G1_INSPECTOR:-} ]]; then
  inspector=( "$ARGENT_G1_INSPECTOR" )
else
  inspector=( npx --yes @modelcontextprotocol/inspector@2.17.0 )
fi

python3 -I - "$evidence" "$fixture" "${inspector[@]}" <<'PY' | tee "$evidence/report.log"
import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import xml.etree.ElementTree as ET

evidence = Path(sys.argv[1])
fixture = sys.argv[2]
inspector = sys.argv[3:]
versions = ["2026-07-28", "2025-11-25", "2025-06-18"]

report = evidence / "g1-swift-testing.xml"
if not report.exists():
    report = evidence / "g1.xml"
tests = list(ET.parse(report).iter("testcase"))
required = {
    "recordedExchanges", "cataloguesMatchTheStage", "wireIDsRetainTheirTypeAndStringBytes",
    "boundedValidationUsesLocalReferencesAndStageFields", "validationAppliesArrayStringAndCombinationRules",
    "backpressureKeepsFramesWholeAndDropsCancelledReplies", "moreCallsThanCanWaitReportAppBusy",
    "clientCapabilitiesMatchTheReleasedShapes", "fixtureExampleRepliesFitToolSchema",
    "fixtureExamplesRejectMissingOrInvalidValues", "catalogueExamplesFitTheWire",
}
names = {test.get("name", "").split("(", 1)[0].split("/")[-1] for test in tests}
assert required <= names, f"Missing test cases: {required - names}"
assert all(test.find("failure") is None and test.find("skipped") is None for test in tests)
(evidence / "executed-tests.txt").write_text("\n".join(sorted(names)) + "\n")
print(f"Swift Testing recorded {len(tests)} passing cases.")

wire = evidence / "wire"
assert (wire / "replay-output-schema.json").stat().st_size > 0
cases = Path("Tests/ArgentAgentProtocolTests/Replay")
for path in sorted(cases.glob("*.json")):
    exchange = json.loads(path.read_text())
    for era in exchange.get("eras", versions):
        assert (wire / f"{path.stem}-{era}.log").stat().st_size > 0

stage = int(os.environ.get("ARGENT_AGENT_STAGE", "1")) if os.environ.get("ARGENT_AGENT_STAGE") in {"2", "3"} else 1
for revision in versions:
    assert (wire / f"examples-stage-{stage}-{revision}.log").stat().st_size > 0
fixture_env = dict(os.environ, ARGENT_AGENT_STAGE=str(stage))
examples = subprocess.run([fixture, "--examples"], capture_output=True, timeout=10, env=fixture_env)
if examples.returncode != 0:
    raise SystemExit(examples.stderr.decode().strip() or "Fixture example check failed.")
tool_examples = json.loads(examples.stdout)
(evidence / "tool-examples.json").write_text(json.dumps(tool_examples, indent=2, sort_keys=True) + "\n")
list_snapshot = {}
for era in versions:
    for at_stage in range(1, 4):
        lines = (wire / f"catalogue-stage-{at_stage}-{era}.log").read_text().splitlines()
        result = json.loads([line[2:] for line in lines if line.startswith("< ")][-1])["result"]
        path = evidence / f"catalogue-stage-{at_stage}-{era}.json"
        path.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
        if at_stage == stage:
            list_snapshot[era] = result["tools"]
print("Recorded all replay exchanges and nine catalogue snapshots.")

request = {
    "jsonrpc": "2.0", "id": 1, "method": "server/discover",
    "params": {"_meta": {
        "io.modelcontextprotocol/protocolVersion": versions[0],
        "io.modelcontextprotocol/clientCapabilities": {},
    }},
}
wire_bytes = json.dumps(request).encode() + b"\n"
discovery = subprocess.run([fixture], input=wire_bytes, capture_output=True, timeout=10, check=True)
(evidence / "discover.ndjson").write_bytes(wire_bytes + discovery.stdout)
assert not discovery.stderr, discovery.stderr.decode()
result = json.loads(discovery.stdout)["result"]
assert result["supportedVersions"] == versions and result["capabilities"] == {"tools": {}}
assert result["ttlMs"] == 0 and result["cacheScope"] == "private" and result["resultType"] == "complete"
print("Piped discovery returned " + ", ".join(versions) + ".")

sample = subprocess.run([fixture, "--jpeg"], capture_output=True, timeout=10, check=True).stdout
assert len(sample) == 300_000 and sample[:2] == b"\xff\xd8" and sample[-2:] == b"\xff\xd9"
digest = hashlib.sha256(sample).hexdigest()
(evidence / "fixture.jpg").write_bytes(sample)

config = evidence / "inspector" / "server.json"
config.write_text(json.dumps({"mcpServers": {"argent-fixture": {
    "command": fixture, "args": [], "env": {"ARGENT_AGENT_STAGE": str(stage)},
}}}))
client_config = evidence / "inspector" / "client.json"
client_config.write_text("{}\n")
cli = [*inspector, "--cli"]
inspector_version = subprocess.check_output([*cli, "--version"], text=True, timeout=60).strip()
assert inspector_version == "2.17.0", inspector_version

def inspect(era, label, arguments):
    logfile = evidence / "inspector" / f"{era}-{label}.log"
    command = [*cli, "--config", str(config), "--server", "argent-fixture",
               "--client-config", str(client_config), "--quiet", "--protocol-era", era,
               "--format", "json", *arguments]
    run = subprocess.run(command, text=True, capture_output=True, timeout=45)
    logfile.write_text(run.stdout + ("\n[stderr]\n" + run.stderr if run.stderr else ""))
    run.check_returncode()
    return json.loads(run.stdout)["result"]

def encode_payload(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), sort_keys=True)

output_schemas = {}
for era, revision in (("modern", versions[0]), ("legacy", versions[1])):
    listing = inspect(era, "list", ["--method", "tools/list"])
    assert listing["tools"] == list_snapshot[revision], f"{era} catalogue differs from the wire replay"
    for entry in listing["tools"]:
        tool = entry["name"]
        example = tool_examples[tool]
        arguments = encode_payload(example["arguments"])
        result = inspect(era, tool, ["--method", "tools/call", "--tool-name", tool, "--tool-args-json", arguments])
        assert result.get("isError") is False, (era, tool, result)
        blocks = result["content"]
        assert blocks and blocks[-1]["type"] == "text", (era, tool, "missing final text block")
        assert all(block["type"] == "image" for block in blocks[:-1]), (era, tool, "unexpected content block")
        fields = json.loads(blocks[-1]["text"])
        assert isinstance(fields, dict), (era, tool, "text must encode an object")
        payload = encode_payload(fields)
        if len(blocks) > 1:
            assert "structuredContent" not in result, (era, tool, "image reply included structuredContent")
        else:
            assert "structuredContent" in result and encode_payload(result["structuredContent"]) == payload, (
                era, tool, "text and structuredContent differ"
            )
        assert payload == encode_payload(example["result"]), (era, tool, "fixture example result differs")
        checked = subprocess.run(
            [fixture, "--check-output", tool],
            input=payload.encode(),
            capture_output=True, timeout=10, env=fixture_env,
        )
        assert checked.returncode == 0, (era, tool, checked.stderr.decode())
        output_schema = json.loads(checked.stdout)
        assert output_schemas.setdefault(tool, output_schema) == output_schema, (era, tool)
        if tool in {"view_frame", "view_roll", "compare_frames"}:
            assert len(blocks) == 2
            assert blocks[0]["type"] == "image" and blocks[0]["mimeType"] == "image/jpeg"
            jpeg = base64.b64decode(blocks[0]["data"], validate=True)
            assert hashlib.sha256(jpeg).hexdigest() == digest, (era, tool)
            print(f"Inspector {inspector_version} {era} {tool}: 300000 JPEG bytes, SHA-256 {digest}.")
        else:
            assert len(blocks) == 1
            print(f"Inspector {inspector_version} {era} {tool}: text matches structured content.")
(evidence / "tool-output-schemas.json").write_text(json.dumps(output_schemas, indent=2, sort_keys=True) + "\n")
print("Validated every successful fixture result against its declared output schema.")
PY
