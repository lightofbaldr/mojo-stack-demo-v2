async function mimirGo() {
  const q = document.getElementById('q').value.trim().toLowerCase();
  const res = document.getElementById('res');
  res.innerHTML = '';
  if (!q) return;
  try {
    const r = await fetch('/api/mimir/search?q=' + encodeURIComponent(q));
    const d = await r.json();
    if (!d.results || !d.results.length) {
      res.innerHTML = '<p class="note">no match for &ldquo;' + q + '&rdquo; in the index.</p>';
      return;
    }
    const top = parseFloat(d.results[0].score) || 1;
    for (const h of d.results) {
      const s = parseFloat(h.score);
      const pct = Math.max(0, Math.min(100, (s / top) * 100));
      res.insertAdjacentHTML('beforeend',
        '<div class="hit"><span class="word">' + h.word + '</span>' +
        '<span class="bar"><i style="width:' + pct + '%"></i></span>' +
        '<span class="sc">' + s.toFixed(3) + '</span></div>');
    }
  } catch (e) {
    res.innerHTML = '<p class="note">error: ' + e + '</p>';
  }
}
document.addEventListener('DOMContentLoaded', function () {
  const b = document.getElementById('go');
  if (b) b.addEventListener('click', mimirGo);
  const q = document.getElementById('q');
  if (q) q.addEventListener('keydown', function (e) { if (e.key === 'Enter') mimirGo(); });
});
