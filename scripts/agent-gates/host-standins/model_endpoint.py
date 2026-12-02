"""Loopback model responses for the Claude Code and Codex MCP checks."""

from http.server import BaseHTTPRequestHandler, HTTPServer
import gzip
import json
import subprocess
import time


def claude(model, tool, arguments):
    if tool:
        block = {"type": "tool_use", "id": "toolu_argent_fixture", "name": tool, "input": {}}
        delta = {"type": "input_json_delta", "partial_json": json.dumps(arguments)}
        stop = "tool_use"
        final = dict(block, input=arguments)
    else:
        block = {"type": "text", "text": ""}
        delta = {"type": "text_delta", "text": "Fixture finished."}
        stop = "end_turn"
        final = dict(block, text=delta["text"])
    message = {"id": "msg_argent_fixture", "type": "message", "role": "assistant", "model": model,
               "content": [], "stop_reason": None, "stop_sequence": None,
               "usage": {"input_tokens": 5, "output_tokens": 0}}
    events = [
        {"type": "message_start", "message": message},
        {"type": "content_block_start", "index": 0, "content_block": block},
        {"type": "content_block_delta", "index": 0, "delta": delta},
        {"type": "content_block_stop", "index": 0},
        {"type": "message_delta", "delta": {"stop_reason": stop, "stop_sequence": None},
         "usage": {"output_tokens": 5}},
        {"type": "message_stop"},
    ]
    return events, dict(message, content=[final], stop_reason=stop)


def codex(model, tool, arguments):
    if tool:
        name, namespace = tool
        item = {"type": "function_call", "id": "fc_argent_fixture", "call_id": "call_argent_fixture",
                "name": name, "arguments": json.dumps(arguments), "status": "completed"}
        if namespace:
            item["namespace"] = namespace
        delta = []
    else:
        answer = "Fixture finished."
        item = {"type": "message", "id": "msg_argent_fixture", "role": "assistant", "status": "completed",
                "content": [{"type": "output_text", "text": answer, "annotations": []}]}
        delta = [{"type": "response.output_text.delta", "delta": answer, "output_index": 0,
                  "content_index": 0, "item_id": item["id"]}]
    response = {"id": "resp_argent_fixture", "object": "response", "created_at": int(time.time()),
                "status": "completed", "model": model, "output": [item],
                "usage": {"input_tokens": 5, "output_tokens": 5, "total_tokens": 10}}
    events = [
        {"type": "response.created", "response": dict(response, output=[], status="in_progress")},
        {"type": "response.output_item.added", "output_index": 0, "item": item},
        *delta,
        {"type": "response.output_item.done", "output_index": 0, "item": item},
        {"type": "response.completed", "response": response},
    ]
    return [dict(event, sequence_number=index) for index, event in enumerate(events)], response


class Endpoint(HTTPServer):
    def __init__(self, tool, arguments, marker):
        super().__init__(("127.0.0.1", 0), Handler)
        self.tool = tool
        self.arguments = arguments
        self.marker = marker
        self.sent = False
        self.received = False
        self.advertised = []


def contains_marker(payload, marker):
    if isinstance(payload, str):
        return marker in payload
    if isinstance(payload, list):
        return any(isinstance(block, dict) and isinstance(block.get("text"), str) and marker in block["text"]
                   for block in payload)
    return False


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def reply(self, content, media="application/json", status=200):
        self.send_response(status)
        self.send_header("Content-Type", media)
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        self.wfile.write(content)

    def do_POST(self):
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        if self.headers.get("Content-Encoding") == "gzip":
            raw = gzip.decompress(raw)
        elif self.headers.get("Content-Encoding") == "zstd":
            raw = subprocess.run(["zstd", "-dcq"], input=raw, capture_output=True, check=True).stdout
        body = json.loads(raw)
        if "/count_tokens" in self.path:
            self.reply(b'{"input_tokens":5}')
            return
        anthropic = "/messages" in self.path
        if not anthropic and "/responses" not in self.path:
            self.reply(b'{"error":"unknown fixture endpoint"}', status=404)
            return

        fixture = self.server
        tool = None
        if fixture.sent:
            items = body.get("messages" if anthropic else "input", [])
            for item in items:
                results = item.get("content", []) if anthropic else [item]
                if not isinstance(results, list):
                    continue
                for result in results:
                    if isinstance(result, dict) and result.get("type") in ("tool_result", "function_call_output"):
                        payload = result.get("content" if anthropic else "output")
                        fixture.received |= contains_marker(payload, fixture.marker)
        else:
            wanted = "mcp__argent__" + fixture.tool
            for candidate in body.get("tools", []):
                fixture.advertised.append((candidate.get("type"), candidate.get("name"),
                                           [child.get("name") for child in candidate.get("tools", [])]))
                if candidate.get("name") == wanted:
                    tool = wanted if anthropic else (wanted, None)
                    break
                namespace = candidate.get("name", "")
                if candidate.get("type") == "namespace" and namespace.rstrip("_") == "mcp__argent":
                    name = next((child["name"] for child in candidate.get("tools", [])
                                 if child.get("name") in (fixture.tool, wanted)), None)
                    if name:
                        tool = (name, namespace)
                        break
            fixture.sent = tool is not None

        encode = claude if anthropic else codex
        events, final = encode(body.get("model", "fixture"), tool, fixture.arguments)
        if not body.get("stream"):
            self.reply(json.dumps(final).encode())
            return
        stream = []
        for event in events:
            if anthropic:
                stream.append(f'event: {event["type"]}\n')
            stream.append("data: " + json.dumps(event) + "\n\n")
        self.reply("".join(stream).encode(), "text/event-stream")
