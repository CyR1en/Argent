"""Check the signed app and run MCP from its bundled executable."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import pwd
import select
import subprocess
import time

META = {
    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities": {},
}
VERSIONS = ["2026-07-28", "2025-11-25", "2025-06-18"]
TOOLS = ["status", "view_frame", "adjust_frames", "list_frames", "get_frame", "view_roll", "compare_frames",
         "review_frames", "list_stocks", "list_presets", "set_roll_look", "paste_adjustments", "reset_frames",
         "set_flags", "undo", "add_mask", "update_mask", "delete_mask", "develop", "develop_status"]
ENTITLEMENTS = Path(__file__).resolve().parents[3] / "App/Argent.entitlements"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def request(process, ident, method, timeout=5, **params):
    line = {"jsonrpc": "2.0", "id": ident, "method": method, "params": dict(params, _meta=META)}
    process.stdin.write(json.dumps(line).encode() + b"\n")
    process.stdin.flush()
    deadline = time.monotonic() + timeout
    data = bytearray()
    while b"\n" not in data:
        ready, _, _ = select.select([process.stdout], [], [], max(0, deadline - time.monotonic()))
        require(ready, f"{method} timed out")
        chunk = os.read(process.stdout.fileno(), 8192)
        require(chunk, f"bridge ended before answering {method}")
        data += chunk
        require(len(data) <= 256 * 1024, f"{method} exceeded the smoke test's reply limit")
    reply = json.loads(data)
    require(reply.get("id") == ident and "result" in reply, f"{method} did not return an MCP result")
    return reply["result"]


def gui_processes(binary):
    processes = subprocess.check_output(["/bin/ps", "-axww", "-o", "pid=", "-o", "comm="], text=True)
    return {
        pid for line in processes.splitlines()
        for pid, _, command in [line.strip().partition(" ")]
        if command.lstrip() == str(binary)
    }


def smoke(binary, fresh):
    before = gui_processes(binary)
    require(not fresh or not before, "the fresh-install check requires Argent stopped")
    environment = {key: value for key, value in os.environ.items() if key != "ARGENT_AGENT_STAGE"}
    with subprocess.Popen([binary, "--mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, cwd="/", env=environment) as process:
        try:
            # First exec of a freshly signed bundle with bundled models can pause in syspolicyd.
            discover = request(process, 1, "server/discover", timeout=30)
            require(discover.get("supportedVersions") == VERSIONS, "unexpected MCP revisions")
            require(discover.get("capabilities") == {"tools": {}}, "unexpected MCP capabilities")
            listed = request(process, 2, "tools/list")
            require([tool["name"] for tool in listed["tools"]] == TOOLS, "unexpected shipped tool list")
            if fresh:
                off = request(process, 3, "tools/call", name="status")
                require(off.get("isError") and off["structuredContent"]["code"] == "agents_off",
                        "agents are enabled on a fresh install")
            require(gui_processes(binary) <= before | {str(process.pid)}, "an MCP request started the app")
            process.stdin.close()
            process.stdin = None
            out, err = process.communicate(timeout=5)
            require(process.returncode == 0 and not out, "the bridge did not exit cleanly at EOF")
            require(err == (b"agents_off\n" if fresh else b""), "unexpected bridge stderr")
            require(gui_processes(binary) <= before, "an MCP request started the app")
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()


def check_entitlements(app, expected):
    signed = subprocess.run(
        ["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", app], capture_output=True
    )
    require(signed.returncode == 0, signed.stderr.decode(errors="replace").strip())
    actual_plist = plistlib.dumps(plistlib.loads(signed.stdout), fmt=plistlib.FMT_BINARY)
    expected_plist = plistlib.dumps(plistlib.loads(expected.read_bytes()), fmt=plistlib.FMT_BINARY)
    require(actual_plist == expected_plist, "unexpected app entitlements")


def check(app, fresh, require_developer_id):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    require(info["CFBundleExecutable"] == "Argent", "unexpected app entry point")
    binary = app / "Contents/MacOS/Argent"
    arches = subprocess.check_output(["/usr/bin/lipo", "-archs", binary], text=True).split()
    require(arches == ["arm64"], "the app entry point is not arm64")
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True)
    check_entitlements(app, ENTITLEMENTS)
    metadata = subprocess.run(
        ["/usr/bin/codesign", "-dv", "--verbose=4", app], check=True, capture_output=True, text=True
    ).stderr
    require(any("flags=" in line and "runtime" in line for line in metadata.splitlines()), "missing hardened runtime")
    developer_id = "Authority=Developer ID Application:" in metadata and "Timestamp=" in metadata
    require(developer_id or not require_developer_id, "missing timestamped Developer ID signature")
    if not developer_id:
        print("MCP bundle signature checked. The runtime smoke needs a Developer ID build for Sparkle.")
        return

    if fresh:
        account_home = Path(pwd.getpwuid(os.getuid()).pw_dir)
        switch = account_home / "Library/Containers" / info["CFBundleIdentifier"] / "Data/agents-enabled"
        try:
            switch.lstat()
        except FileNotFoundError:
            pass
        else:
            raise ValueError("the fresh-install check requires a container without a switch file")
    smoke(binary, fresh)
    print("MCP bundle signature, discovery, tool list, and EOF checked." +
          (" Agents default to off." if fresh else ""))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--fresh", action="store_true", help="Call status in a fresh container and require agents_off.")
    parser.add_argument("--require-developer-id", action="store_true")
    parser.add_argument("--verify-entitlements", type=Path, metavar="PLIST", help="Compare signed entitlements only.")
    args = parser.parse_args()
    try:
        app = args.app.resolve(strict=True)
        if args.verify_entitlements:
            check_entitlements(app, args.verify_entitlements)
        else:
            check(app, args.fresh, args.require_developer_id)
    except (KeyError, OSError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f"MCP bundle check failed: {error}\n")
