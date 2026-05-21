/* stats.js — vanilla JS dashboard + push-through benchmark.
 *
 * Polls /api/stats every 500 ms, displays each field, derives a
 * rolling ops/sec from changes in `tail` (which advances on every
 * write to the GPU device buffer). The benchmark button hammers
 * /api/chat/send with N requests at concurrency C and reports
 * round-trip throughput.
 */

const FIELDS = ["capacity", "tail", "queue_count", "queue_bytes", "kv_count"];
const ELS = Object.fromEntries(FIELDS.map(f => [f, document.getElementById("s-" + f.replace("_", "-"))]));
const OPS_EL = document.getElementById("s-ops");

let history = [];  // [{ t, tail }] rolling 5s

function fmt(n) {
  if (n >= 1e9) return (n / 1e9).toFixed(2) + " G";
  if (n >= 1e6) return (n / 1e6).toFixed(2) + " M";
  if (n >= 1e3) return (n / 1e3).toFixed(1) + " k";
  return String(n);
}

async function pollStats() {
  try {
    const r = await fetch("/api/stats");
    if (!r.ok) return;
    const s = await r.json();
    for (const f of FIELDS) {
      if (f in s && ELS[f]) ELS[f].textContent = fmt(s[f]);
    }

    // Derive ops/sec from tail movement over the last 5 s.
    const now = performance.now();
    history.push({ t: now, tail: s.tail });
    while (history.length > 1 && now - history[0].t > 5000) history.shift();
    if (history.length >= 2) {
      const oldest = history[0];
      const dt = (now - oldest.t) / 1000;
      const dbytes = s.tail - oldest.tail;
      // Approximate ops by dividing tail-delta by average payload size
      // (we don't know payload size from STATS alone; use 64 B as a
      // soft baseline for the rate display). Better metric in v2 once
      // we expose a counter directly.
      const opsHint = dbytes / 64 / dt;
      OPS_EL.textContent = opsHint > 0 ? fmt(opsHint) : "—";
    }
  } catch (e) { /* network blip; try again next tick */ }
}

pollStats();
setInterval(pollStats, 500);

/* ── benchmark ─────────────────────────────────────────────────────── */
const out = document.getElementById("bench-out");

async function runBench() {
  const n = Math.max(1, Math.min(2000, parseInt(document.getElementById("bench-n").value, 10) || 200));
  const c = Math.max(1, Math.min(64,   parseInt(document.getElementById("bench-c").value, 10) || 8));
  out.textContent = `running ${n} requests, concurrency ${c}…`;
  const payload = "x".repeat(200);

  const t0 = performance.now();
  let done = 0;
  let errors = 0;

  async function worker(slice) {
    for (let i = 0; i < slice; i++) {
      try {
        const body = new URLSearchParams({ sender: "bench", body: payload }).toString();
        const r = await fetch("/api/chat/send", {
          method: "POST",
          headers: { "Content-Type": "application/x-www-form-urlencoded" },
          body,
        });
        if (r.ok) done++; else errors++;
      } catch { errors++; }
    }
  }

  const per = Math.floor(n / c);
  const extra = n % c;
  const workers = [];
  for (let k = 0; k < c; k++) {
    workers.push(worker(per + (k < extra ? 1 : 0)));
  }
  await Promise.all(workers);

  const dt = (performance.now() - t0) / 1000;
  const rate = done / dt;
  out.textContent =
    `done: ${done}/${n} (errors: ${errors})\n` +
    `elapsed: ${dt.toFixed(3)} s\n` +
    `rate: ${rate.toFixed(0)} req/s\n` +
    `per-request: ${(1000 * dt / done).toFixed(2)} ms\n` +
    `concurrency: ${c}\n` +
    `\n` +
    `every request walked: browser → mojo-stack-demo (mojo-http) → TCP → mojo-gpuq → cuMemcpyHtoD_v2 → GPU memory`;
}

document.getElementById("bench-go").addEventListener("click", runBench);


/* ── bandwidth bench (single-shot, big transfer, HBM-bound) ─────────── */
const bwBtn    = document.getElementById("bw-go");
const bwMb     = document.getElementById("bw-mb");
const bwStatus = document.getElementById("bw-status");
const bwResult = document.getElementById("bw-result");
const bwLog    = document.getElementById("bw-log");

const bwCells = {
  size:     document.getElementById("bw-size"),
  h2d_ms:   document.getElementById("bw-h2d-ms"),
  h2d_gbps: document.getElementById("bw-h2d-gbps"),
  d2h_ms:   document.getElementById("bw-d2h-ms"),
  d2h_gbps: document.getElementById("bw-d2h-gbps"),
  rt_ms:    document.getElementById("bw-rt-ms"),
};

function fmtThroughput(bytesPerSec) {
  const gb = bytesPerSec / 1e9;
  if (gb >= 1) return gb.toFixed(2) + " GB/s";
  const mb = bytesPerSec / 1e6;
  return mb.toFixed(0) + " MB/s";
}
function fmtMs(ns) { return (ns / 1e6).toFixed(3) + " ms"; }
function fmtMiB(b) { return (b / (1024 * 1024)).toFixed(0) + " MiB"; }

async function runBwBench() {
  const mb = Math.max(1, Math.min(900, parseInt(bwMb.value, 10) || 100));
  bwBtn.disabled = true;
  bwStatus.textContent = `running ${mb} MiB H2D + D2H…`;
  bwLog.textContent = "POST /api/bench/bandwidth?mb=" + mb + " …";
  try {
    const r = await fetch("/api/bench/bandwidth?mb=" + mb, { method: "POST" });
    const j = await r.json();
    if (!j.ok) {
      bwStatus.textContent = "failed";
      bwLog.textContent = j.error || JSON.stringify(j);
      bwBtn.disabled = false;
      return;
    }
    const h2dBps = j.bytes / (j.h2d_ns / 1e9);
    const d2hBps = j.bytes / (j.d2h_ns / 1e9);

    bwCells.size.textContent     = fmtMiB(j.bytes);
    bwCells.h2d_ms.textContent   = fmtMs(j.h2d_ns);
    bwCells.h2d_gbps.textContent = fmtThroughput(h2dBps);
    bwCells.d2h_ms.textContent   = fmtMs(j.d2h_ns);
    bwCells.d2h_gbps.textContent = fmtThroughput(d2hBps);
    bwCells.rt_ms.textContent    = fmtMs(j.h2d_ns + j.d2h_ns);

    bwResult.style.display = "grid";
    bwStatus.textContent = "done";
    bwLog.textContent =
      `transfer size : ${j.bytes.toLocaleString()} bytes (${fmtMiB(j.bytes)})\n` +
      `H2D           : ${fmtMs(j.h2d_ns)}  →  ${fmtThroughput(h2dBps)}\n` +
      `D2H           : ${fmtMs(j.d2h_ns)}  →  ${fmtThroughput(d2hBps)}\n` +
      `round-trip    : ${fmtMs(j.h2d_ns + j.d2h_ns)}\n` +
      `\n` +
      `this is the same cuMemcpyHtoD_v2 / cuMemcpyDtoH_v2 the queue\n` +
      `uses on every PUSH / POP — measured here without TCP overhead.\n` +
      `compare to /security : same hardware, kernel-bound regime.`;
  } catch (e) {
    bwStatus.textContent = "failed";
    bwLog.textContent = "fetch error: " + e.message;
  }
  bwBtn.disabled = false;
}

bwBtn.addEventListener("click", runBwBench);
