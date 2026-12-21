/* Mission Control Home: what changed while you were away. Keeps a small snapshot of what you last saw in this
   browser, and after 30 minutes without you says the difference in a few lines. Served from
   /assets/hub-away.js (script-src 'self'). No network, nothing leaves the browser. */
(function () {
  'use strict';
  const KEY = 'mc-seen', AWAY = 30 * 60000, HERE = 5 * 60000, MAX = 4;
  const stage = (l) => (window.OSRC_HUB_STAGE ? window.OSRC_HUB_STAGE(l) : '');

  function snap(projects) {
    const o = {}; projects.forEach((p) => { o[p.id] = { s: p.status || '', p: typeof p.pct === 'number' && isFinite(p.pct) ? p.pct : null, d: (p.lanes || []).filter((l) => stage(l) === 'done').length }; });
    return o;
  }
  // diff(before, projects) -> [{p, text}], biggest news first. Only what moved forward, in words a person would use.
  function diff(was, projects) {
    const now = snap(projects), out = [];
    projects.forEach((p) => {
      const a = was[p.id], b = now[p.id], bits = []; let rank = 0;
      if (!a) { if (p.status !== 'shipped') out.push({ p, rank: 1, text: 'started' }); return; }
      if (b.s === 'shipped' && a.s !== 'shipped') { bits.push('shipped'); rank = 3; }
      else if (a.p != null && b.p != null && b.p > a.p) { bits.push(a.p + '% to ' + b.p + '%'); rank = 1; }
      if (b.d > a.d) { bits.push((b.d - a.d) + (b.d - a.d === 1 ? ' track finished' : ' tracks finished')); rank = Math.max(rank, 2); }
      if (bits.length) out.push({ p, rank, text: bits.join(', ') });
    });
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
      const sec = el('section', 'away'), h = el('div', 'away-h'); sec.setAttribute('aria-label', 'While you were away');
      const b = el('button', 'hcact', 'Got it'); b.type = 'button'; b.id = 'away-ok';
      b.addEventListener('click', () => { st.base = null; st.baseAt = 0; save(); ctx.render(); });
      h.append(el('h2', null, 'While you were away'), el('span', 'away-t', 'Last ' + ctx.ageSpan((now() - st.baseAt) / 60000)), b);
      const ul = el('ul'); xs.slice(0, MAX).forEach((x) => {
        const li = el('li'), k = nameInto(el('button', 'pt-name'), x.p.name, el); k.type = 'button'; k.id = 'away-' + x.p.id; k.addEventListener('click', () => ctx.go(x.p.id));
        li.append(k, el('span', null, x.text)); ul.append(li);
      });
      sec.append(h, ul); if (xs.length > MAX) sec.append(el('p', 'sub', 'and ' + (xs.length - MAX) + ' more projects moved'));
      return sec;
    }
    return { tick, view };
  };
  window.OSRC_HUB_AWAY.internals = { snap, diff };
})();
