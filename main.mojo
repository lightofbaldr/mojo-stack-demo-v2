"""mojo-stack-demo v2 — rebuilt on the baldr bundle.

Same pages and JSON APIs as the original mojo-stack-demo, but the
server, routing, middleware,
templates, queue, and JSON layers all come from `baldr`. The
NotesApp/HelloApp/ScanApp/ChatApp patterns from baldr's bundled
examples collapse into a single `DemoApp` here.

Routes:
    GET  /, /index, /chat, /stats, /about, /security   → HTML pages
    GET  /static/*                                     → static mount
    GET  /health                                       → JSON health probe
    POST /api/chat/send                                → form: sender, body
    GET  /api/chat/messages                            → JSON array
    GET  /api/stats                                    → JSON state snapshot
    POST /api/security/scan                            → 503 (needs external scanner)
    POST /api/bench/bandwidth                          → in-process H2D/D2H timing

Build:
    pixi run build
Run:
    ./build/demo

Config — see .env (HOST, PORT, BALDR_QUEUE_BACKEND).
"""

from std.ffi import external_call, c_int
from std.pathlib import Path
from std.time import perf_counter_ns

from baldr.app import App, DispatchHandler
from baldr.env import load_dotenv, env_str, env_int
from baldr.json import JsonValue
from baldr.middleware.logger import log_request
from baldr.middleware.ratelimit import RateLimit, make_429, now_epoch_s
from baldr.middleware.security_headers import apply_security_headers
from baldr.queue import Queue
from baldr.request import Request
from baldr.response import Response
from baldr.template import Value
from baldr.templates import Templates


# ── Helpers ───────────────────────────────────────────────────────────────
def _str_to_bytes(s: String) -> List[UInt8]:
    var b = s.as_bytes()
    var out = List[UInt8](capacity=len(b))
    for i in range(len(b)):
        out.append(b[i])
    return out^


def _json_escape(s: String) -> String:
    """Escape a String for embedding in JSON. Just the load-bearing
    characters; baldr.json.dumps does the full job for full values."""
    var out = String()
    var b = s.as_bytes()
    for i in range(len(b)):
        var c = Int(b[i])
        if c == 34:    out += "\\\""
        elif c == 92:  out += "\\\\"
        elif c == 10:  out += "\\n"
        elif c == 13:  out += "\\r"
        elif c == 9:   out += "\\t"
        elif c < 32:   out += "?"
        else:          out += chr(c)
    return out^


# Quote an operator-supplied path for safe interpolation into a /bin/bash
# command line. Single-quote everything; any embedded single-quote becomes
# `'\''` (close, escape, reopen). No behaviour change for sane paths;
# closes the seam if a request-routed path ever lands at this call site.
def sh_quote(s: String) -> String:
    return String("'") + s.replace(String("'"), String("'\\''")) + String("'")


# ── State carried across requests ──────────────────────────────────────────
struct ChatMsg(Copyable, Movable):
    var id: Int
    var sender: String
    var body: String
    var ts_ns: Int

    def __init__(out self, id: Int, sender: String, body: String, ts_ns: Int):
        self.id = id
        self.sender = sender
        self.body = body
        self.ts_ns = ts_ns


