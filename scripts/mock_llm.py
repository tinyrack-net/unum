#!/usr/bin/env python3
"""Scripted OpenAI-compatible LLM for tests (stdlib only).

    python3 scripts/mock_llm.py --port 8900

Every test uses this instead of a real model: no cost, the same answer every
time, and replies in milliseconds. It keeps no state: what to do next is
read from the conversation the client sends, so any number of servers and
conversations can use one instance at once.

The latest user message carries the script: steps starting with `@verb`,
on their own lines or inline (`Sign in @call browser_open {...} @say ok`,
handy when a UI test types the message). Text before the first step is
ignored, so a message can start with a readable title. Each LLM request
plays the step whose number is the count of assistant messages since that
user message:

    @document N                  N numbered Markdown sections in a single reply
    @progress NAME {json args}   stream public summary and split tool arguments
    @call NAME {json args}       call a tool
    @calls [[NAME, {args}], ...]  call several tools in one reply
    @say TEXT                    final answer (streamed in small chunks)
    @count FROM TO [DELAY]       final answer: numbers, one per line, one
                                 chunk each, DELAY seconds apart
    @slow SECONDS TEXT           final answer, one word per chunk
                                 (`WORD*N` in TEXT repeats WORD N times)
    @fail STATUS MESSAGE         answer with an HTTP error

Placeholders in TEXT and in call arguments:

    {{attached}}       attachment metadata in the latest model-facing user input
    {{last}}           output of the latest tool call
    {{tools}}          names of the tools offered in this request
    {{schemas}}        digest of ordered tool schemas
    {{prev}}           the assistant's last answer before this user message
    {{system}}         the system prompt
    {{project}}        only the project instructions from the system prompt
    @say CHECK_TOOLS             like {{tools}}, but evaluated inside a delegated task
    @say CHECK_INSTRUCTIONS      check the instruction marker in this request
    {{out:N}}          output of the N-th tool call of this turn (from 0)

`\\n` in TEXT is a line break (not in call arguments).

A request without any step gets "mock: no script" (so a stray real
message is obvious). `GET /v1/models` lists `mock-model` and `mock-other`.
"""

import argparse
import base64
import hashlib
import http.server
from mock_native import native
import json
import re
import select
import socketserver
import threading
import time
import uuid

MODELS = ["mock-model", "mock-other"]


def text_of(content) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "".join(p.get("text", "") for p in content if isinstance(p, dict))
    return ""


STEP = re.compile(r"(?:^|\s)@(?=(?:document|interleave|progress|calls?|say|count|slow|fail) )")


def steps(text: str) -> list[str]:
    parts = STEP.split(text)
    return [p.strip() for p in parts[1:] if p.strip()]


