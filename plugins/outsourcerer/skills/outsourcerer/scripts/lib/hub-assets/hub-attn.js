/* Count only answerable questions. Keep opt-in notifications and keyboard navigation in sync. */
(function () {
  'use strict';
  const HEADLINE = 'a question is open', STEADY_MS = 1000, NOTE_KEY = 'osrc-hub-notify';
  function Tracker() {
    let prev;
    function update(projects, openDecs) {
      const items = new Map(), fresh = new Set();
      for (const p of projects) for (const d of openDecs(p)) {
        const key = [d.owner || p.id, d.id, d.revision || d.q].join('/');
        items.set(key, p);
        if (prev && !prev.has(key)) fresh.add(p);
      }
      prev = items;
      return { count: items.size, fresh: [...fresh] };
    }
    return { update };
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
    function refresh(projects) {
      const r = tr.update(projects, openDecs), n = r.count;
      doc.title = n ? '(' + n + ') Mission Control' : title0; favicon(n);
      if (r.fresh.length && doc.hidden && store.get() && window.Notification && Notification.permission === 'granted') {
        try { new Notification('Mission Control', { body: noteText(r.fresh), tag: 'osrc-mc-waiting' }); } catch (e) {}
      }
      return r;
    }

    // ---- keys ----
    const waits = () => [...doc.querySelectorAll('[data-wait]')];
    const cardOf = () => (target && waits().find((c) => c.dataset.wait === target)) || null;
    function move(d) {
      const all = waits(); if (!all.length) return;
      const i = all.findIndex((c) => c.dataset.wait === target), c = all[i < 0 ? (d > 0 ? 0 : all.length - 1) : (i + d + all.length) % all.length];
      const fold = c.closest('details'); if (fold) fold.open = true;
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
      if (k === 'Enter' && e.target === c) { if (!ready(c)) return; const g = c.querySelector('.go'); if (g && !g.disabled && !c.querySelector('.ans')?.hidden) { g.click(); e.preventDefault(); } }
    }
    doc.addEventListener('keydown', onKey);
    return { refresh, onKey };
  };
  window.OSRC_HUB_ATTN.internals = { Tracker, Steady, noteText, typing };
})();
