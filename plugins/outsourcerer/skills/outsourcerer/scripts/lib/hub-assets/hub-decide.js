/* Mission Control decision cards: the answer form and its drafts, moved out of hub.html so the
   page stays under the 1,000-line rule. Served by `hub serve` from /assets/hub-decide.js (script-src 'self').
   hub.html calls window.OSRC_HUB_DECIDE(ctx) and gets back decCard(), busy() and capture().
   Drafts live in `forms`, keyed <project>--<decision> (choice, note, status line, textarea height + scroll), and
   outlive every re-render: polls, snapshots and trips to Home never wipe a half-typed answer. */
(function () {
  window.OSRC_HUB_DECIDE = function (ctx) {
    const { el, ic, tags } = ctx;
    const forms = {};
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
      const V = window.OSRC_HUB_VIEW;
      const version = JSON.stringify([d.revision, d.q]), key = (d.owner || p.id) + '--' + d.id;
      if (forms[key] && forms[key].version !== version) delete forms[key];
      const sent = ctx.answerOf?.(p, d);
      const f = forms[key] ||= { version, choice: sent?.choice || '', note: sent?.note || '' };
      if (sent && !f.changing) {
        delete c.dataset.wait;
        c.className = 'sent';
        const change = el('button', '', 'Change');
        change.addEventListener('click', () => {
          f.choice = sent.choice || ''; f.note = sent.note || '';
          f.changing = f.open = true; ctx.flush(true);
        });
        c.append(el('strong', '', d.q), el('span', '', 'Sent: ' + [sent.choice, sent.note].filter(Boolean).join(' · ')), change);
        return c;
      }
      const title = el('button', 'q', d.q);
      title.id = 'tp-' + o;
      const risk = V?.irreversible(d) ? 'Cannot be undone' : { paid: 'Costs money', publish: 'Public release' }[d.risk];
      const meta = el('div', 'meta');
      if (ctx.home) {
        const project = el('button', 'text-link', p.name);
        project.addEventListener('click', () => ctx.go(p.id, o));
        meta.append(project);
      }
      const age = V?.age(d.askedAt);
      if (age) meta.append(el('span', '', 'Asked ' + age));
      if (risk) meta.append(el('strong', '', risk));
      const opts = el('div', 'opts'), body = el('div', 'ans');
      const reveal = open => {
        f.open = open;
        body.hidden = !open;
        title.setAttribute('aria-expanded', String(open));
      };
      title.addEventListener('click', () => reveal(!f.open));
      reveal(!!f.open);
      c.append(title, meta, opts, body);
      const info = [d.weight && d.weight + ' priority', ...(Array.isArray(d.affects) ? d.affects : []), d.when && 'Needed ' + d.when].filter(Boolean);
      if (info.length) body.append(el('p', 'meta', info.join(' · ')));
      if (d.why) body.append(el('p', 'dwhy', d.why));
      const pick = String(d.rec || '').replace(/^\s*(my|our|the) (pick|recommendation)( is|:)\s*/i, '').trim();
      if (pick) body.append(el('p', 'drec', 'My pick: ' + pick));
      const choices = (Array.isArray(d.options) ? d.options : []).filter(opt => typeof opt === 'string' && opt.trim());
      if (!choices.length && pick && pick.length <= 80) choices.push(pick);
      const buttons = choices.map((opt, i) => {
        const b = el('button', 'opt', opt);
        b.id = 'opt-' + o + '-' + i;
        b.addEventListener('click', () => {
          f.choice = f.choice === opt ? '' : opt;
          reveal(true);
          sync();
        });
        opts.append(b);
        return b;
      });
      const write = el('button', 'write', choices.length ? 'Other answer' : 'Write an answer');
      write.addEventListener('click', () => { reveal(true); ta.focus(); });
      const dismiss = el('button', 'dismiss', 'No longer needed');
      const confirmBox = el('div', 'actions');
      const yes = el('button', '', 'Confirm'), cancel = el('button', '', 'Cancel');
      function confirmDismiss(value) { f.confirm = value; confirmBox.hidden = !value; dismiss.hidden = !!value; }
      dismiss.addEventListener('click', () => confirmDismiss(true));
      cancel.addEventListener('click', () => confirmDismiss(false));
      confirmBox.append(el('span', '', 'Send “No longer needed” as your answer?'), yes, cancel);
      confirmDismiss(!!f.confirm);
      const other = el('div', 'other');
      other.append(write, dismiss);
      opts.append(other, confirmBox);
      const ta = document.createElement('textarea'); ta.id = 'note-' + o; ta.placeholder = 'Anything to add, or your own answer'; ta.setAttribute('aria-label', 'Note'); ta.setAttribute('dir', 'auto');
      ta.dataset.k = key; ta.value = f.note; if (f.h) ta.style.height = f.h; if (f.top) requestAnimationFrame(() => { ta.scrollTop = f.top; });
      const go2 = el('button', 'go', 'Send answer'); go2.id = 'send-' + o;
      const st = el('span', 'saved'); st.setAttribute('aria-live', 'polite');
      function sync() {
        buttons.forEach((b, i) => b.setAttribute('aria-pressed', String(choices[i] === f.choice)));
        go2.disabled = !!f.saving || !db || (!f.choice && !ta.value.trim());
        for (const b of [...buttons, ta, yes, cancel, dismiss]) b.disabled = !!f.saving;
      }
      const say = (m, err) => { f.msg = m; f.err = !!err; st.textContent = V ? V.plain(m) : m; st.classList.toggle('err', !!err); };
      ta.addEventListener('input', () => { f.note = ta.value; sync(); }); sync(); say(f.msg || '', f.err);
      async function send(close) {
        if (f.saving) return;
        f.saving = true; saving++; reveal(true); sync(); say('Saving…');
        const answer = { project: d.owner || p.id, decision: d.id, question: d.q, revision: d.revision || null,
          choice: close ? 'No longer needed' : f.choice, note: close ? '' : ta.value.trim(), at: new Date().toISOString() };
        try {
          const result = await db.doc('answers/' + key).set(answer);
          ctx.sent?.(key, result?.answer || answer);
          say('Saved.'); delete forms[key];
        } catch (e) {
          say(e?.timeout ? 'Not sent, try again' : 'Not saved: ' + (e?.message || 'try again'), true);
        } finally {
          saving--; f.saving = false; sync(); ctx.flush(!f.err || !c.isConnected);
        }
      }
      go2.addEventListener('click', () => send(false));
      yes.addEventListener('click', () => send(true));
      body.append(ta, go2, st);
      const previous = past(d); if (previous) body.append(previous);
      if (db && db.card && !sent) body.append(controls(p, d, f));
      return c;
    }

    return { decCard, reminder, past, capture, busy: () => saving > 0 };
  };
})();
