/* Mission Control decision cards: the answer form and its drafts, moved out of hub.html so the
   page stays under the 1,000-line rule. Served by `hub serve` from /assets/hub-decide.js (script-src 'self').
   hub.html calls window.OSRC_HUB_DECIDE(ctx) and gets back decCard(), busy() and capture().
   Drafts live in `forms`, keyed <project>--<decision> (choice, note, status line, textarea height + scroll), and
   outlive every re-render: polls, snapshots and trips to Home never wipe a half-typed answer. */
(function () {
  window.OSRC_HUB_DECIDE = function (ctx) {
    const { el, ic, tags } = ctx;
    const forms = {};
    const span = (min) => (min < 60 ? Math.max(1, Math.floor(min)) + ' min' : min < 2880 ? Math.floor(min / 60) + ' h' : Math.floor(min / 1440) + ' days');
    let saving = 0;

    // Before main is rebuilt: keep each textarea's resized height and scroll position.
    function capture(main) {
      main.querySelectorAll('textarea[data-k]').forEach((t) => { const f = forms[t.dataset.k]; if (f) { f.h = t.style.height; f.top = t.scrollTop; } });
    }

    function past(d) {
      const list = Array.isArray(d.history) ? d.history.filter((x) => x && x.q) : [];
      if (!list.length) return null;
      const box = el('details', 'card-tools');
      box.append(el('summary', null, 'Earlier versions (' + list.length + ')'));
      list.slice().reverse().forEach((x) => {
        const at = Date.parse(x.askedAt), row = el('div');
        row.append(el('strong', null, x.q));
        if (Number.isFinite(at)) row.append(el('p', 'mono', new Date(at).toLocaleString()));
        if (x.why) row.append(el('p', null, x.why));
        if (x.rec) row.append(el('p', null, 'Earlier pick: ' + x.rec));
        if (x.answer || x.note) row.append(el('p', null, 'Earlier answer: ' + [x.answer, x.note].filter(Boolean).join(' ')));
        else if (x.doneAt) row.append(el('p', null, 'Closed'));
        box.append(row);
      });
      return box;
    }

    function controls(p, d, f) {
      const asleep = !!d.snooze && Date.parse(d.snooze.until) > Date.now();
      const box = el(asleep ? 'div' : 'details', 'card-tools');
      const msg = el('span', 'saved', f.receipt || ''); msg.setAttribute('aria-live', 'polite');
      const buttons = [];
      function button(text, action, value) {
        const b = el('button', null, text); b.type = 'button'; buttons.push(b);
        b.addEventListener('click', async () => {
          const v = value && value();
          if (action === 'snooze' && !v) { msg.textContent = 'Choose a future time.'; return; }
          if (action === 'feedback' && !v) { msg.textContent = 'Type a suggestion first.'; return; }
          saving++; buttons.forEach((x) => { x.disabled = true; });
          msg.textContent = 'Saving…'; msg.classList.remove('err');
          try {
            await ctx.db.card({ owner: d.owner || p.id, id: d.id, q: d.q, revision: d.revision || null, action, value: v });
            f.receipt = action === 'feedback' ? 'Saved for this agent to read on its next report.' : '';
            if (action === 'feedback') { f.feedback = ''; feedback.value = ''; }
            msg.textContent = f.receipt;
          } catch (e) {
            msg.classList.add('err'); msg.textContent = 'Could not confirm. Refresh and try again.';
          } finally {
            saving--; buttons.forEach((x) => { x.disabled = false; }); ctx.flush(!box.isConnected);
          }
        });
        return b;
      }
      if (asleep) {
        const until = new Date(d.snooze.until).toLocaleString();
        box.append(el('p', null, (d.snooze.event ? 'Back at the next report or by ' : 'Back at ') + until),
          button('Bring back now', 'wake'), msg);
        return box;
      }
      box.open = !!f.expanded;
      box.addEventListener('toggle', () => { f.expanded = box.open; });
      box.append(el('summary', null, 'Snooze or give feedback'));
      const times = el('div', 'actions'), time = el('input');
      time.type = 'datetime-local'; time.setAttribute('aria-label', 'Bring back at local time');
      time.value = f.until || ''; time.addEventListener('input', () => { f.until = time.value; });
      times.append(time, button('Snooze', 'snooze', () => {
        const ms = Date.parse(time.value); return ms > Date.now() ? new Date(ms).toISOString() : '';
      }), button('Until next report (24 h max)', 'snooze', () => 'report'));
      const notes = el('div', 'actions'), feedback = el('input');
      feedback.type = 'text'; feedback.maxLength = 500; feedback.value = f.feedback || '';
      feedback.placeholder = 'Explain, shorter, less often…'; feedback.setAttribute('aria-label', 'Feedback for this agent');
      feedback.addEventListener('input', () => { f.feedback = feedback.value; });
      notes.append(feedback, button('Save feedback', 'feedback', () => feedback.value.trim()));
      box.append(times, el('p', null, 'Feedback stays with this agent and leaves the question open.'), notes, msg);
      return box;
    }

    function reminder(p, d) {
      const c = el('div', 'card dec');
      c.append(el('strong', null, p.name || p.id), el('span', 'q', d.q));
      if (ctx.db && ctx.db.card) c.append(controls(p, d, {}));
      return c;
    }

    function decCard(p, d) {
      const db = ctx.db;
      // Ids carry the owning session: two sessions' D1 on one merged card stay distinct (focus, deep links).
      const o = (d.owner || p.id) + '-' + d.id, c = el('div', 'card dec'); c.id = 'dec-' + o;
      c.dataset.wait = 'd:' + (d.owner || p.id) + '--' + d.id; c.tabIndex = -1;   // n / p / 1-9 / Enter (hub-attn.js)
      c.append(tags(d), el('span', 'q', d.q));
      // A card stands on its own: what this is about, the orchestrator's pick, how long it waits.
      if (d.why) c.append(el('p', 'dwhy', d.why));
      if (d.rec) { const r = el('p', 'drec'); r.append(el('b', null, 'My pick: '), document.createTextNode(String(d.rec).replace(/^\s*(my|our|the) (pick|recommendation)( is|:)\s*/i, ''))); c.append(r); }
      if (!d.why && !d.rec && !(d.options || []).length) c.append(el('p', 'dwhy', 'This question came without background. Ask ' + (p.name || 'that session') + ' what it needs, or answer below.'));
      const dsi = window.OSRC_HUB_CLEAN && window.OSRC_HUB_CLEAN.decStale ? window.OSRC_HUB_CLEAN.decStale(p, d) : null;
      const asked = Date.parse(d.askedAt || ''), mins = isNaN(asked) ? -1 : Math.round((Date.now() - asked) / 60000);
      const meta = [d.when ? (/^(before|by|after|now|today|when|once|at|on|until)\b/i.test(d.when) ? 'Needed ' : 'Needed by ') + d.when : '', mins >= 0 && !(dsi && !d.confirmedAt) ? 'Asked ' + (mins < 60 ? mins + ' min' : mins < 2880 ? Math.floor(mins / 60) + ' h' : Math.floor(mins / 1440) + ' days') + ' ago' : ''].filter(Boolean).join(' · ');
      if (meta) c.append(el('span', 'mono', meta));
      if (d.mainWait) return c;
      if (d.left) {
        const ago = d.leftAt ? ' ' + span((Date.now() / 1000 - d.leftAt) / 60) + ' ago' : '';
        c.classList.add('stale');
        c.append(el('p', 'dec-stale', d.left === 'ended' ? 'Its session ended' + ago + ', so nobody is waiting for this answer.'
          : 'You wrote in its chat' + ago + ', after it asked this, so it is probably settled. It comes back if the session asks again.'));
        if (d.left === 'ended') { const was = past(d); if (was) c.append(was); return c; }
      }
      if (dsi && !d.left) { c.classList.add('stale'); c.append(el('p', 'dec-stale', dsi.text)); }
      const a = el('div', 'ans'); const opts = el('div', 'opts');
      const version = d.revision || d.q, draft = (d.owner || p.id) + '--' + d.id;
      if (forms[draft] && forms[draft].version !== version) delete forms[draft];
      const key = (d.owner || p.id) + '--' + d.id, f = forms[key] || (forms[key] = { version, choice: '', note: '', msg: '', err: false }); f.btns = [];
      // No options but a short pick: the pick itself is the button, so a yes never needs typing.
      const pick = String(d.rec || '').replace(/^\s*(my|our|the) (pick|recommendation)( is|:)\s*/i, '').trim();
      const choices = (d.options || []).length ? d.options : pick && pick.length <= 80 ? [pick] : [];
      choices.forEach((opt, i) => {
        const b = el('button', 'opt', opt); b.type = 'button'; b.id = 'opt-' + o + '-' + i; b.setAttribute('aria-pressed', String(opt === f.choice));
        b.addEventListener('click', () => { f.choice = f.choice === opt ? '' : opt; f.btns.forEach((x) => x.setAttribute('aria-pressed', String(x.textContent === f.choice))); sync(); });
        f.btns.push(b); opts.appendChild(b);
      });
      const ta = document.createElement('textarea'); ta.id = 'note-' + o; ta.placeholder = 'Anything to add, or your own answer'; ta.setAttribute('aria-label', 'Note'); ta.setAttribute('dir', 'auto');
      ta.dataset.k = key; ta.value = f.note; if (f.h) ta.style.height = f.h; if (f.top) requestAnimationFrame(() => { ta.scrollTop = f.top; });
      const go2 = el('button', 'go'); go2.append(ic('send'), document.createTextNode('Send answer')); go2.type = 'button'; go2.id = 'send-' + o;
      const st = el('span', 'saved'); st.setAttribute('aria-live', 'polite');
      const sync = () => { go2.disabled = !db || (!f.choice && !ta.value.trim()); };
      const say = (m, err) => { f.msg = m; f.err = !!err; st.textContent = m; st.classList.toggle('err', !!err); };
      ta.addEventListener('input', () => { f.note = ta.value; sync(); }); sync(); say(f.msg, f.err);
      if (!db) st.textContent = 'Answering works when you are signed in on claude.ai.';
      go2.addEventListener('click', async () => {
        go2.disabled = true; say('Saving…'); saving++;   // renders hold while a send is in flight
        try {
          await db.doc('answers/' + (d.owner || p.id) + '--' + d.id).set({ project: d.owner || p.id, decision: d.id, question: d.q, revision: d.revision || null, choice: f.choice, note: ta.value.trim(), at: new Date().toISOString() });
          say('Saved. Its session reads it at its next check.'); delete forms[key];
        } catch (e) { say(e && e.timeout ? 'Not sent, try again' : 'Not saved: ' + ((e && e.message) || 'try again'), true); sync(); }
        finally { saving--; ctx.flush(!c.isConnected); }   // navigated away mid-send: re-render so the live card shows the outcome
      });
      a.append(opts, ta, go2, st); c.appendChild(a);
      const previous = past(d); if (previous) c.append(previous);
      if (db && db.card) c.append(controls(p, d, f));
      return c;
    }

    return { decCard, reminder, past, capture, busy: () => saving > 0 };
  };
})();
