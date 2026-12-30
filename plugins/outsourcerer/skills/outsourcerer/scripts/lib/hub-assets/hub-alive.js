// Project reads establish liveness. Answer and plan requests have their own feedback.
(function () {
  'use strict';
  if (window.OSRC_HUB_ALIVE) return;
  if (window.claude && window.claude.use) return;   // artifact mode reads the artifact db, not this hub
  const now = () => (typeof window.OSRC_HUB_ALIVE_NOW === 'function' ? window.OSRC_HUB_ALIVE_NOW() : Date.now());
  const T0 = Date.now();
  const S = { lastGood: 0, err: '', dead: false, pending: new Map(), seq: 0, projects: [], exportedAt: 0 };
  const hhmm = (ms) => { const d = new Date(ms); return String(d.getHours()).padStart(2, '0') + ':' + String(d.getMinutes()).padStart(2, '0'); };
  const ago = (ms) => { const s = Math.max(0, Math.round(ms / 1000)); if (s < 60) return s + 's'; const m = Math.round(s / 60); return m < 60 ? m + ' min' : m < 1440 ? Math.floor(m / 60) + ' h' : Math.floor(m / 1440) + (m < 2880 ? ' day' : ' days'); };
  const isApi = (u) => { try { const x = new URL(typeof u === 'string' ? u : (u && u.url) || '', location.href); return x.origin === location.origin && x.pathname === '/api/projects'; } catch (e) { return false; } };

  const realFetch = window.fetch ? window.fetch.bind(window) : null;
  if (realFetch) {
    window.fetch = function (input, init) {
      if (!isApi(input) || (init?.method || input?.method || 'GET') !== 'GET') return realFetch(input, init);
      const id = ++S.seq; S.pending.set(id, now());
      const done = () => { S.pending.delete(id); paint(); };
      return realFetch(input, init).then((r) => {
        done();
        if (id < S.seq) return r;
        if (r.status === 401 || r.status === 403) { S.dead = true; S.err = 'HTTP ' + r.status; paint(); return r; }
        if (!r.ok) { S.err = 'Mission Control answered HTTP ' + r.status; paint(); return r; }
        r.clone().json().then(j => {
          if (id !== S.seq || j?.starting) return;
          if (!Array.isArray(j?.projects)) throw Error('No project data');
          S.dead = false; S.err = ''; S.lastGood = now();
          S.projects = j.projects; S.exportedAt = (j.generated_at || j.exported_at || 0) * 1000;
          S.exportErr = j.export_error ? String(j.export_error) : '';
          S.errSince = (j.export_error_since || 0) * 1000; S.warming = j.warming === true;
          paint();
        }).catch(() => {
          if (id === S.seq) { S.err = 'Could not read project data'; paint(); }
        });
        return r;
      }, (e) => {
        done();
        if (id < S.seq) throw e;
        S.err = (e && e.name === 'AbortError') ? 'no answer within 15 s' : 'cannot reach Mission Control (' + ((e && e.message) || 'network error') + ')';
        paint(); throw e;
      });
    };
  }

  let bar = null, line = null;
  function build() {
    if (bar || !document.body) return;

    bar = document.createElement('div'); bar.id = 'osrc-alive'; bar.setAttribute('role', 'status'); bar.setAttribute('aria-live', 'polite');
    line = document.createElement('div'); line.className = 'al-line';
    bar.append(line);
    document.body.insertBefore(bar, document.body.firstChild);
    // The sidebar and open folds sit under this line, not behind it: they read its height.
    const size = () => { const r = document.documentElement; if (r && r.style && r.style.setProperty) r.style.setProperty('--alive-h', (bar.offsetHeight || 0) + 'px'); };
    size(); if (window.ResizeObserver) new ResizeObserver(size).observe(bar);
  }

  function oldKey() { try { return sessionStorage.getItem('osrc-hub-t') || ''; } catch (e) { return ''; } }
  function reopen(note) {
    note.textContent = 'Reopening…';
    return realFetch('/reopen', { method: 'POST', headers: { 'X-Hub-Old-Token': oldKey() } })
      .then((r) => r.json().then((j) => ({ r, j })))
      .then(({ r, j }) => { if (r.ok && j && typeof j.url === 'string' && j.url.indexOf('/?t=') === 0) { location.href = j.url; } else { note.textContent = (j && j.text) || 'Run outsourcerer mc to open the current Mission Control.'; } })
      .catch(() => { note.textContent = 'Mission Control is not answering. Run outsourcerer mc.'; });
  }
  // The main pane carries the explanation and the one Reopen button; re-added after any re-render.
  function mainReopen() {
    const main = document.getElementById('main') || document.getElementById('welcome');
    if (!main || main.querySelector('.al-reopen')) return;
    const box = document.createElement('div'); box.className = 'al-reopen';
    const btn = document.createElement('button'); btn.type = 'button'; btn.textContent = 'Reopen';
    const note = document.createElement('span'); note.className = 'al-note';
    btn.addEventListener('click', () => reopen(note));
    box.append(btn, note); main.appendChild(box);
  }

  function setLoadingText(h, p) {   // main pane only: the rail and the strip keep their one line
    const w = document.getElementById('welcome');
    if (w && w.querySelector('h1')) { w.querySelector('h1').textContent = h; const q = w.querySelector('p'); if (q) q.textContent = p; }
  }


  function paint() {
    build(); if (!bar) return;
    const t = now(); let slow = 0;
    S.pending.forEach((t0) => { slow = Math.max(slow, t - t0); });
    const good = S.lastGood ? 'last good data ' + ago(t - S.lastGood) + ' ago' : 'no data yet';
    let text, cls = '';
    if (S.dead) { text = 'Not live (' + S.err + ')'; cls = 'al-warn'; }
    else if (S.err) { text = 'Not live: ' + S.err + ' · ' + good; cls = 'al-warn'; }
    else if (S.exportErr) { text = 'Not live: export failing since ' + hhmm(S.errSince || t) + ' (' + S.exportErr.split('\n')[0].slice(0, 140) + ')' + (S.exportedAt ? ' · project data from ' + ago(t - S.exportedAt) + ' ago' : ''); cls = 'al-warn'; }
    else if (S.warming) { text = 'Starting: showing the last saved state' + (S.exportedAt ? ' from ' + ago(t - S.exportedAt) + ' ago' : '') + ' until the first export finishes'; cls = 'al-slow'; }
    else if (slow >= 10000) { text = 'Waiting for Mission Control (' + ago(slow) + ') · ' + good; cls = 'al-slow'; }
    else if (S.lastGood) { text = S.exportedAt && t - S.exportedAt > 300000 ? 'Live · data from ' + ago(t - S.exportedAt) + ' ago' : 'Live · updated ' + ago(t - S.lastGood) + ' ago'; }
    else if (!S.seq && Date.now() - T0 > 3000) { text = 'Not live: this tab has no key. Run "outsourcerer mc" to open the current Mission Control'; cls = 'al-warn'; }
    else text = 'Connecting to Mission Control…';
    bar.className = cls;
    line.textContent = '';
    const tx = document.createElement('span'); tx.className = 'al-text';
    tx.textContent = window.OSRC_HUB_VIEW?.plain(text) || text;
    line.append(tx);
    const head = document.getElementById('main')?.querySelector('h1');
    if (head && head.dataset && S.lastGood) {
      if (S.err || S.exportErr) {
        if (!head.dataset.original) head.dataset.original = head.textContent;
        const message = 'Not connected. Showing ' + hhmm(S.exportedAt || S.lastGood);
        if (head.textContent !== message) head.textContent = message;
        if (!S.dead && !document.getElementById('retry-load')) {
          const retry = document.createElement('button');
          retry.id = 'retry-load'; retry.textContent = 'Try again';
          retry.addEventListener('click', () => window.OSRC_HUB_RETRY?.());
          head.after(retry);
        }
      } else if (head.dataset.original) {
        head.textContent = head.dataset.original;
        delete head.dataset.original;
        document.getElementById('retry-load')?.remove();
      }
    }
    if (!S.dead) document.getElementById('main')?.querySelector('.al-reopen')?.remove();
    if (S.dead) { setLoadingText('This tab is from an older Mission Control', 'Its key no longer opens the data. Press Reopen, or run "outsourcerer mc".'); mainReopen(); }
    else if (S.err && !S.lastGood) setLoadingText('Mission Control is not answering', S.err + '. Run "outsourcerer mc" to start or reopen it.');
  }

  window.OSRC_HUB_ALIVE = { state: S, paint, reopen };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', paint); else paint();
  setInterval(paint, 1000);
})();
