/* Mission Control Home: what changed while you were away. Keeps a small snapshot of what you last saw in this
   browser, and after 30 minutes without you says the difference in a few lines. Served from
   /assets/hub-away.js (script-src 'self'). No network, nothing leaves the browser. */
(function () {
  'use strict';
  const KEY = 'mc-seen', AWAY = 30 * 60000, HERE = 5 * 60000, MAX = 4;
  const stage = (l) => (window.OSRC_HUB_STAGE ? window.OSRC_HUB_STAGE(l) : '');

  // Store identities only. Notes and question text stay out of browser storage.
  function snap(views) {
    const out = {};
    for (const { p, open, stuck, done, closed } of views) {
      const ids = xs => xs.map(x => [x.owner || x.orch || '', x.id, x.revision || ''].join('/'));
      out[p.id] = { s: closed ? 'shipped' : 'open', d: done, q: ids(open),
        failed: ids(stuck.filter(l => stage(l) === 'failed')), stuck: ids(stuck.filter(l => stage(l) !== 'failed')) };
    }
    return out;
  }
  function diff(was, views) {
    const now = snap(views), out = [];
    for (const { p } of views) {
      const a = was[p.id] || {}, b = now[p.id];
      const added = k => b[k].filter(id => !(a[k] || []).includes(id)).length;
      const line = (rank, n, one, many) => { if (n > 0) out.push({ p, rank, text: n + ' ' + (n === 1 ? one : many) }); };
      line(4, added('q'), 'new question', 'new questions');
      line(3, added('failed'), 'task failed', 'tasks failed');
      line(2, added('stuck'), 'task stuck', 'tasks stuck');
      if (b.s === 'shipped' && a.s !== 'shipped') out.push({ p, rank: 1, text: 'shipped' });
      else line(1, b.d - (a.d || 0), 'task finished', 'tasks finished');
    }
    return out.sort((x, y) => y.rank - x.rank);
  }

  window.OSRC_HUB_AWAY = function (ctx) {
    const { el, nameInto } = ctx, now = () => Date.now();
    let st = null, active = now();
    const load = () => { if (st) return st; try { st = JSON.parse(localStorage.getItem(KEY) || 'null'); } catch (e) {} return (st = st && typeof st === 'object' && st.seen ? st : { at: 0, seen: null, base: null, baseAt: 0 }); };
    const save = () => { try { localStorage.setItem(KEY, JSON.stringify(st)); } catch (e) {} };

    // Called on every update. Someone is here when the tab is visible and was touched in the last 5 minutes.
    function tick(projects) {
      if (!projects.length) return; load();
      if (document.hidden || now() - active > HERE) return;
      if (st.seen && now() - st.at > AWAY && !st.base) { st.base = st.seen; st.baseAt = st.at; }   // back after a while; an unread summary keeps its older start
      st.seen = snap(projects); st.at = now(); save();
    }
    ['pointerdown', 'pointermove', 'keydown', 'wheel', 'visibilitychange'].forEach((t) => document.addEventListener(t, () => {
      if (document.hidden) return; const gap = now() - active; active = now(); if (gap > AWAY) ctx.render();
    }, { passive: true }));

    function view(projects) {
      if (!load().base) return null;
      const xs = diff(st.base, projects); if (!xs.length) return null;
      const sec = el('section', 'away'), h = el('div', 'away-h'); sec.setAttribute('aria-label', 'Since you left');
      const b = el('button', 'hcact', 'Got it'); b.type = 'button'; b.id = 'away-ok';
      b.addEventListener('click', () => { st.base = null; st.baseAt = 0; save(); ctx.render(); });
      h.append(el('h2', null, 'Since you left'), b);
      const ul = el('ul'); xs.slice(0, MAX).forEach((x) => {
        const li = el('li'), k = nameInto(el('button', 'pt-name'), window.OSRC_HUB_VIEW.plain(x.p.name), el); k.type = 'button'; k.id = 'away-' + x.rank + '-' + x.p.id; k.addEventListener('click', () => ctx.go(x.p.id));
        li.append(k, el('span', null, x.text)); ul.append(li);
      });
      sec.append(h, ul);
      return sec;
    }
    return { tick, view };
  };
  window.OSRC_HUB_AWAY.internals = { snap, diff };
})();
