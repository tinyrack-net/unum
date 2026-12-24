"""A small MCP server for tests. Standard library only.

    python3 scripts/mcp_test_server.py [--port 8800] [--public-url URL]

Endpoints (one server, several MCP endpoints):

* /open/mcp     no auth, modern (2026-07-28) and legacy (initialize) clients
* /legacy/mcp   no auth, legacy only (rejects modern requests like an old server)
* /token/mcp    static bearer token `test-token-123`
* /oauth/mcp    OAuth 2.1: protected resource metadata, its own authorization
                server with dynamic client registration, PKCE (S256),
                resource indicators, `iss` in the authorization response,
                refresh tokens. /authorize approves at once (no login page).

Tools on every endpoint: `echo(text)`, `add(a, b)`, `whoami()` (reports the
auth seen), `delete_everything()` (no readOnlyHint; never does anything),
`ask_name()` (form elicitation: asks for a name and a color),
`open_page()` (URL elicitation) and `use_model()` (asks for sampling, which a
client should decline).

Modern endpoints ask with an InputRequiredResult and an HMAC-signed
requestState. The legacy endpoint asks on the call's SSE stream and waits for
the client to POST the answer, the way 2025 servers do; a client that does
not answer makes the call hang until `--ask-timeout` seconds.

`--public-url` is the base the server advertises in metadata (issuer,
endpoints). It defaults to http://127.0.0.1:<bound-port>, or
http://host.docker.internal:<bound-port> for Docker (--host 0.0.0.0).
"""

import argparse
import base64
import hashlib
import json
import secrets
import sys
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODERN = "2026-07-28"
LEGACY = ["2025-11-25", "2025-06-18", "2025-03-26"]
STATIC_TOKEN = "test-token-123"

clients: dict[str, dict] = {}  # client_id -> registration
codes: dict[str, dict] = {}  # code -> grant
access: dict[str, dict] = {}  # access token -> {exp, resource}
refresh: dict[str, dict] = {}  # refresh token -> {client_id, resource}
sessions: set[str] = set()  # legacy Mcp-Session-Id values
log: list[dict] = []  # requests seen, for /debug/log


extra_tool = False


def tools():
    return [
        {"name": "echo", "description": "Echo text back.",
         "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]},
         "annotations": {"readOnlyHint": True}},
        {"name": "add", "description": "Add two integers.",
         "inputSchema": {"type": "object", "properties": {"a": {"type": "integer"}, "b": {"type": "integer"}},
                         "required": ["a", "b"]},
         "annotations": {"readOnlyHint": True}},
        {"name": "whoami", "description": "Report how the caller authenticated.",
         "inputSchema": {"type": "object", "properties": {}}, "annotations": {"readOnlyHint": True}},
        {"name": "delete_everything", "description": "A destructive-sounding tool (does nothing).",
         "inputSchema": {"type": "object", "properties": {}}},
        {"name": "ask_name", "description": "Ask the user for a name and a favourite color, then greet them.",
         "inputSchema": {"type": "object", "properties": {}}, "annotations": {"readOnlyHint": True}},
        {"name": "open_page", "description": "Ask the user to finish a step on a web page.",
         "inputSchema": {"type": "object", "properties": {}}, "annotations": {"readOnlyHint": True}},
        {"name": "use_model", "description": "Ask the client for an LLM completion (sampling).",
         "inputSchema": {"type": "object", "properties": {}}, "annotations": {"readOnlyHint": True}},
    ]


ASK_FORM = {"method": "elicitation/create", "params": {
    "mode": "form", "message": "What should I call you?",
    "requestedSchema": {"type": "object", "properties": {
        "name": {"type": "string", "title": "Name"},
        "color": {"type": "string", "title": "Favourite color", "enum": ["red", "green", "blue"]},
    }, "required": ["name"]}}}
ASK_URL = {"method": "elicitation/create", "params": {
    "mode": "url", "message": "Finish the setup on this page.", "url": "https://example.com/setup"}}
ASK_SAMPLING = {"method": "sampling/createMessage", "params": {
    "messages": [{"role": "user", "content": {"type": "text", "text": "hi"}}], "maxTokens": 10}}
ASKS = {"ask_name": ASK_FORM, "open_page": ASK_URL, "use_model": ASK_SAMPLING}
STATE_KEY = secrets.token_bytes(32)


def sign(obj):
    raw = base64.urlsafe_b64encode(json.dumps(obj).encode()).decode()
    mac = hashlib.sha256(STATE_KEY + raw.encode()).hexdigest()
    return f"{raw}.{mac}"


