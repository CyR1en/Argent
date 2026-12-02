"""Relay a fixture host's stdio to the bundled bridge and record the MCP exchange."""

import json
import os
import selectors
import subprocess
import sys


def relay(binary, evidence):
    with (open(evidence, "w") as trace,
          subprocess.Popen([binary, "--mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as bridge,
          selectors.DefaultSelector() as selector):
        selector.register(sys.stdin.buffer, selectors.EVENT_READ, (bridge.stdin, "request"))
        selector.register(bridge.stdout, selectors.EVENT_READ, (sys.stdout.buffer, "reply"))
        buffers = {"request": b"", "reply": b""}
        try:
            while True:
                for ready, _ in selector.select():
                    target, direction = ready.data
                    incoming = os.read(ready.fd, 16 * 1024)
                    if not incoming:
                        if direction == "reply":
                            return bridge.wait(timeout=5)
                        selector.unregister(ready.fileobj)
                        bridge.stdin.close()
                        continue
                    target.write(incoming)
                    target.flush()
                    *lines, buffers[direction] = (buffers[direction] + incoming).split(b"\n")
                    for line in lines:
                        trace.write(json.dumps({"direction": direction, "message": json.loads(line)}) + "\n")
                    trace.flush()
        finally:
            if bridge.poll() is None:
                bridge.terminate()
                try:
                    bridge.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    bridge.kill()
                    bridge.wait()


if __name__ == "__main__":
    sys.exit(relay(*sys.argv[1:]))
