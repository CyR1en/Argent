#!/bin/zsh
# Builds and runs the same-binary socket probe in its own sandbox container.
# Usage: scripts/agent-gates/channel-bundle.zsh OUTPUT [--build-only|--measure]
set -euo pipefail
cd "$(dirname "$0")/../.."

out=${1:?usage: channel-bundle.zsh OUTPUT [--build-only|--measure]}
mode=${2:-}
[[ $# -le 2 && $mode == (|--build-only|--measure) ]] || exit 64
mkdir -p "$out"
out=$(mktemp -d "${out:A}/channel.XXXXXX")
agent_stamp=$(uuidgen)
id="camera.argent.probe.p02.${agent_stamp[1,8]:l}"
app="$out/ChannelProbe.app"
bin="$app/Contents/MacOS/argent-channel-probe"
container="$HOME/Library/Containers/$id"
app_scripts="$HOME/Library/Application Scripts/$id"
mkdir -p "$app/Contents/MacOS"
print -rn -- "$agent_stamp" > "$out/stamp"

if [[ $mode != --build-only ]]; then
  trap 'rm -rf "$container" "$app_scripts"' EXIT
fi
scratch=.build/channel-probe
scripts/build-slot.zsh swift build -c release --scratch-path "$scratch" --product argent-channel-probe \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __argent_stamp -Xlinker "$out/stamp" </dev/null
cp "$scratch/release/argent-channel-probe" "$bin"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$id</string>
  <key>CFBundleName</key><string>ChannelProbe</string>
  <key>CFBundleExecutable</key><string>argent-channel-probe</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
cp App/Argent.entitlements "$out/probe.entitlements"
/usr/libexec/PlistBuddy \
  -c "Delete :com.apple.security.temporary-exception.mach-lookup.global-name" \
  -c "Set :com.apple.security.temporary-exception.files.home-relative-path.read-write:0 /$id/" "$out/probe.entitlements"
codesign --force --sign - --options runtime --timestamp=none --entitlements "$out/probe.entitlements" "$app"
codesign --verify --deep --strict "$app"
print "probe $bin"
print "container $container"
print "bundle id $id"
[[ $mode != --build-only ]] || exit 0

python3 -I -u - "$bin" "$container/Data" "$out" "$mode" "$agent_stamp" <<'PY'
import json
import math
import pathlib
import select
import statistics
import subprocess
import sys
import time

binary, home, out, mode, stamp = sys.argv[1:]
server_log = pathlib.Path(out) / "serve.log"
socket = pathlib.Path(home) / "m.sock"

def call(*args):
    return subprocess.run([binary, *args], capture_output=True, text=True, timeout=20, check=True)

def check_replies(result, count):
    assert f"mode=call sandbox=1 home={home} stamp={stamp}" in result.stderr, result.stderr
    replies = [json.loads(line) for line in result.stdout.splitlines()]
    assert len(replies) == count, result.stdout
    assert all(reply["fields"]["tool"] == "picture" and reply["pictureBytes"] == [300000]
               and "code" not in reply for reply in replies), replies
    return [reply["elapsedMS"] for reply in replies]

def exec_to_reply():
    start = time.perf_counter_ns()
    with subprocess.Popen([binary, "call", "picture"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as client:
        try:
            assert select.select([client.stdout], [], [], 20)[0], "client never replied"
            line = client.stdout.readline()
            elapsed = (time.perf_counter_ns() - start) / 1_000_000
            remaining, errors = client.communicate(timeout=20)
        except BaseException:
            client.kill()
            raise
        assert client.returncode == 0, errors
    check_replies(subprocess.CompletedProcess(client.args, client.returncode, line + remaining, errors), 1)
    return elapsed

with server_log.open("w") as log:
    server = subprocess.Popen([binary, "serve"], stdout=subprocess.DEVNULL, stderr=log)
    try:
        deadline = time.monotonic() + 20
        ready = f"channel ready path_bytes={len(bytes(socket))}"
        while ready not in (server_output := server_log.read_text()):
            assert server.poll() is None and time.monotonic() < deadline, server_output
            time.sleep(0.02)
        assert f"mode=serve sandbox=1 home={home} stamp={stamp}" in server_output, server_output
        first = call("call", "picture")
        check_replies(first, 1)
        print(server_output, end="")
        print(first.stderr, end="")
        print(first.stdout, end="")
        print(f"matched 300000 bytes; socket mode {socket.stat().st_mode & 0o777:04o}")
        assert socket.stat().st_mode & 0o777 == 0o600
        if mode == "--measure":
            warm, cold = [], []
            for round_number in range(3):
                warm.extend(check_replies(call("call", "picture", "--count", "40"), 40))
                cold.extend(exec_to_reply() for _ in range(40))
                print(f"round {round_number + 1}: 40 persistent replies, 40 execs")
            p95 = sorted(warm)[math.ceil(len(warm) * 0.95) - 1]
            median = statistics.median(cold)
            print(f"300 KB p95 {p95:.3f} ms, max {max(warm):.3f} ms, over 20 ms {sum(t > 20 for t in warm)}")
            print(f"exec to first reply median {median:.3f} ms, max {max(cold):.3f} ms")
            assert p95 <= 20 and median <= 50

        cancel = call("call", "cancel")
        assert f"mode=call sandbox=1 home={home} stamp={stamp}" in cancel.stderr, cancel.stderr
        assert cancel.stdout.splitlines() == ["call cancelled"], cancel.stdout
        revoke = call("call", "revoke", "--count", "2")
        assert f"mode=call sandbox=1 home={home} stamp={stamp}" in revoke.stderr, revoke.stderr
        assert revoke.stdout.splitlines() == ["access ended not_allowed"] * 2, revoke.stdout
        deadline = time.monotonic() + 5
        while (observed := server_log.read_text()).count("handler cancelled") < 3:
            assert time.monotonic() < deadline, observed
            time.sleep(0.02)
        print("sandboxed cancellation suppressed the held reply and two revocations reported clean EOF")
    finally:
        if server.poll() is None:
            server.terminate()
            try:
                server.wait(timeout=10)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()
        assert server.returncode == 0 and not socket.exists(), server_log.read_text()
        print("listener exited and removed the socket")
PY
