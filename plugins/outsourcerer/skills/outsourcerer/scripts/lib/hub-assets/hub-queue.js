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

  window.OSRC_HUB_QUEUE = function (ctx) {
    const { el, ic, answerOf, decCard } = ctx, V = window.OSRC_HUB_VIEW;
    function fold(key, label, body) {
      return window.OSRC_HUB_FOLD.make(key, key, label, body, false, el, ic);
    }
    function decisions(main, views, home) {
      const questions = views.flatMap(({ p, open }) => open.map(d => ({ p, d }))).sort(V.order);
      const sent = views.flatMap(({ p }) => (p.decisions || []).filter(d => {
        const a = answerOf(p, d);
        return a && !a.deliveredAt && !a.readAt && !d.closedBy && ctx.canWrite !== false;
      }).map(d => ({ p, d })));
      if (questions.length || sent.length) {
        const sec = el('section', 'queue');
        sec.append(el('h2', '', home ? 'Your decisions' : 'Decide'));
        const list = rows => {
          const box = el('div', 'qlist');
          for (const { p, d } of rows) box.append(decCard(p, d));
          return box;
        };
        const cap = home ? 3 : questions.length;
        sec.append(list(questions.slice(0, cap).concat(sent).sort(V.order)));
        if (questions.length > cap) sec.append(fold('more-questions', 'Show ' + (questions.length - cap) + ' more', list(questions.slice(cap))));
        main.append(sec);
      }
      const reminders = ctx.reminders(views.map(v => v.p));
      if (reminders) main.append(reminders);
    }
    function past(main, p) {
      const seen = new Set(), list = el('div');
      for (const d of p.decisions || []) {
        const a = answerOf(p, d);
        if (!d.q || (d.status !== 'done' && !a) || (a && !a.deliveredAt && !a.readAt && !d.closedBy && ctx.canWrite !== false)) continue;
        const text = [a?.choice, a?.note].filter(Boolean).join(' · ') || d.answer || d.a;
        const key = JSON.stringify([d.q, text]);
        if (seen.has(key)) continue;
        seen.add(key);
        const row = el('div', 'past'), at = a?.at || d.answeredAt || d.doneAt;
        row.append(el('strong', '', d.q), el('p', '', (text ? 'You chose: ' + text : 'Closed by the session, no answer recorded') +
          (V.ms(at) ? ' · ' + V.date(at) : '')));
        const prior = ctx.past(d);
        if (prior) row.append(prior);
        list.append(row);
      }
      if (seen.size) main.append(fold('past-' + p.id, 'Your past decisions', list));
    }
    return { decisions, past, fold };
  };
})();