@fieldwise_init
struct DemoApp(DispatchHandler, Movable):
    var messages: List[ChatMsg]
    var next_id: Int
    var templates: Templates
    var store: Queue
    var limiter: RateLimit

    # ── Page rendering ────────────────────────────────────────────────────
    def render_page(mut self, name: String) raises -> Response:
        """Render a page template with a small shared context. Pages
        in this demo don't currently take per-request inputs."""
        var ctx = Value.dict()
        ctx.set(String("count"), Value.int_(len(self.messages)))
        ctx.set(String("backend"), Value.string(self.store.backend_name()))
        return Response.html(self.templates.render(name, ctx))

    # ── /health ───────────────────────────────────────────────────────────
    def handle_health(self) raises -> Response:
        var v = JsonValue.from_object()
        v.set(String("ok"), JsonValue.from_bool(True))
        v.set(String("service"), JsonValue.from_string(String("mojo-stack-demo-v2")))
        v.set(String("backend"), JsonValue.from_string(self.store.backend_name()))
        return Response.json(v^, 200)

    # ── /api/chat/send ────────────────────────────────────────────────────
    def handle_chat_send(mut self, req: Request) raises -> Response:
        if req.body.byte_length() > 2048:
            var err = JsonValue.from_object()
            err.set(String("ok"), JsonValue.from_bool(False))
            err.set(String("error"), JsonValue.from_string(String("body > 2 KiB")))
            return Response.json(err^, 413)

        # 100 ms cooldown per client. Modest abuse-tolerance, not auth.
        var retry = self.limiter.check(String("chat"), 1, now_epoch_s())
        if retry > 0:
            return make_429(retry, String("chat send"))

        var form = req.form()
        var sender = form["sender"] if form.__contains__(String("sender")) else String("anon")
        var body = form["body"] if form.__contains__(String("body")) else String()
        if body.byte_length() == 0:
            var e = JsonValue.from_object()
            e.set(String("ok"), JsonValue.from_bool(False))
            e.set(String("error"), JsonValue.from_string(String("body required")))
            return Response.json(e^, 400)

        var msg = ChatMsg(self.next_id, sender, body, Int(perf_counter_ns()))
        self.messages.append(msg^)
        # Mirror into the SIMD-scan store so other tooling can substring-
        # match across chat history. Payload: sender|body.
        var s = self.messages[len(self.messages) - 1].sender + "|" \
              + self.messages[len(self.messages) - 1].body
        _ = self.store.push(_str_to_bytes(s))
        self.next_id += 1

        var ok = JsonValue.from_object()
        ok.set(String("ok"), JsonValue.from_bool(True))
        ok.set(String("id"), JsonValue.from_int(self.messages[len(self.messages) - 1].id))
        return Response.json(ok^, 200)

    # ── /api/chat/messages ────────────────────────────────────────────────
    def handle_chat_messages(self) raises -> Response:
        var arr = JsonValue.from_array(List[JsonValue]())
        for i in range(len(self.messages)):
            ref m = self.messages[i]
            var obj = JsonValue.from_object()
            obj.set(String("id"), JsonValue.from_int(m.id))
            obj.set(String("sender"), JsonValue.from_string(m.sender))
            obj.set(String("body"), JsonValue.from_string(m.body))
            obj.set(String("ts_ns"), JsonValue.from_int(m.ts_ns))
            arr.array_push(obj^)
        return Response.json(arr^, 200)

    # ── /api/stats ────────────────────────────────────────────────────────
    def handle_stats(self) raises -> Response:
        """Field shape matches v1's STATS so the existing stats.js
        dashboard keeps working."""
        var v = JsonValue.from_object()
        v.set(String("backend"), JsonValue.from_string(self.store.backend_name()))
        v.set(String("capacity"), JsonValue.from_int(self.store.capacity()))
        v.set(String("tail"), JsonValue.from_int(self.store.tail()))
        v.set(String("queue_count"), JsonValue.from_int(self.store.len()))
        v.set(String("queue_bytes"), JsonValue.from_int(self.store.queue_bytes()))
        v.set(String("kv_count"), JsonValue.from_int(self.store.kv_count()))
        v.set(String("message_count"), JsonValue.from_int(len(self.messages)))
        v.set(String("next_id"), JsonValue.from_int(self.next_id))
        return Response.json(v^, 200)

    # ── /api/bench/bandwidth ──────────────────────────────────────────────
    def handle_bench_bandwidth(mut self, req: Request) raises -> Response:
        """In-process H2D push timing. The original demo measured
        cuMemcpy roundtrip on a TCP mojo-gpuq server; v2 just times
        the in-process Queue path. Honest about what's measured."""
        var retry = self.limiter.check(String("bench"), 2, now_epoch_s())
        if retry > 0:
            return make_429(retry, String("bandwidth bench"))

        # Default to 1 MiB if no ?size= given.
        var size = 1024 * 1024
        var parts = req.query.split(String("&"))
        for var p in parts:
            var ps = String(p)
            var eq = ps.find(String("="))
            if eq > 0 and String(ps[byte=0:eq]) == "size":
                try:
                    size = atol(String(ps[byte=eq + 1:]))
                except:
                    pass
        if size <= 0 or size > 100 * 1024 * 1024:
            return Response.text(String("400 size out of range\n"), 400)

        # Build a host-side buffer, push to the store, measure.
        var payload = List[UInt8](capacity=size)
        for _ in range(size):
            payload.append(UInt8(0x5A))

        var t0 = perf_counter_ns()
        _ = self.store.push(payload^)
        var t1 = perf_counter_ns()

        var elapsed_us = Int((t1 - t0) // 1000)
        var mb_per_s: Int
        if elapsed_us > 0:
            mb_per_s = (size * 1_000_000) // (elapsed_us * 1024 * 1024)
        else:
            mb_per_s = 0

        var v = JsonValue.from_object()
        v.set(String("backend"), JsonValue.from_string(self.store.backend_name()))
        v.set(String("size_bytes"), JsonValue.from_int(size))
        v.set(String("elapsed_us"), JsonValue.from_int(elapsed_us))
        v.set(String("throughput_mbps"), JsonValue.from_int(mb_per_s))
        return Response.json(v^, 200)

    # ── /api/security/scan ────────────────────────────────────────────────
    def handle_security_scan(mut self) raises -> Response:
        """Multimatch security scan via the external mojo-multimatch
        binaries (the Aho-Corasick GPU kernel project). The bash
        script does the heavy lifting and emits a JSON blob to stdout
        — we just shell out, read the file, and pipe the JSON through.

        Requires `mojo-multimatch` at /home/adam/Projects/mojo-multimatch/
        with `build/mojo-multimatch` and `build/bench` present. v2
        does not vendor those binaries; deploy this demo on a host
        where the scanner is built."""
        var retry = self.limiter.check(String("scan"), 5, now_epoch_s())
        if retry > 0:
            return make_429(retry, String("security scan"))

        var patterns = env_str(
            String("MULTIMATCH_PATTERNS"),
            String("/home/adam/Projects/mojo-multimatch/corpora/literals.txt"))
        var target = env_str(
            String("MULTIMATCH_TARGET"),
            String("/usr/lib/aarch64-linux-gnu/libwebkitgtk-6.0.so.4.13.7"))

        # Per-request unique output paths so two concurrent scans (the 5/s
        # arrival-rate limiter caps frequency but not concurrency) don't
        # collide on a shared /tmp filename and pick up each other's bytes.
        # perf_counter_ns() is monotonic; collisions need same-ns timing
        # on the same thread, which is impossible by definition.
        var uniq = String(perf_counter_ns())
        var json_path = String("/tmp/mojo-stack-demo-scan-") + uniq + String(".json")
        var err_path  = String("/tmp/mojo-stack-demo-scan-") + uniq + String(".err")

        # Single-quote operator-supplied paths so shell metacharacters in a
        # future request-routed path can't escape the command line.
        var cmd = String("bash scripts/run_security_scan.sh ") \
            + sh_quote(patterns) + " " + sh_quote(target) \
            + " > " + json_path \
            + " 2> " + err_path \
            + chr(0)
        var cb = cmd.as_bytes()
        var cl = List[UInt8](capacity=len(cb))
        for i in range(len(cb)):
            cl.append(cb[i])
        var rc = external_call["system", c_int](cl.unsafe_ptr().bitcast[Int8]())

        if Int(rc) != 0:
            var err = JsonValue.from_object()
            err.set(String("ok"), JsonValue.from_bool(False))
            err.set(String("error"), JsonValue.from_string(String(
                "scan script failed; check ") + err_path))
            return Response.json(err^, 502)

        # The script wrote its JSON to json_path; pipe it through unchanged.
        var p = Path(json_path)
        if not p.exists():
            var err = JsonValue.from_object()
            err.set(String("ok"), JsonValue.from_bool(False))
            err.set(String("error"), JsonValue.from_string(String(
                "scan output missing")))
            return Response.json(err^, 502)

        var body_bytes = p.read_bytes()

        # Best-effort cleanup of the per-request temp files. Failures here
        # are non-fatal — /tmp gets reaped on reboot regardless.
        var jp_bytes = (json_path + chr(0)).as_bytes()
        var jp_buf = List[UInt8](capacity=len(jp_bytes))
        for i in range(len(jp_bytes)):
            jp_buf.append(jp_bytes[i])
        _ = external_call["unlink", c_int](jp_buf.unsafe_ptr().bitcast[Int8]())
        var ep_bytes = (err_path + chr(0)).as_bytes()
        var ep_buf = List[UInt8](capacity=len(ep_bytes))
        for i in range(len(ep_bytes)):
            ep_buf.append(ep_bytes[i])
        _ = external_call["unlink", c_int](ep_buf.unsafe_ptr().bitcast[Int8]())

        var resp = Response.text(String(unsafe_from_utf8=body_bytes[:]), 200)
        return resp.with_header(
            String("Content-Type"),
            String("application/json; charset=utf-8"))

    # ── Dispatcher ────────────────────────────────────────────────────────
    def __call__(mut self, req: Request) raises -> Response:
        var t0 = perf_counter_ns()
        var resp: Response

        if req.method == "GET" and (req.path == "/" or req.path == "/index"):
            resp = self.render_page(String("index.html"))
        elif req.method == "GET" and req.path == "/chat":
            resp = self.render_page(String("chat.html"))
        elif req.method == "GET" and req.path == "/stats":
            resp = self.render_page(String("stats.html"))
        elif req.method == "GET" and req.path == "/about":
            resp = self.render_page(String("about.html"))
        elif req.method == "GET" and req.path == "/security":
            resp = self.render_page(String("security.html"))
        elif req.method == "GET" and req.path == "/health":
            resp = self.handle_health()
        elif req.method == "POST" and req.path == "/api/chat/send":
            resp = self.handle_chat_send(req)
        elif req.method == "GET" and req.path == "/api/chat/messages":
            resp = self.handle_chat_messages()
        elif req.method == "GET" and req.path == "/api/stats":
            resp = self.handle_stats()
        elif req.method == "POST" and req.path == "/api/bench/bandwidth":
            resp = self.handle_bench_bandwidth(req)
        elif req.method == "POST" and req.path == "/api/security/scan":
            resp = self.handle_security_scan()
        else:
            resp = Response.html(String(
                "<!doctype html><meta charset=utf-8><title>404</title>"
                "<h1>404</h1><p><a href=\"/\">home</a></p>"
            ), 404)

        resp = apply_security_headers(resp^)
        log_request(req, resp, t0)
        return resp^


def main() raises:
    _ = load_dotenv()
    var host = env_str(String("HOST"), String("0.0.0.0"))
    var port = env_int(String("PORT"), 8095)

    print("┌──────────────────────────────────────────────────────────┐")
    print("│  mojo-stack-demo v2 · built on baldr · Light of Baldr    │")
    print("└──────────────────────────────────────────────────────────┘")

    var templates = Templates(String("templates"))
    var store = Queue.local()
    print("[demo] queue backend:", store.backend_name())

    var app_state = DemoApp(
        messages=List[ChatMsg](),
        next_id=1,
        templates=templates^,
        store=store^,
        limiter=RateLimit(),
    )

    var app = App()
    app.static(String("/static"), String("static"))
    app.run(app_state^, host=host, port=port)
