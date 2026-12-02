"""Call a tool in a signed Argent lane through a real CLI and a loopback stand-in."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import threading

from model_endpoint import Endpoint

HERE = Path(__file__).resolve().parent
MODERN = "2026-07-28"
LEGACY = "2025-06-18"


def command(host, cli, entry, output, url, tool):
    env = {key: os.environ[key] for key in ("PATH", "LANG", "SHELL", "USER", "LOGNAME", "__CF_USER_TEXT_ENCODING")
           if key in os.environ}
    env.update(TMPDIR=str(output / "tmp"), NO_PROXY="127.0.0.1")
    prompt = f"Call the Argent MCP tool named {tool} once for this fixture."
    if host == "claude":
        env.update(CLAUDE_CONFIG_DIR=str(output / "claude-state"), ANTHROPIC_BASE_URL=url,
                   ANTHROPIC_API_KEY="sk-ant-argent-fixture", DISABLE_AUTOUPDATER="1",
                   DISABLE_NONESSENTIAL_TRAFFIC="1")
        return [cli, "-p", "--bare", "--strict-mcp-config", "--mcp-config",
                json.dumps({"mcpServers": {"argent": {"command": entry[0], "args": entry[1:]}}}),
                "--tools", "", "--allowedTools", "mcp__argent__" + tool, "--no-session-persistence",
                "--model", "sonnet", "--output-format", "stream-json", "--verbose", "--max-turns", "4", prompt], env

    env["ARGENT_STANDIN_DUMMY_KEY"] = "argent-fixture"
    settings = {
        "model_provider": '"argent_fixture"',
        "model_providers.argent_fixture": (
            '{name="Argent fixture", base_url=' + json.dumps(url + "/v1") +
            ', env_key="ARGENT_STANDIN_DUMMY_KEY", wire_api="responses", supports_websockets=false}'
        ),
        "mcp_servers.argent.command": json.dumps(entry[0]),
        "mcp_servers.argent.args": json.dumps(entry[1:]),
        "log_dir": json.dumps(str(output / "codex-logs")),
        "sqlite_home": json.dumps(str(output / "codex-sqlite")),
        "check_for_update_on_startup": "false",
        "analytics.enabled": "false",
        "features.apps": "false",
        "web_search": '"disabled"',
    }
    return [cli, "exec", "--ignore-user-config", "--ignore-rules", "--ephemeral",
            "--skip-git-repo-check", "--sandbox", "read-only", "--json", "--color", "never",
            "-m", "gpt-5.4", *[part for key, value in settings.items() for part in ("-c", key + "=" + value)],
            prompt], env


def run(args):
    app = args.app.resolve(strict=True)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if not info["CFBundleIdentifier"].startswith("camera.argent.Argent."):
        raise ValueError("pass a fixture lane with its own bundle identifier")
    binary = app / "Contents/MacOS/Argent"
    cli = shutil.which(args.host)
    if not cli:
        raise ValueError(f"{args.host} is unavailable")
    output = args.evidence.resolve()
    output.mkdir(parents=True, exist_ok=False)
    for directory in ("tmp", "cwd", "codex-sqlite"):
        (output / directory).mkdir()
    trace = output / "wire.jsonl"
    entry = [sys.executable, str(HERE / "trace_bridge.py"), str(binary), str(trace)]
    payload = json.loads(args.arguments)
    if not isinstance(payload, dict):
        raise ValueError("tool arguments must be a JSON object")
    with Endpoint(args.tool, payload, args.expect) as model:
        url = f"http://127.0.0.1:{model.server_port}"
        cmd, env = command(args.host, cli, entry, output, url, args.tool)
        version = subprocess.check_output([cli, "--version"], cwd=output / "cwd", env=env, text=True).strip()
        server = threading.Thread(target=model.serve_forever, daemon=True)
        server.start()
        try:
            with (output / "stdout.jsonl").open("w") as stdout, (output / "stderr.log").open("w") as stderr:
                process = subprocess.Popen(cmd, cwd=output / "cwd", env=env, stdin=subprocess.DEVNULL,
                                           stdout=stdout, stderr=stderr, start_new_session=True)
                try:
                    exit_code = process.wait(timeout=args.timeout)
                finally:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    process.wait()
        finally:
            model.shutdown()
            server.join()
        received = model.received
        if not received:
            (output / "advertised-tools.json").write_text(json.dumps(model.advertised, indent=2) + "\n")

    messages = [json.loads(line)["message"] for line in trace.read_text().splitlines()] if trace.exists() else []
    calls = [message for message in messages if message.get("method") == "tools/call"]
    calls = [call for call in calls if call.get("params", {}).get("name") == args.tool]
    revision = None
    if calls:
        revision = calls[0]["params"].get("_meta", {}).get("io.modelcontextprotocol/protocolVersion")
        if not revision:
            initialized = next((item for item in messages if item.get("method") == "initialize"), None)
            if initialized:
                reply = next((item for item in messages if item.get("id") == initialized.get("id")
                              and "result" in item), {})
                revision = reply.get("result", {}).get("protocolVersion")
    expected_revision = MODERN if args.host == "claude" else LEGACY
    summary = {"host": version, "revision": revision, "expected_revision": expected_revision,
               "tool": args.tool, "calls": len(calls), "result_reached_standin": received, "exit": exit_code}
    (output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print(json.dumps(summary))
    return int(exit_code != 0 or revision != expected_revision or len(calls) != 1 or not received)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("host", choices=("claude", "codex"))
    parser.add_argument("app", type=Path)
    parser.add_argument("evidence", type=Path)
    parser.add_argument("--tool", default="status")
    parser.add_argument("--arguments", default="{}")
    parser.add_argument("--expect", default="waiting_for_person", help="Marker expected in the tool result.")
    parser.add_argument("--timeout", type=float, default=60)
    try:
        sys.exit(run(parser.parse_args()))
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Host stand-in failed: {error}\n")
