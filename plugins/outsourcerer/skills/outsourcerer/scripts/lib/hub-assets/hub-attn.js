/* hub-attn.js: what waits on you. The export gives every lane an `attention` (references/hub.md,
   "Attention"); this file puts lanes in bands, counts what waits on you in the tab title and on the
   favicon, sends an opt-in browser notification and handles the keys (n p 1-9 Enter ?). Served from
   /assets/hub-attn.js (script-src 'self'); hub.html calls window.OSRC_HUB_ATTN(ctx). No network. */
(function () {
  'use strict';
  const STUCK = ['approval', 'question', 'proof', 'review', 'stalled', 'limit'], BACK = ['ready', 'failed', 'finished'];
  const LABEL = { approval: 'approval held', question: 'question open', proof: 'proof stopped', review: 'review has no verdict',
    stalled: 'stalled after a nudge', limit: 'limit hit', ready: 'ready for review', failed: 'failed', finished: 'finished', working: 'working', waiting: 'not moving yet' };
  // Only what a person can answer waits on you (the export marks it ask: 'owner'). An agent that stopped, or that
  // asked its own lead session, is stuck: worth seeing, nothing to answer.
  const bandOf = (l) => (l.ask === 'owner' || (l.ask == null && l.attention === 'approval') ? 'you' : STUCK.includes(l.attention) ? 'stuck' : BACK.includes(l.attention) ? 'back' : 'work');
  // Everything that can wait: a board's tracks, plus the jobs under it that no track names (jobsWaiting).
  const all = (p) => (p.lanes || []).concat(p.jobsWaiting || []);
  // Two sessions on one card can both have a T1, so a lane's key names its session (same key as in hub-work.js).
  const keyOf = (p, l) => p.id + '--' + (l.orch && l.orch !== p.id ? l.orch + '--' : '') + l.id;
  const HEADLINE = 'something is waiting on you', STEADY_MS = 1000, NOTE_KEY = 'osrc-hub-notify';

  // Lanes move band only once their new band held for one more export (a flicker never reshuffles the page).
  // update() -> {count, fresh, moved}: waiting-on-you items now, the projects with an item that was not
  // waiting at the last export (empty on the first call: nothing is "new" on first load), and whether a lane changed band.
  function Tracker() {
    const st = {}; let gen = null, prev = null;
    function update(projects, openDecs) {
      const g = projects.map((p) => p.exported_at || 0).join(','); let moved = false;
      if (g !== gen) {
        gen = g; const live = {};
        projects.forEach((p) => all(p).forEach((l) => {
          const k = keyOf(p, l), b = bandOf(l), s = st[k]; live[k] = 1;
          if (!s) st[k] = { band: b, cand: null };
          else if (b === s.band) s.cand = null;
          else if (s.cand === b) { s.band = b; s.cand = null; moved = true; } else s.cand = b;
        }));
        Object.keys(st).forEach((k) => { if (!live[k]) delete st[k]; });
      }
      const items = {}, fresh = [];
      projects.forEach((p) => {
        all(p).forEach((l) => { if (band(p, l) === 'you') items['l:' + keyOf(p, l)] = p; });
        openDecs(p).forEach((d) => { items['d:' + (d.owner || p.id) + '--' + d.id] = p; });
      });
      if (prev) Object.keys(items).forEach((k) => { if (!prev[k] && !fresh.includes(items[k])) fresh.push(items[k]); });
      prev = items;
      return { count: Object.keys(items).length, fresh, moved };
    }
    const band = (p, l) => { const s = st[keyOf(p, l)]; return s ? s.band : bandOf(l); };
    return { update, band };
  }

  // Grouped, opt-in, only while the tab is hidden; project names and a fixed headline, never lane output.
  function noteText(fresh) {
    const names = fresh.map((p) => String(p.name || 'A project').replace(/\s+/g, ' ').slice(0, 60));
    return (names.length > 3 ? names.slice(0, 3).join(', ') + ' and ' + (names.length - 3) + ' more' : names.join(', ')) + ': ' + HEADLINE;
  }

  // A key acts on a card only once it has been on screen and unmoved for about a second.
  function Steady(now) {
    let s = null;
    return function steady(key, r, vh) {
      const t = now(), on = r && r.width > 0 && r.bottom > 0 && r.top < vh;
      if (!on) { s = null; return false; }
      if (!s || s.key !== key || Math.abs(s.x - r.left) > 1 || Math.abs(s.y - r.top) > 1) { s = { key, x: r.left, y: r.top, t }; return false; }
      return t - s.t >= STEADY_MS;
    };
  }
  const typing = (t) => !!t && (/^(INPUT|TEXTAREA|SELECT)$/.test(t.tagName || '') || t.isContentEditable);

  window.OSRC_HUB_ATTN = function (ctx) {
    const { el, openDecs } = ctx, doc = document, tr = Tracker(), steady = Steady(() => Date.now());
    const store = { get: () => { try { return localStorage.getItem(NOTE_KEY) === '1'; } catch (e) { return false; } },
      set: (v) => { try { localStorage.setItem(NOTE_KEY, v ? '1' : '0'); } catch (e) {} } };
    const title0 = doc.title, icon = doc.querySelector('link[rel="icon"]'), icon0 = icon ? icon.href : '';
    let target = null, help = null, shown = -1;

    function favicon(n) {
      if (!icon || (n > 0) === (shown > 0)) return; shown = n;
      if (!n) { icon.href = icon0; return; }
      const c = doc.createElement('canvas'); c.width = c.height = 64; const g = c.getContext && c.getContext('2d'); if (!g) return;
      g.font = '52px serif'; g.textBaseline = 'top'; g.fillText('\u{1FA84}', 4, 6);
      g.beginPath(); g.arc(50, 14, 12, 0, 2 * Math.PI); g.fillStyle = '#e5484d'; g.fill(); g.lineWidth = 3; g.strokeStyle = '#ffffff'; g.stroke();
      icon.href = c.toDataURL('image/png');
    }
    const inBand = (b) => (p) => all(p).filter((l) => tr.band(p, l) === b).length;
    window.OSRC_HUB_ATTN.needs = inBand('you');      // counted with the questions, everywhere
    window.OSRC_HUB_ATTN.stuck = inBand('stuck');    // said on its own, never added to what waits on you
    function refresh(projects) {
      // The number Home says: what a person can answer right now.
      const C = window.OSRC_HUB_CLEAN, fresh = (p) => openDecs(p).filter((d) => !(C && C.decOld && C.decOld(p, d)));
      const r = tr.update(projects, fresh), n = r.count;
      doc.title = n ? '(' + n + ') Mission Control' : title0; favicon(n);
      if (r.fresh.length && doc.hidden && store.get() && window.Notification && Notification.permission === 'granted') {
        try { new Notification('Mission Control', { body: noteText(r.fresh), tag: 'osrc-mc-waiting' }); } catch (e) {}
      }
      return r;
    }

    // A project with no board: plain counts of what waits and what came back, never a lane name.
    // Named tracks are drawn by hub-work.js.
    function bands(p, lanes) {
      const by = { you: [], stuck: [], back: [], work: [] }; lanes.forEach((l) => by[tr.band(p, l)].push(l));
      const sec = el('section', 'bands'); sec.append(el('h2', null, 'Agents')); const wrap = el('div', 'themes');
      const kinds = (list) => Object.entries(list.reduce((a, l) => { const k = LABEL[l.attention] || 'working'; a[k] = (a[k] || 0) + 1; return a; }, {})).map(([k, n]) => n + ' ' + (n === 1 ? k : k.replace(/^(approval|question|proof|limit)\b/, '$1s').replace(/^review has/, 'reviews have'))).join(', ');
      [['you', 'Waiting on you'], ['stuck', 'Stuck'], ['back', 'Back from work']].forEach(([k, t]) => {
        if (!by[k].length) return;
        const box = el('div', 'card theme band-' + k), h = el('h3'); h.append(el('span', null, t + ' (' + by[k].length + ')')); box.append(h, el('p', 'sub', kinds(by[k]))); wrap.appendChild(box);
      });
      sec.appendChild(wrap);
      if (by.work.length) sec.append(el('p', 'sub band-work', kinds(by.work).replace(/^(\d+) working/, (m, n) => n + (n === '1' ? ' agent working' : ' agents working'))));
      return sec;
    }

    // ---- keys ----
    const waits = () => [...doc.querySelectorAll('[data-wait]')];
    const cardOf = () => (target && waits().find((c) => c.dataset.wait === target)) || null;
    function move(d) {
      const all = waits(); if (!all.length) return;
      const i = all.findIndex((c) => c.dataset.wait === target), c = all[i < 0 ? (d > 0 ? 0 : all.length - 1) : (i + d + all.length) % all.length];
      const f = c.closest('details'); if (f) f.open = true;
      target = c.dataset.wait; c.focus({ preventScroll: true }); c.scrollIntoView({ block: 'center' });
    }
    const ready = (c) => !!c && steady(c.dataset.wait, c.getBoundingClientRect(), window.innerHeight);
    setInterval(() => { const c = cardOf(); if (c && !doc.hidden) ready(c); }, 200);   // keeps the "unmoved" clock running
    function toggleHelp() {
      if (help) { help.remove(); help = null; return; }
      help = el('div', 'card kb-help'); help.setAttribute('role', 'dialog'); help.setAttribute('aria-label', 'Keys');
      const ul = el('ul'); [['n / p', 'next or previous question'], ['1 - 9', 'pick an option on that question'], ['Enter', 'send the answer'], ['?', 'show or hide this']]
        .forEach(([k, t]) => { const li = el('li'); li.append(el('b', 'mono', k), document.createTextNode(' ' + t)); ul.append(li); });
      const nb = el('button', 'go', store.get() ? 'Turn off notifications' : 'Notify me when something starts waiting');
      nb.type = 'button';
      nb.addEventListener('click', () => {
        if (store.get()) { store.set(false); nb.textContent = 'Notify me when something starts waiting'; return; }
        if (!window.Notification) { nb.textContent = 'This browser has no notifications'; return; }
        Promise.resolve(Notification.requestPermission()).then((r) => { store.set(r === 'granted'); nb.textContent = r === 'granted' ? 'Turn off notifications' : 'Notifications are blocked for this page'; });
      });
      help.append(el('h3', null, 'Keys'), ul, el('p', 'sub', 'Only while the tab is in the background, and only the project name.'), nb);
      doc.body.appendChild(help);
    }
    function onKey(e) {
      if (e.key === 'Escape' && help) { toggleHelp(); e.preventDefault(); return; }
      if (e.ctrlKey || e.metaKey || e.altKey || e.isComposing || typing(e.target)) return;
      const k = e.key, c0 = e.target && e.target.closest ? e.target.closest('[data-wait]') : null;
      if (c0) target = c0.dataset.wait;
      if (k === '?') { toggleHelp(); e.preventDefault(); return; }
      if (k === 'n' || k === 'p') { move(k === 'n' ? 1 : -1); e.preventDefault(); return; }
      const c = cardOf(); if (!c) return;
      if (/^[1-9]$/.test(k)) { if (!ready(c)) return; const b = c.querySelectorAll('.opt')[Number(k) - 1]; if (b) { b.click(); e.preventDefault(); } return; }
      if (k === 'Enter' && e.target === c) { if (!ready(c)) return; const g = c.querySelector('.go'); if (g && !g.disabled) { g.click(); e.preventDefault(); } }
    }
    doc.addEventListener('keydown', onKey);
    return { refresh, bands, onKey, band: tr.band };
  };
  window.OSRC_HUB_ATTN.internals = { Tracker, Steady, noteText, bandOf, typing };
})();