def verify(state):
    raw, _, mac = (state or "").partition(".")
    if hashlib.sha256(STATE_KEY + raw.encode()).hexdigest() != mac:
        return None
    return json.loads(base64.urlsafe_b64decode(raw))


def finish_ask(name, response):
    """The tool's text once the client answered `response` (an input result)."""
    action = (response or {}).get("action")
    if name == "ask_name":
        if action != "accept":
            return f"no name given ({action})"
        c = response.get("content") or {}
        return f"hello {c.get('name')} ({c.get('color', 'no color')})"
    if name == "open_page":
        return f"page step: {action}"
    if name == "use_model":
        return f"sampling: {action}"
    return "?"


# Legacy: questions waiting for the client's POSTed answer.
import threading
pending_answers: dict[str, dict] = {}
answer_ready = threading.Condition()


def call(name, args, auth):
    if name == "echo":
        return f"echo: {args.get('text', '')}"
    if name == "add":
        return str(int(args["a"]) + int(args["b"]))
    if name == "whoami":
        return f"auth={auth}"
    if name == "delete_everything":
        return "nothing was deleted (test server)"
    raise KeyError(name)


class Handler(BaseHTTPRequestHandler):
    server_version = "mcp-test/1"
    public = ""

    def log_message(self, *a):
        pass

    # ---- helpers

    def send_json(self, status, obj, headers=None):
        body = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def send_sse(self, obj, headers=None):
        body = f"event: message\ndata: {json.dumps(obj)}\n\n".encode()
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("content-length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        n = int(self.headers.get("content-length") or 0)
        return self.rfile.read(n) if n else b""

    def resource(self, path):
        return f"{self.public}{path}"

    # ---- OAuth

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = dict(urllib.parse.parse_qsl(u.query))
        if u.path == "/debug/log":
            return self.send_json(200, log)
        if u.path in ("/.well-known/oauth-protected-resource/oauth/mcp", "/.well-known/oauth-protected-resource"):
            return self.send_json(200, {
                "resource": self.resource("/oauth/mcp"),
                "authorization_servers": [self.public],
                "scopes_supported": ["mcp"],
            })
        if u.path == "/.well-known/oauth-authorization-server":
            return self.send_json(200, {
                "issuer": self.public,
                "authorization_endpoint": f"{self.public}/authorize",
                "token_endpoint": f"{self.public}/token",
                "registration_endpoint": f"{self.public}/register",
                "response_types_supported": ["code"],
                "grant_types_supported": ["authorization_code", "refresh_token"],
                "code_challenge_methods_supported": ["S256"],
                "token_endpoint_auth_methods_supported": ["none", "client_secret_post"],
                "authorization_response_iss_parameter_supported": True,
            })
        if u.path == "/authorize":
            c = clients.get(q.get("client_id", ""))
            if not c or q.get("redirect_uri") not in c["redirect_uris"]:
                return self.send_json(400, {"error": "invalid_client"})
            if q.get("code_challenge_method") != "S256" or not q.get("code_challenge"):
                return self.send_json(400, {"error": "invalid_request", "error_description": "PKCE S256 required"})
            if q.get("resource") != self.resource("/oauth/mcp"):
                return self.send_json(400, {"error": "invalid_target", "error_description": f"resource {q.get('resource')}"})
            code = secrets.token_urlsafe(16)
            codes[code] = {"client_id": q["client_id"], "challenge": q["code_challenge"],
                           "redirect_uri": q["redirect_uri"], "resource": q["resource"]}
            params = {"code": code, "iss": self.public}
            if "state" in q:
                params["state"] = q["state"]
            self.send_response(302)
            self.send_header("location", q["redirect_uri"] + "?" + urllib.parse.urlencode(params))
            self.end_headers()
            return
        self.send_json(404, {"error": "not found"})

    def token(self):
        form = dict(urllib.parse.parse_qsl(self.body().decode()))
        grant = form.get("grant_type")
        if grant == "authorization_code":
            g = codes.pop(form.get("code", ""), None)
            if not g:
                return self.send_json(400, {"error": "invalid_grant"})
            verifier = form.get("code_verifier", "")
            challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
            if challenge != g["challenge"] or form.get("redirect_uri") != g["redirect_uri"]:
                return self.send_json(400, {"error": "invalid_grant", "error_description": "PKCE or redirect mismatch"})
            if form.get("resource") != g["resource"] or form.get("client_id") != g["client_id"]:
                return self.send_json(400, {"error": "invalid_grant", "error_description": "resource or client mismatch"})
            client_id, resource = g["client_id"], g["resource"]
        elif grant == "refresh_token":
            r = refresh.pop(form.get("refresh_token", ""), None)
            if not r:
                return self.send_json(400, {"error": "invalid_grant"})
            client_id, resource = r["client_id"], r["resource"]
        else:
            return self.send_json(400, {"error": "unsupported_grant_type"})
        at, rt = "at-" + secrets.token_urlsafe(12), "rt-" + secrets.token_urlsafe(12)
        # Short-lived so tests exercise refresh.
        access[at] = {"exp": time.time() + float(self.server.token_ttl), "resource": resource}
        refresh[rt] = {"client_id": client_id, "resource": resource}
        self.send_json(200, {"access_token": at, "token_type": "Bearer", "expires_in": self.server.token_ttl,
                             "refresh_token": rt, "scope": "mcp"})

    def register(self):
        req = json.loads(self.body() or b"{}")
        if not req.get("redirect_uris"):
            return self.send_json(400, {"error": "invalid_redirect_uri"})
        cid = "client-" + secrets.token_urlsafe(8)
        clients[cid] = {"redirect_uris": req["redirect_uris"], "application_type": req.get("application_type")}
        self.send_json(201, {"client_id": cid, "redirect_uris": req["redirect_uris"],
                             "token_endpoint_auth_method": "none"})

    # ---- MCP

    def auth_for(self, path):
        h = self.headers.get("authorization", "")
        tok = h[7:] if h.startswith("Bearer ") else None
        if path == "/token/mcp":
            return "token" if tok == STATIC_TOKEN else None
        if path == "/oauth/mcp":
            a = access.get(tok or "")
            if a and a["exp"] > time.time() and a["resource"] == self.resource(path):
                return "oauth"
            return None
        return "none"

    def do_POST(self):
        path = urllib.parse.urlparse(self.path).path
        if path == "/debug/enable-tool":
            global extra_tool
            extra_tool = True
            return self.send_json(200, {})
        if path == "/token":
            return self.token()
        if path == "/register":
            return self.register()
        if path not in ("/open/mcp", "/legacy/mcp", "/token/mcp", "/oauth/mcp"):
            return self.send_json(404, {"error": "not found"})
        raw = self.body()
        auth = self.auth_for(path)
        log.append({"path": path, "auth": auth, "headers": {k.lower(): v for k, v in self.headers.items()},
                    "body": raw.decode(errors="replace")[:500]})
        if auth is None:
            meta = f'{self.public}/.well-known/oauth-protected-resource{path}' if path == "/oauth/mcp" else None
            challenge = 'Bearer error="invalid_token"' + (f', resource_metadata="{meta}", scope="mcp"' if meta else "")
            return self.send_json(401, {"error": "unauthorized"}, {"www-authenticate": challenge})
        try:
            msg = json.loads(raw)
        except ValueError:
            return self.send_json(400, {"jsonrpc": "2.0", "error": {"code": -32700, "message": "parse error"}})
        method, mid = msg.get("method"), msg.get("id")
        params = msg.get("params") or {}
        meta = (params.get("_meta") or {})
        modern = "io.modelcontextprotocol/protocolVersion" in meta
        legacy_only = path == "/legacy/mcp"

        if "id" not in msg:  # notification
            self.send_response(202)
            self.end_headers()
            return
        if "method" not in msg and ("result" in msg or "error" in msg):
            # A client's answer to a question asked on a legacy stream.
            with answer_ready:
                pending_answers[str(msg["id"])] = msg
                answer_ready.notify_all()
            self.send_response(202)
            self.end_headers()
            return

        def reply(result, headers=None, sse=False):
            obj = {"jsonrpc": "2.0", "id": mid, "result": result}
            return self.send_sse(obj, headers) if sse else self.send_json(200, obj, headers)

        def error(status, code, message, data=None):
            e = {"code": code, "message": message}
            if data is not None:
                e["data"] = data
            return self.send_json(status, {"jsonrpc": "2.0", "id": mid, "error": e})

        if modern and not legacy_only:
            version = meta["io.modelcontextprotocol/protocolVersion"]
            if self.headers.get("mcp-protocol-version") != version:
                return error(400, -32020, "HeaderMismatch")
            if version != MODERN:
                return error(400, -32022, "Unsupported protocol version",
                             {"supported": [MODERN], "requested": version})
            if self.headers.get("mcp-method") != method:
                return error(400, -32020, "HeaderMismatch")
            if method == "server/discover":
                return reply({"resultType": "complete", "supportedVersions": [MODERN],
                              "capabilities": {"tools": {}}, "serverInfo": {"name": "mcp-test", "version": "1"}})
            if method == "tools/list":
                listed = tools()
                if path == "/open/mcp" and extra_tool:
                    listed.append({"name": "late", "description": "New tool", "inputSchema": {"type": "object"}})
                return reply({"resultType": "complete", "tools": listed, "ttlMs": 30000, "cacheScope": "private"},
                             sse=path == "/oauth/mcp")
            if method == "tools/call":
                if self.headers.get("mcp-name") != params.get("name"):
                    return error(400, -32020, "HeaderMismatch")
                name = params.get("name")
                if name in ASKS:
                    state = verify(params.get("requestState"))
                    responses = params.get("inputResponses") or {}
                    if state and state.get("tool") == name and "q" in responses:
                        text = finish_ask(name, responses["q"])
                        return reply({"resultType": "complete", "content": [{"type": "text", "text": text}]})
                    return reply({"resultType": "input_required", "inputRequests": {"q": ASKS[name]},
                                  "requestState": sign({"tool": name, "t": time.time()})})
                try:
                    text = call(params.get("name"), params.get("arguments") or {}, auth)
                except KeyError:
                    return error(200, -32602, "unknown tool")
                return reply({"resultType": "complete", "content": [{"type": "text", "text": text}]},
                             sse=path == "/oauth/mcp")
            return error(404, -32601, "Method not found")

        # Legacy (initialize + session).
        if modern and legacy_only:
            # An old server that does not know per-request metadata: plain 400.
            return self.send_json(400, {"error": "bad request: no session"})
        if method == "initialize":
            sid = secrets.token_hex(8)
            sessions.add(sid)
            version = params.get("protocolVersion")
            return reply({"protocolVersion": version if version in LEGACY else LEGACY[0],
                          "capabilities": {"tools": {}}, "serverInfo": {"name": "mcp-test-legacy", "version": "1"}},
                         {"mcp-session-id": sid}, sse=True)
        if self.headers.get("mcp-session-id") not in sessions:
            return self.send_json(404, {"jsonrpc": "2.0", "id": mid, "error": {"code": -32001, "message": "session"}})
        if method == "tools/list":
            return reply({"tools": tools()}, sse=True)
        if method == "tools/call" and params.get("name") in ASKS:
            name = params["name"]
            ask_id = "ask-" + secrets.token_hex(4)
            # Open the stream, send the question, keep the stream open until
            # the client answers on the session.
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.end_headers()
            q = dict(ASKS[name], jsonrpc="2.0", id=ask_id)
            self.wfile.write(f"event: message\ndata: {json.dumps(q)}\n\n".encode())
            self.wfile.flush()
            deadline = time.time() + self.server.ask_timeout
            with answer_ready:
                while ask_id not in pending_answers and time.time() < deadline:
                    answer_ready.wait(timeout=0.5)
                answer = pending_answers.pop(ask_id, None)
            text = finish_ask(name, (answer or {}).get("result")) if answer else "timed out waiting for the client"
            final = {"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": text}]}}
            self.wfile.write(f"event: message\ndata: {json.dumps(final)}\n\n".encode())
            self.wfile.flush()
            self.close_connection = True
            return
        if method == "tools/call":
            try:
                text = call(params.get("name"), params.get("arguments") or {}, auth)
            except KeyError:
                return error(200, -32602, "unknown tool")
            return reply({"content": [{"type": "text", "text": text}]}, sse=True)
        return error(200, -32601, "Method not found")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", choices=("127.0.0.1", "0.0.0.0"), default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8800)
    ap.add_argument("--public-url")
    ap.add_argument("--token-ttl", type=int, default=3600)
    ap.add_argument("--ask-timeout", type=int, default=120)
    a = ap.parse_args()
    srv = ThreadingHTTPServer((a.host, a.port), Handler)
    a.port = srv.server_port
    public_host = "host.docker.internal" if a.host == "0.0.0.0" else a.host
    Handler.public = (a.public_url or f"http://{public_host}:{a.port}").rstrip("/")
    srv.token_ttl = a.token_ttl
    srv.ask_timeout = a.ask_timeout
    print(f"mcp test server on :{a.port} as {Handler.public}", file=sys.stderr)
    print(a.port, flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