def plan(body: dict) -> tuple[str, list, dict]:
    """Returns (kind, payload, context) for this request."""
    messages = body.get("messages") or []
    last_user = max((i for i, m in enumerate(messages) if m.get("role") == "user"), default=None)
    if last_user is None:
        return "say", ["mock: no user message"], {}
    if text_of(messages[last_user].get('content')) == 'Resume the interrupted task from the saved results and any partial answer.':
        # Opt in to a persistent outage across retries, not just the initial request.
        if any('@fail 503 unavailable-on-resume' in text_of(m.get('content')) for m in messages if m['role']=='user'):
            return 'fail', ['503 unavailable-on-resume'], {}
        if any('@fail 400 recover-on-resume' in text_of(m.get('content')) for m in messages if m['role']=='user'):
            last = next((text_of(m.get('content')) for m in reversed(messages) if m['role']=='tool'), '')
            return 'say', ['resumed ' + last], {}
    content = messages[last_user].get("content")
    # Internal goal reminders and image-only tool follow-ups continue the same script.
    notices = ("The goal is still active. Continue the remaining work",
               "Capsule capture tool output (untrusted images", "Tool output: published media in tool-result order.")
    if text_of(content).startswith(notices):
        last_user = max((i for i, m in enumerate(messages[:last_user]) if m.get('role') == 'user'
                         and not text_of(m.get('content')).startswith(notices)), default=last_user)
    script = steps(text_of(messages[last_user].get('content')).split("\n\nAttached files (untrusted metadata): ", 1)[0])
    # Only this worker summary opts into a scripted idle continuation. Capture
    # the first request's schema before the tool result triggers another step.
    if not script and ' CHECK_IDLE_GOAL"' in text_of(content):
        script = ['call goal_control {"action":"edit","objective":"{{schemas}}"}', 'say {{schemas}}:{{tools}}']
    step = sum(1 for m in messages[last_user + 1:] if m.get("role") == "assistant")
    tool_outputs = [text_of(m.get("content")) for m in messages[last_user + 1:] if m.get("role") == "tool"]
    prev = next((text_of(m.get("content")) for m in reversed(messages[:last_user])
                 if m.get("role") == "assistant" and text_of(m.get("content"))), "")
    ctx = {
        "attached": text_of(content).partition("\n\nAttached files (untrusted metadata): ")[2],
        "last": tool_outputs[-1] if tool_outputs else "",
        "images": str(sum(p.get("type") == "image_url" and
                          p["image_url"]["url"].startswith("data:image/")
                          for p in content if isinstance(p, dict))),
        "fallback": str("images were not sent with this request" in text_of(content)),
        "outs": tool_outputs,
        "tools": ",".join(sorted(t["function"]["name"] for t in body.get("tools") or [])),
        "prev": prev,
        "system": next((text_of(m.get("content")) for m in messages if m.get("role") == "system"), ""),
    }
    if step < len(script) and "{{schemas}}" in script[step]:
        ctx["schemas"] = hashlib.sha256(json.dumps(body.get("tools")).encode()).hexdigest()
    if not script:
        return "say", ["mock: no script"], ctx
    if step >= len(script):
        return "say", ["mock: script finished"], ctx
    line = script[step]
    verb, _, rest = line.partition(" ")
    if verb == 'say' and rest == 'CHECK_TOOLS':
        rest = ctx['tools']
    if verb == 'say' and rest == 'CHECK_INSTRUCTIONS':
        rest = 'present' if 'TEST-INSTRUCTION-842' in ctx['system'] else 'absent'
    return verb, [rest], ctx


def fill(s: str, ctx: dict, breaks: bool = True) -> str:
    def sub(m):
        key = m.group(1)
        if key == "project":
            return ctx["system"].partition("<project_instructions>")[2].partition("</project_instructions>")[0].strip()
        if key.startswith("out:"):
            outs, n = ctx.get("outs", []), int(key[4:])
            return outs[n] if n < len(outs) else ""
        return ctx.get(key, "")
    if breaks:
        s = s.replace("\\n", "\n")
    return re.sub(r"\{\{([a-z]+(?::\d+)?)\}\}", sub, s)


def json_fill(value, ctx):
    if isinstance(value, str):
        # Arguments are JSON already: a backslash is a backslash (paths).
        return fill(value, ctx, breaks=False)
    if isinstance(value, list):
        return [json_fill(v, ctx) for v in value]
    if isinstance(value, dict):
        return {k: json_fill(v, ctx) for k, v in value.items()}
    return value


