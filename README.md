# mojo-stack-demo v2

v2 of the [mojo-stack-demo](https://github.com/lightofbaldr/mojo-stack-demo) site, rebuilt on top of the [baldr](https://github.com/lightofbaldr/baldr) Mojo bundle. The original was ~870 lines of `server.mojo` that hand-rolled sockets, routing, middleware, templates, JSON, and a TCP client to `mojo-gpuq`. v2 is ~280 lines that import all of that from baldr and only contains the routes + per-route state.

## Routes — same as v1

| Method | Path | Purpose | Notes |
|---|---|---|---|
| `GET` | `/`, `/index` | stack overview | |
| `GET` | `/chat` | two-pane chat demo | |
| `GET` | `/stats` | stats / metrics page | |
| `GET` | `/about` | project background | |
| `GET` | `/security` | security demo | |
| `GET` | `/static/*` | static-file mount | CSS, images, JS |
| `GET` | `/health` | JSON health probe | also reports queue backend |
| `POST` | `/api/chat/send` | form: `sender`, `body` | body ≤ 2 KiB, 1/s rate limit |
| `GET` | `/api/chat/messages` | JSON array of messages | |
| `GET` | `/api/stats` | JSON state snapshot | queue len, message count |
| `POST` | `/api/bench/bandwidth` | `?size=BYTES` | in-process H2D timing, 2/s rate limit |
| `POST` | `/api/security/scan` | Aho-Corasick scan | shell-execs `mojo-multimatch`; 5/s rate limit |

## Run

```bash
pixi install         # one-time
pixi run build       # → build/demo
./build/demo
```

Stop with `Ctrl-C`. State is in-memory only — restart wipes chat history.

Visit `http://localhost:8095/` (or `http://<host>:8095/` from LAN).

## Config — `.env`

```bash
HOST=0.0.0.0
PORT=8095
BALDR_QUEUE_BACKEND=auto   # cpu | auto | gpu
```

Real env vars beat the `.env` (standard dotenv semantics):

```bash
BALDR_QUEUE_BACKEND=cpu ./build/demo
```

## What changed from v1

| v1 | v2 |
|---|---|
| Hand-rolled socket accept loop (~50 lines) | `App.run(handler)` from baldr |
| Hand-rolled HTTP/1.1 parser | `baldr.request.parse_request` |
| Hand-rolled response builder | `baldr.response.Response.{html,json,redirect,text}` |
| Per-handler `_security_headers()` string | `apply_security_headers(resp)` middleware |
| TCP client to a separate `mojo-gpuq` server | `baldr.queue.Queue.local()` — in-process CPU or GPU |
| `RateLimits` struct + ad-hoc checks per route | `baldr.middleware.ratelimit.RateLimit` + `make_429()` |
| Custom MIME map, custom static dispatcher | `app.static(prefix, dir)` |
| Hand-rolled JSON escape helpers | `baldr.json.JsonValue` |
| Plain `print()` for access logs | `log_request(req, resp, t0)` |
| ~870 lines | ~280 lines |

Same external behavior; framework code disappears.

## Bandwidth bench

`POST /api/bench/bandwidth?size=N` times a single H2D push of N bytes through the current queue backend. With `BALDR_QUEUE_BACKEND=gpu` on DGX Spark, throughput is reported in MB/s; on `cpu` it measures the ring-buffer append (significantly faster but doesn't reflect device latency).

```bash
curl -X POST 'http://127.0.0.1:8095/api/bench/bandwidth?size=4194304'
# {"backend":"gpu","size_bytes":4194304,"elapsed_us":123,"throughput_mbps":32520}
```

## Security scan

`POST /api/security/scan` shell-execs `scripts/run_security_scan.sh`, which invokes the [`mojo-multimatch`](https://github.com/lightofbaldr/mojo-multimatch) Aho-Corasick GPU kernel via its compiled binaries and emits a JSON blob. v2's dispatcher pipes the JSON straight through to the client.

This deliberately keeps `mojo-multimatch` **outside** the baldr framework — it's its own OSS project with its own build, and the demo consumes it as a subprocess rather than dragging it into the bundle. Same pattern would work for any external Mojo binary you want to call.

Requires on the host:
- `/home/adam/Projects/mojo-multimatch/build/{mojo-multimatch,bench}` (the repo built)
- `/home/adam/Projects/mojo-multimatch/corpora/literals.txt` (default patterns file)
- A target file readable by the user running `./build/demo`

Result on Spark 2 (libwebkitgtk, 92.8 MB target, 80 patterns):

```json
{"ok":true,"patterns":80,"target_bytes":92853136,"matches":757,
 "scalar_per_scan_ms":385.94,"gpu_oneshot_per_scan_ms":7.53,
 "speedup_oneshot":51.27,"gpu_oneshot_mbps":12334.66, ...}
```

## License

Apache-2.0 (same as baldr and the original demo).
