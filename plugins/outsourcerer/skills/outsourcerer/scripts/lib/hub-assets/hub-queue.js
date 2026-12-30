/* Mission Control Home: the question queue and the project rows. Served from /assets/hub-queue.js
   (script-src 'self'); hub-home.js calls window.OSRC_HUB_QUEUE(ctx, h). Each question appears once, in one
   queue, and is answered in place. Folds keep their state across re-renders and reloads. No network. */
(function () {
  'use strict';
  // A fold the user set stays set: the page is rebuilt on every update, so its state cannot live in the DOM.
  // Memory first, so a browser that blocks storage still folds.
  const mem = {};
  window.OSRC_HUB_FOLD = {
    get(k, def) { if (k in mem) return mem[k]; try { const v = localStorage.getItem(k); return v == null ? !!def : v === '1'; } catch (e) { return !!def; } },
    set(k, v) { mem[k] = !!v; try { localStorage.setItem(k, v ? '1' : '0'); } catch (e) {} },
    // The one fold of the page. Its whole header row is the button, and the header stays at the top of the window
    // while its content scrolls, so a long fold closes from anywhere; closing brings the header back into view.
    // (the header has an id so keyboard focus survives the redraw)
    make(id, key, label, body, def, el, ic) {
      const det = el('details', 'mc-fold'), s = el('summary'), ch = ic('chevron-right'), F = window.OSRC_HUB_FOLD;
      det.id = id; s.id = id + '-head'; det.open = F.get(key, def); ch.setAttribute('class', 'chev'); s.append(ch, el('span', null, label)); det.append(s, body);
      // Drawing a fold open fires toggle too: only a change is the user's choice, so a default can still move on.
      det.addEventListener('toggle', () => { if (det.open !== F.get(key, def)) F.set(key, det.open); if (!det.open && det.getBoundingClientRect && det.getBoundingClientRect().top < 0) det.scrollIntoView({ block: 'start' }); });
      return det;
    },
  };

  window.OSRC_HUB_QUEUE = function (ctx, h) {
    const { el, ic, openDecs } = ctx, F = window.OSRC_HUB_FOLD;
    const TOP = 3;   // the rest stay one tap away
    const opened = {};   // the reader's own choice per question; until then the first one is open
    const keyOf = ({ p, d }) => (d.owner || p.id) + '-' + d.id;

    function split(projects) {
      const now = [], older = [];
      projects.forEach((p) => openDecs(p).forEach((d) => {
        if (!h.decOld(p, d)) now.push({ p, d }); else if (!h.over(p)) older.push({ p, d });   // a finished project keeps its old questions on its own page
      }));
      return { now: now.sort(h.cmpDec), older: older.sort(h.cmpDec) };
    }

    function age(d) {
      const t = Date.parse(d.askedAt || ''); if (isNaN(t)) return '';
      return h.ageSpan((Date.now() - t) / 60000);
    }

    function item(x, isOpen) {
      const { p, d } = x, k = keyOf(x), li = el('li', 'qitem' + (isOpen ? ' is-open' : ''));
      const b = el('button', 'qrow'); b.type = 'button'; b.id = 'tp-' + k; b.setAttribute('aria-expanded', String(isOpen));
      if (!isOpen) b.dataset.wait = 'd:' + (d.owner || p.id) + '--' + d.id;   // n / p reach a closed question too
      const t = el('span', 'qt'); t.append(h.nameInto(el('span', 'qp'), p.name, el), el('span', 'qq', d.q || d.short));
      const a = age(d), old = !isOpen && (!a || d.confirmedAt) && h.decStale(p, d); if (old) t.append(el('span', 'tp-stale', old.text));   // the age on the right already says it
      const m = el('span', 'qm'); if (d.weight === 'Critical') m.append(ctx.pri(d.weight)); if (a) m.append(el('span', 'qa', a));
      const ch = ic('chevron-right'); ch.setAttribute('class', 'chev');
      b.append(t, m, ch); li.append(b);
      b.addEventListener('click', () => {
        // Only the clicked question moves: closing another one above it would pull the page from under the pointer.
        const at = b.getBoundingClientRect().top; opened[k] = !isOpen; h.render();
        const n = document.getElementById('tp-' + k); if (!n) return;
        n.focus({ preventScroll: true }); window.scrollBy({ top: n.getBoundingClientRect().top - at, behavior: 'instant' });
      });
      if (isOpen) {
        const body = el('div', 'qbody'); const c = ctx.decCard && ctx.decCard(p, d); if (c) body.append(c);
        const o = el('button', 'pt-more', 'Open '); o.append(h.nameInto(el('span'), p.name, el)); o.type = 'button'; o.id = 'tpo-' + k; o.addEventListener('click', () => ctx.go(p.id, k)); body.append(o);
        li.append(body);
      }
      return li;
    }

    function fold(id, key, label, body, def) {
      return F.make(id, key, label, body, def, el, ic);
    }

    function queue(q, title) {
      const all = q.now.concat(q.older); if (!all.length) return null;
      const first = q.now.length ? keyOf(q.now[0]) : '', isOpen = (k) => (k in opened ? opened[k] : k === first);
      if (first && !(first in opened)) opened[first] = true;   // it stays open when a more urgent one arrives above it
      const list = (xs) => { const ul = el('ul', 'qlist'); xs.forEach((x) => ul.append(item(x, isOpen(keyOf(x))))); return ul; };
      const sec = el('section', 'toppri queue' + (q.now.length ? '' : ' calm'));
      if (q.now.length) { const t = el('h2', null, title); t.id = 'tp-h'; sec.setAttribute('aria-labelledby', 'tp-h'); sec.append(t, list(q.now.slice(0, TOP)));
        if (q.now.length > TOP) sec.append(fold('more-fold', 'mc-more-open', (q.now.length - TOP) + ' more' + (q.now.length - TOP === 1 ? ' question' : ' questions'), list(q.now.slice(TOP)), false)); }
      if (q.older.length) sec.append(fold('older-fold', 'mc-older-open', q.older.length + (q.older.length === 1 ? ' older question, probably settled' : ' older questions, probably settled'), list(q.older), false));
      return sec;
    }

    // One project, one row. Same columns on every row, so progress and freshness read straight down.
    function row(p) {
      const n = h.agents(p), ds = openDecs(p).filter((d) => !h.decOld(p, d)).length, shipped = p.status === 'shipped', gone = !n && !shipped && (p.life === 'left' || p.life === 'closed');
      const r = el('article', 'prow' + (n ? ' live' : '')); r.id = 'tile-' + p.id;
      const main = el('div', 'pr-main'), nm = h.nameInto(el('button', 'pt-name'), p.name, el); nm.type = 'button'; nm.id = 'ptn-' + p.id;
      nm.addEventListener('click', (e) => { e.stopPropagation(); ctx.go(p.id); });
      const AT = window.OSRC_HUB_ATTN, ns = shipped || gone || !AT || !AT.stuck ? 0 : AT.stuck(p), na = shipped || !AT || !AT.needs ? 0 : AT.needs(p);
      const head = el('div', 'pr-head'), id = el('div', 'pr-id'); head.append(id); id.append(el('span', 'dot ' + (ds + na ? 'waiting' : n ? 'ok' : ns ? 'out' : shipped ? 'shipped' : p.status || 'building')), nm);   // same dot as the sidebar
      if (ds) head.append(el('span', 'pr-q', ds + (ds === 1 ? ' question' : ' questions')));
      if (na) head.append(el('span', 'pr-q', na + (na === 1 ? ' approval' : ' approvals')));
      if (ns) head.append(el('span', 'pr-stuck', ns + ' stuck'));
      main.append(head);
      if (p.tagline) main.append(el('p', 'pt-tag', p.tagline));
      if (p.movedOn) main.append(el('p', 'pt-tag', 'Working on something newer than its last report.'));
      if (p.next && !shipped && !gone && !h.cardStale(p)) { const x = el('p', 'pt-next'); x.append(el('b', null, 'Next'), el('span', null, p.next)); main.append(x); }
      h.notes(p).forEach((x) => main.append(x));
      const side = el('div', 'pr-side');
      const top = el('div', 'pr-top'); top.append(el('span', 'pr-st', p.exportError ? 'Could not be read' : n ? n + (n === 1 ? ' agent working' : ' agents working') : shipped ? 'Shipped' : gone ? 'Ended ' + h.endedAgo(p) : p.status === 'paused' ? 'Paused' : 'Nobody working'));
      if (h.hasPct(p) && !(shipped && p.pct < 100)) top.append(el('span', 'pct', p.pct + '%'));   // shipped at 73% says two things at once
      side.append(top); if (h.hasPct(p) && !shipped) side.append(h.bar(p));
      if (shipped && n) main.append(el('p', 'pt-tag', 'Shipped, and a session is working on it again.'));
      const st = gone || p.movedOn || (shipped && n) ? null : h.stamp(p), se = shipped || gone || h.cardStale(p) ? '' : h.shipEta(p.eta);   // an old estimate is not an estimate
      if (se) side.append(el('span', 'pr-eta', se)); if (st) side.append(st);
      r.append(main, side); r.addEventListener('click', () => ctx.go(p.id));
      return r;
    }
    const rows = (ps) => { const w = el('div', 'prows'); ps.forEach((p) => w.append(row(p))); return w; };

    // Sessions that work on something no project here covers.
    function sessions(xs) {
      const w = el('div', 'prows');
      xs.forEach((s) => {
        const r = el('article', 'prow live is-session'), main = el('div', 'pr-main'), head = el('div', 'pr-head'), side = el('div', 'pr-side');
        const id = el('div', 'pr-id'); id.append(el('span', 'dot ok'), h.nameInto(el('span', 'pt-name'), s.title || s.name || 'Unnamed session', el)); head.append(id); main.append(head);
        const min = s.activeAt ? (Date.now() / 1000 - s.activeAt) / 60 : -1;
        side.append(el('span', 'pr-st', s.model || 'Working'));
        if (min >= 0) side.append(el('span', 'lst', min < 1 ? 'Active now' : 'Active ' + h.ageSpan(min) + ' ago'));
        r.append(main, side); w.append(r);
      });
      return w;
    }

    return { split, queue, rows, sessions, fold };
  };
})();