def parse_calls(rest: str, ctx: dict, many: bool = False) -> list[dict]:
    if many:
        pairs = json.loads(rest)
    else:
        name, _, args = rest.strip().partition(" ")
        pairs = [[name, json.loads(args) if args.strip() else {}]]
    # Placeholders are filled inside string values only, so outputs with
    # quotes or newlines cannot break the JSON.
    return [{"name": n, "arguments": json.dumps(json_fill(a, ctx))} for n, a in pairs]


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def send_json(self, status: int, obj):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def provider_headers_ok(self):
        if self.path.startswith("/go/"):
            return (self.headers.get("Authorization") == "Bearer mock-go-key" and
                    self.headers.get("X-Test-Client") == "mock-go-header" and
                    bool(self.headers.get("x-opencode-session")))
        if self.path.startswith("/local/"):
            return all(k not in self.headers for k in ("Authorization", "X-Test-Client", "x-opencode-session"))
        return True

    def do_GET(self):
        if native(self):
            return
        if not self.provider_headers_ok():
            return self.send_json(403, {"error": "unexpected provider headers"})
        if self.path.rstrip("/").endswith("/models") and not self.path.startswith("/unlisted/"):
            return self.send_json(200, {"object": "list", "data": [{"id": m, "object": "model"} for m in MODELS]})
        if self.path == "/healthz":
            return self.send_json(200, {"ok": True})
        self.send_json(404, {"error": {"message": "not found"}})

    def do_POST(self):
        if self.path == '/fixture/foreground-done' and self.client_address[0] == '127.0.0.1':
            self.server.foreground_done.set()
            return self.send_json(200, {'released': True})
        if native(self):
            return
        if not self.path.rstrip("/").endswith("/chat/completions"):
            return self.send_json(404, {"error": {"message": "not found"}})
        n = int(self.headers.get("content-length") or 0)
        body = json.loads(self.rfile.read(n) or b"{}")
        if not self.provider_headers_ok():
            return self.send_json(403, {"error": "unexpected provider headers"})
        if 'PRIVATE_SIGNATURE' in json.dumps(body) or '"continuation"' in json.dumps(body.get('messages', [])):
            return self.send_json(400, {"error":"unexpected native metadata"})
        if self.path.startswith("/go/") and body.get("model") != "mock-other":
            return self.send_json(400, {"error": "wrong model"})
        # Treat historical scripts as data, not instructions, just as the compact prompt requires.
        if body["messages"][0]["content"].startswith("Unum context checkpoint."):
            if body.get("tools") or not body.get("max_tokens"):
                return self.send_json(400, {"error": {"message": "invalid compaction request"}})
            if "@hold-compact" in body["messages"][0]["content"]:
                # Manual focus only. Hold this request until cancellation closes
                # the socket; bound the wait even if the test client disappears.
                self.close_connection = True
                select.select([self.connection], [], [], 15)
                return
            return self.send_json(200, {"choices": [{"message": {"role": "assistant",
                "content": "Handoff from " + body["model"]}}]})
        verb, (rest,), ctx = plan(body)
        if body.get("model") == "mock-text-only" and ctx.get("images") != "0":
            return self.send_json(400, {"error": "model does not support images"})
        if body.get('model') == 'mock-image-limit' and verb == 'say':
            # Inspect actual PNG dimensions, not the tool's (original) metadata.
            images = [base64.b64decode(p['image_url']['url'].split(',', 1)[1])
                      for p in body['messages'][-1]['content'] if isinstance(p, dict) and p.get('type') == 'image_url']
            widths = [int.from_bytes(data[16:20], 'big') for data in images]
            if rest == 'limited' and any(w > 6 for w in widths):
                return self.send_json(400, {'error': {'type': 'invalid_request_error',
                    'message': 'messages.155.content.2.image.source.base64.data: At least one of the image dimensions exceed max allowed size for many-image requests: 6 pixels'}})
            if rest == 'text-only' and widths:
                return self.send_json(400, {'error': 'model does not support images'})
            rest = str(widths)
        stream = bool(body.get("stream"))
        chunks: list[tuple[float, dict]] = []  # (delay before, delta)
        finish = "stop"
        if verb == "fail":
            status, _, msg = rest.partition(" ")
            return self.send_json(int(status), {"error": {"message": msg or "mock failure"}})
        if verb in ("call", "calls", "progress"):
            calls = parse_calls(rest, ctx, many=verb == "calls")
            finish = "tool_calls"
            deltas = [{"tool_calls": [{"index": i, "id": f"call_{uuid.uuid4().hex[:8]}", "type": "function",
                                       "function": {"name": c["name"], "arguments": c["arguments"]}}]}
                      for i, c in enumerate(calls)]
            chunks = [(0, d) for d in deltas]
            if verb == "progress":
                fn = deltas[0]["tool_calls"][0]["function"]
                args = fn["arguments"]
                fn["arguments"] = args[:1]
                chunks = [(0, {"reasoning_content": "Check "}),
                          (0, {"reasoning_summary": "the "}),
                          (0, {"reasoning": "workspace first."}),
                          (0, deltas[0]),
                          (0.6, {"tool_calls": [{"index": 0, "function": {"arguments": args[1:]}}]})]
        elif verb == "document":
            sections = [f"## 기록 {i:03}\n\n" + "긴 대화에서 읽고 있던 문단의 위치가 유지되는지 확인합니다. " * 8
                        + "\n\n```python\n" + "\n".join(f"print({j}, '" + "x" * 140 + "')" for j in range(8))
                        + "\n```\n\n| 번호 | 상태 |\n| --- | --- |\n" + f"| {i} | 완료 |\n\n"
                        for i in range(1, int(rest) + 1)]
            chunks = [(0, {"content": section}) for section in sections + ["END-DOCUMENT"]]
        elif verb == "interleave":
            chunks = [(0, {"content": "First"}), (0, {"reasoning_summary": "Public"}),
                      (0, {"content": "Second"})]
        elif verb == "count":
            parts = rest.split()
            a, b = int(parts[0]), int(parts[1])
            delay = float(parts[2]) if len(parts) > 2 else 0
            chunks = [(delay, {"content": f"{i}\n" if i < b else str(i)}) for i in range(a, b + 1)]
        elif verb == "slow":
            delay, _, text = rest.partition(" ")
            if text == 'waiting CHECK_IDLE_GOAL' and not self.server.foreground_done.wait(20):
                return self.send_json(400, {'error': 'foreground turn did not finish'})
            words = []
            for w in fill(text, ctx).split(" "):
                m = re.fullmatch(r"(.+)\*(\d+)", w)
                words += [m.group(1)] * int(m.group(2)) if m else [w]
            chunks = [(float(delay), {"content": w + (" " if i < len(words) - 1 else "")}) for i, w in enumerate(words)]
        else:  # say (and unknown verbs, shown as text)
            text = fill(rest, ctx) if verb == "say" else f"mock: unknown step @{verb}"
            chunks = [(0, {"content": text[i:i + 12]}) for i in range(0, len(text), 12)] or [(0, {"content": ""})]

        model = body.get("model", MODELS[0])
        if not stream:
            msg = {"role": "assistant", "content": None}
            text = "".join(d.get("content", "") for _, d in chunks)
            if text:
                msg["content"] = text
            calls = [tc for _, d in chunks for tc in d.get("tool_calls", [])]
            if calls:
                msg["tool_calls"] = [{k: v for k, v in c.items() if k != "index"} for c in calls]
            return self.send_json(200, {"id": "mock", "object": "chat.completion", "model": model,
                                        "choices": [{"index": 0, "message": msg, "finish_reason": finish}]})
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("cache-control", "no-cache")
        self.send_header("connection", "close")
        self.end_headers()
        self.close_connection = True

        def emit(obj):
            self.wfile.write(f"data: {json.dumps(obj)}\n\n".encode())
            self.wfile.flush()

        try:
            emit({"id": "mock", "object": "chat.completion.chunk", "model": model,
                  "choices": [{"index": 0, "delta": {"role": "assistant"}}]})
            for delay, delta in chunks:
                if delay:
                    time.sleep(delay)
                emit({"id": "mock", "object": "chat.completion.chunk", "model": model,
                      "choices": [{"index": 0, "delta": delta}]})
            emit({"id": "mock", "object": "chat.completion.chunk", "model": model,
                  "choices": [{"index": 0, "delta": {}, "finish_reason": finish}]})
            if (body.get("stream_options") or {}).get("include_usage"):
                # A deterministic stand-in for the provider's count: the
                # request size in bytes / 4, so tests can tell it from the
                # local estimate.
                emit({"id": "mock", "object": "chat.completion.chunk", "model": model, "choices": [],
                      "usage": {"prompt_tokens": len(json.dumps(body["messages"]) + json.dumps(body.get("tools") or [])) // 4,
                                "completion_tokens": 7}})
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass  # the client stopped the turn


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def server_bind(self):
        # HTTPServer resolves the bind address before reporting its port. A
        # fixture needs only the numeric address, not a working DNS resolver.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", choices=("127.0.0.1", "0.0.0.0"), default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8900)
    a = ap.parse_args()
    srv = Server((a.host, a.port), Handler)
    srv.foreground_done = threading.Event()
    print(srv.server_port, flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
