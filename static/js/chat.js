/* chat.js — vanilla JS for the two-pane chat demo.
 *
 * The server doesn't currently return message *bodies* via /api/chat/messages
 * (TASKS lists IDs + lengths only; pulling bodies requires a CLAIM which
 * consumes the task — we don't want to consume them). So this client keeps
 * its own local mirror of every message it sees being sent by anyone, and
 * uses /api/chat/messages purely to discover new task IDs and trigger a
 * re-render. The bodies are stored in localStorage keyed by task ID so
 * both panes see the same content across the demo.
 */

// Bumped to v2 on 2026-05-18 so prior benchmark traffic is dropped from
// any browser that still has it cached. Old "stack-demo-chat-mirror"
// entries become orphaned in localStorage but the new code ignores them.
const LS_KEY = "stack-demo-chat-mirror-v2";

function loadMirror() {
  try { return JSON.parse(localStorage.getItem(LS_KEY) || "{}"); }
  catch { return {}; }
}
function saveMirror(m) {
  localStorage.setItem(LS_KEY, JSON.stringify(m));
}

let mirror = loadMirror();   // { taskId: { who, body, ts } }
let knownIds = new Set(Object.keys(mirror));

async function postMessage(sender, body) {
  const params = new URLSearchParams({ sender, body });
  const r = await fetch("/api/chat/send", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: params.toString(),
  });
  if (!r.ok) throw new Error("send failed: " + r.status);
  const j = await r.json();
  if (!j.ok) throw new Error(j.error || "send failed");

  // Locally mirror so both panes display the message immediately on next poll.
  const id = String(j.task_id);
  mirror[id] = { who: sender, body, ts: Date.now() };
  saveMirror(mirror);
  knownIds.add(id);
  return id;
}

async function pollMessages() {
  // We poll mostly to refresh the in-flight count seen by the Stats page;
  // we deliberately do NOT auto-create "system tombstone" rows for tasks
  // we don't have bodies for. That created a wall of "(message N · X B
  // on GPU)" rows whenever any prior session left tasks in the queue.
  // The chat displays only what this browser session pushed; cross-
  // browser body sync is a v0.0.2 mojo-gpuq feature (read-without-claim).
  try {
    const r = await fetch("/api/chat/messages");
    if (!r.ok) return;
    const tasks = await r.json();
    for (const t of tasks) knownIds.add(String(t.id));
  } catch {
    /* network blip; try again next tick */
  }
  render();
}

function render() {
  const ordered = Object.entries(mirror)
    .sort((a, b) => parseInt(a[0], 10) - parseInt(b[0], 10));

  for (const paneId of ["msgs-a", "msgs-b"]) {
    const el = document.getElementById(paneId);
    if (!el) continue;
    el.innerHTML = "";
    for (const [id, m] of ordered) {
      const div = document.createElement("div");
      div.className = "msg " + (m.who === "alice" ? "alice" : m.who === "bob" ? "bob" : "system");
      const who = document.createElement("span");
      who.className = "who";
      who.textContent = m.who + " · #" + id;
      const body = document.createTextNode(m.body);
      div.appendChild(who);
      div.appendChild(body);
      el.appendChild(div);
    }
    el.scrollTop = el.scrollHeight;
  }
}

document.querySelectorAll("form.composer").forEach(form => {
  form.addEventListener("submit", async e => {
    e.preventDefault();
    const sender = form.dataset.sender;
    const input = form.querySelector("input[name=body]");
    const body = input.value.trim();
    if (!body) return;
    input.value = "";
    try {
      await postMessage(sender, body);
      render();
    } catch (err) {
      console.error(err);
      input.value = body;
      alert("Send failed: " + err.message);
    }
  });
});

// Boot: render any cached state then start polling.
render();
pollMessages();
setInterval(pollMessages, 500);
