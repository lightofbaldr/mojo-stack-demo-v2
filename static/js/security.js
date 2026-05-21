/* security.js — drives the "Run scan" button on /security.
 *
 * Calls POST /api/security/scan which shells out on Spark 2 to
 * mojo-multimatch (count) + mojo-multimatch-bench (timing, warm CUDA
 * context, 3 reps). The scan itself takes ~1-2 seconds wall-clock
 * because we run scalar+GPU back to back; the GPU per-scan number
 * inside that is ~8 ms.
 */

const btn = document.getElementById("sec-go");
const status = document.getElementById("sec-status");
const log = document.getElementById("sec-log");
const result = document.getElementById("sec-result");

const cells = {
  patterns:    document.getElementById("sec-patterns"),
  bytes:       document.getElementById("sec-bytes"),
  matches:     document.getElementById("sec-matches"),
  scalar_ms:   document.getElementById("sec-scalar-ms"),
  gpu_os_ms:   document.getElementById("sec-gpu-os-ms"),
  speedup:     document.getElementById("sec-speedup"),
  scalar_mbps: document.getElementById("sec-scalar-mbps"),
  gpu_os_mbps: document.getElementById("sec-gpu-os-mbps"),
  gpu_pr_mbps: document.getElementById("sec-gpu-pr-mbps"),
};

function fmtMs(v)   { return v.toFixed(2) + " ms"; }
function fmtMbps(v) {
  if (v >= 1000) return (v / 1000).toFixed(2) + " GB/s";
  return v.toFixed(0) + " MB/s";
}
function fmtBytes(b) {
  if (b >= 1e9) return (b / 1e9).toFixed(2) + " GB";
  if (b >= 1e6) return (b / 1e6).toFixed(1) + " MB";
  if (b >= 1e3) return (b / 1e3).toFixed(1) + " kB";
  return b + " B";
}

async function runScan() {
  btn.disabled = true;
  status.textContent = "running… (scalar 3-rep pass takes ~1.2 s on the GB10)";
  log.textContent = "POST /api/security/scan …";

  const t0 = performance.now();
  let body;
  try {
    const r = await fetch("/api/security/scan", { method: "POST" });
    body = await r.json();
  } catch (e) {
    status.textContent = "failed";
    log.textContent = "fetch error: " + e.message;
    btn.disabled = false;
    return;
  }
  const wall = (performance.now() - t0) / 1000;

  if (!body.ok) {
    status.textContent = "scan reported error";
    log.textContent = body.error || JSON.stringify(body, null, 2);
    btn.disabled = false;
    return;
  }

  cells.patterns.textContent    = body.patterns;
  cells.bytes.textContent       = fmtBytes(body.target_bytes);
  cells.matches.textContent     = body.matches.toLocaleString();
  cells.scalar_ms.textContent   = fmtMs(body.scalar_per_scan_ms);
  cells.gpu_os_ms.textContent   = fmtMs(body.gpu_oneshot_per_scan_ms);
  cells.speedup.textContent     = body.speedup_oneshot.toFixed(1) + "×";
  cells.scalar_mbps.textContent = fmtMbps(body.scalar_mbps);
  cells.gpu_os_mbps.textContent = fmtMbps(body.gpu_oneshot_mbps);
  cells.gpu_pr_mbps.textContent = fmtMbps(body.gpu_persistent_mbps);

  result.style.display = "grid";
  status.textContent = `done · scan + bench took ${wall.toFixed(2)} s wall-clock`;
  log.textContent =
    `target          : 93 MB system shared library (libwebkitgtk-6.0.so.4.13.7)\n` +
    `patterns        : ${body.patterns} known-malware-signature literals\n` +
    `matches         : ${body.matches.toLocaleString()} hits\n` +
    `scalar fallback : ${fmtMs(body.scalar_per_scan_ms)} per scan  → ${fmtMbps(body.scalar_mbps)}\n` +
    `gpu (one-shot)  : ${fmtMs(body.gpu_oneshot_per_scan_ms)} per scan  → ${fmtMbps(body.gpu_oneshot_mbps)}\n` +
    `gpu (persistent): ${fmtMs(body.gpu_persistent_per_scan_ms)} per scan  → ${fmtMbps(body.gpu_persistent_mbps)}\n` +
    `speedup vs scalar (one-shot persistent): ${body.speedup_oneshot.toFixed(1)}× / ${body.speedup_persistent.toFixed(1)}×\n` +
    `\n` +
    `every byte of the 93 MB target was scanned ${body.patterns} times in parallel\n` +
    `→ ${(body.target_bytes * body.patterns / 1e9).toFixed(2)} billion pattern-byte comparisons\n` +
    `→ executed in ${fmtMs(body.gpu_oneshot_per_scan_ms)} on the same GB10 hosting this site`;

  btn.disabled = false;
}

btn.addEventListener("click", runScan);
