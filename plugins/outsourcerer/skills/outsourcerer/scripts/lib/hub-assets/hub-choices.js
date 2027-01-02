// Keep the snapshot separate from project polling. Only an explicit click sends a review.
window.OSRC_HUB_CHOICES = function (root, el, api, questions) {
  'use strict';
  const answers = new Map();
  const path = '/api/choices', drafts = new Map();
  let busy = false, receipt = '', wasWaiting = false;
  // Store only dismissed IDs in this tab. A fresh reply can restore its own notes.
  let dismissed = new Set(), source;
  function remember() {
    try { window.sessionStorage.setItem('choice-dismissed', JSON.stringify([source, [...dismissed]])); }
    catch (_) { /* Storage disabled. Keep this page's edits in memory. */ }
  }
  try {
    const saved = JSON.parse(window.sessionStorage.getItem('choice-dismissed'));
    if (saved) { source = saved[0]; dismissed = new Set(saved[1]); }
  } catch (_) { /* Storage may be unavailable. */ }
  const text = value => Array.from(String(value || '')).slice(0, 500).join('');
  const notice = el('p', 'choice-status');
  notice.setAttribute('role', 'status');
  notice.tabIndex = -1;
  const list = el('div');
  function actions(...buttons) {
    const group = el('div', 'choice-actions');
    group.append(...buttons);
    return group;
  }
  root.append(notice, list);

  async function load() {
    if (busy) return;
    busy = true;
    list.replaceChildren();
    notice.textContent = 'Loading choices…';
    try {
      const data = await api(path);
      render(data);
    } catch (_) {
      notice.textContent = receipt + ' Could not load choices.';
      const retry = el('button', '', 'Try again');
      retry.onclick = load;
      list.replaceChildren(retry);
    } finally {
      busy = false;
      notice.focus();
    }
  }

  const project = r => text(r.project || r.scope || r.plan || 'Other projects');
  const blocks = r => !r.question && r.undo !== 'yes';

  function summary(item, title, reason, details) {
    function short(tag, value, limit) {
      const chars = Array.from(text(value).trim().replace(/\s+/g, ' '));
      if (chars.length > limit) {
        details.append(el(tag, '', text(value)));
        return chars.slice(0, limit).join('') + '…';
      }
      return chars.join('');
    }
    item.append(el('h4', '', short('h4', title, 80)),
      el('p', '', short('p', reason, 90) || 'No reason given.'));
  }

  function picture(rows) {
    const groups = new Map(), figure = el('figure');
    rows.forEach((row, i) => {
      const name = project(row);
      if (!groups.has(name)) groups.set(name, []);
      groups.get(name).push(i);
    });
    const svg = tag => document.createElementNS('http://www.w3.org/2000/svg', tag);
    const chart = svg('svg'), legend = el('figcaption');
    chart.setAttribute('viewBox', '0 0 272 ' + groups.size * 28);
    chart.setAttribute('aria-hidden', 'true');
    let y = 14;
    for (const [name, indexes] of groups) {
      const line = el('div');
      const waits = [], rest = [], areas = [];
      line.append(el('bdi', '', name));
      indexes.forEach((index, col) => {
        const blocked = blocks(rows[index]) || !!rows[index].question, x = 16 + col * 34;
        const shape = svg(blocked ? 'rect' : 'circle'), label = svg('text');
        const attrs = blocked ? {x:x-11,y:y-11,width:22,height:22,rx:7} : {cx:x,cy:y,r:11};
        for (const [k,v] of Object.entries(attrs)) shape.setAttribute(k, v);
        label.setAttribute('x', x);
        label.setAttribute('y', y+5);
        label.textContent = String(index+1);
        chart.append(shape, label);
        (blocked ? waits : rest).push(index+1);
        for (const area of rows[index].touches || []) if (!areas.includes(text(area))) areas.push(text(area));
      });
      if (waits.length) line.append(el('span', '', ' · Waiting for you: ' + waits.join(', ')));
      if (rest.length) line.append(el('span', '', (waits.length ? ' · Can wait: ' : ' · ') + rest.join(', ')));
      areas.forEach((area, i) => line.append(el('span', '', i ? ', ' : ' · Touches '), el('bdi', '', area)));
      legend.append(line);
      y += 28;
    }
    figure.append(chart, legend);
    return figure;
  }

  function render(data, offset = 0) {
    if (data.damaged) {
      notice.textContent = data.warning;
      const recover = el('button', '', 'Set damaged reply aside');
      recover.onclick = async () => {
        if (busy) return;
        busy = true;
        try {
          await api(path, {method:'POST', headers:{'Content-Type':'application/json'},
            body:JSON.stringify({setAside:data.damaged})});
        } catch (_) {
          notice.textContent = 'Could not confirm recovery. Check choices.';
          return;
        } finally { busy = false; }
        await load();
      };
      const retry = el('button', '', 'Check choices');
      retry.onclick = load;
      list.replaceChildren(actions(recover, retry));
      return;
    }
    const controls = [], buttons = [];
    const open = [...data.blocking, ...data.open];
    const pending = new Set(open.map(r => r.id));
    const asks = questions ? questions() : [];
    const remaining = open.filter(r => !(data.pendingIds || []).includes(r.id));
    const rows = [...remaining.filter(r => r.undo === 'no'), ...asks, ...remaining.filter(r => r.undo !== 'no')];
    offset = Math.min(offset, Math.max(0, Math.floor((rows.length - 1) / 8) * 8));
    const page = rows.slice(offset, offset + 8);
    for (const key of answers.keys()) if (!asks.some(r => r.key === key)) answers.delete(key);
    for (const id of drafts.keys()) if (!pending.has(id)) drafts.delete(id);
    const waiting = data.reply === 'waiting';
    if (source !== data.replyId) {
      source = data.replyId;
      dismissed.clear();
      remember();
    }
    for (const [id, words] of Object.entries(data.notes || {})) {
      if (pending.has(id) && !dismissed.has(id) && !drafts.has(id)) drafts.set(id, words);
    }
    const messages = {waiting:'Sent. Waiting to be recorded.', recorded:wasWaiting || receipt ? 'Reply recorded.' : '',
      cancelled:'Reply cancelled. You can edit and send again.',
      refused:'Reply refused or choices changed. Check the list and send again.'};
    notice.textContent = (messages[data.reply] || receipt ||
      (rows.length ? rows.length + ' to review' : data.importErrors?.length ? 'Check import errors.' : 'You’re caught up.')) +
      ((waiting || wasWaiting || receipt) && data.arrivals ? ' Other choices are still open.' : '');
    wasWaiting = waiting;
    receipt = '';
    list.replaceChildren();
    for (const message of data.importErrors || []) list.append(el('p', 'card', message));
    if (!rows.length && !waiting) list.append(el('p', 'card', 'No choices to review.'));
    if (rows.length) {
      list.append(el('p', '', 'Answer the ones you want. Anything you leave stays open.'),
        el('p', '', 'Showing ' + page.length + ' of ' + rows.length), picture(page));
      if (asks.length) list.append(el('p', '', 'Questions have their own send button.'));
    }

    function question(row, item) {
      const d = row.question, draft = answers.get(row.key) || {choice:'', note:''};
      const note = el('textarea'), send = el('button', '', 'Send answer');
      const details = el('details');
      details.append(el('summary', '', 'Details'));
      summary(item, d.q || d.short, d.why, details);
      if (d.rec) {
        const recommendation = el('p');
        recommendation.append(el('strong', '', 'Recommendation '), el('bdi', '', text(d.rec)));
        item.append(recommendation);
      }
      if (details.children.length > 1) item.append(details);
      const options = d.options || [];
      if (options.length) {
        const select = el('select');
        select.setAttribute('aria-label', 'Answer to ' + text(d.q));
        for (const value of ['', ...options]) {
          const option = el('option', '', text(value) || 'Choose an answer');
          option.value = value;
          select.append(option);
        }
        select.value = draft.choice;
        select.onchange = () => { draft.choice = select.value; answers.set(row.key, draft); };
        item.append(select);
      }
      const write = el('button', '', 'Write an answer');
      note.hidden = !draft.note;
      write.onclick = () => { note.hidden = false; note.focus(); };
      note.value = draft.note;
      note.placeholder = 'Your own answer or note';
      note.setAttribute('aria-label', note.placeholder);
      note.oninput = () => { draft.note = note.value; answers.set(row.key, draft); };
      send.onclick = async event => {
        if (busy || send.disabled || (event && event.detail > 1)) return;
        if (!draft.choice && !draft.note.trim()) { write.onclick(); return; }
        busy = true;
        send.disabled = true;
        try {
          await row.send(draft.choice, draft.note.trim());
          answers.delete(row.key);
          busy = false;
          await load();
        } catch (error) {
          busy = false;
          send.disabled = error.status !== 400;
          notice.textContent = send.disabled ? 'Answer unconfirmed. Check Home before trying again.' : error.message;
          notice.focus();
        }
      };
      item.append(actions(write, note, send));
      return item;
    }

    function card(row, index) {
      const held = blocks(row) || !!row.question, item = el('article', held ? 'card choice-blocked' : 'card');
      const meta = el('p', 'choice-meta');
      meta.append(el('span', '', String(index+1)), el('bdi', '', project(row)));
      item.append(meta);
      if (held) meta.append(el('strong', 'pill', row.question ? 'Question' :
        row.undo === 'no' ? 'Cannot be undone' : 'May be hard to undo'), el('span', '', 'Waiting for you'));
      if (row.question) return question(row, item);
      const details = el('details');
      details.append(el('summary', '', 'Details'));
      summary(item, row.choice, row.why, details);
      if (row.revisit) item.append(el('p', '', 'Revisit: ' + text(row.revisit)));
      function line(label, values) {
        const p = el('p');
        p.append(el('strong', '', label + ' '));
        for (const value of values.filter(Boolean)) {
          if (p.children.length > 1) p.append(el('span', '', ' · '));
          p.append(el('bdi', '', text(value)));
        }
        if (p.children.length === 1) p.append(el('span', '', 'Not recorded'));
        details.append(p);
      }
      line('Rejected', row.rejected);
      line('Can be undone?', [{yes:'Yes', no:'No', unsure:'Unsure'}[row.undo]]);
      line('Touches', row.touches);
      const who = row.decided_by;
      line('Decided by', [who.kind, who.id, who.model]);
      if (row.commit) details.append(el('small', 'mono', 'Commit ' + text(row.commit).slice(0, 10)));
      item.append(details);
      if (waiting) return item;
      const id = row.id, fine = el('button', '', 'Fine'), change = el('button', '', 'Change it');
      const note = el('textarea');
      note.maxLength = 500;
      note.value = drafts.get(id) || '';
      note.placeholder = 'What should change?';
      note.setAttribute('aria-label', 'Change to ' + text(row.choice));
      function sync() {
        const yes = drafts.get(id) === null;
        note.hidden = !drafts.has(id) || yes;
        fine.setAttribute('aria-pressed', String(yes));
        change.setAttribute('aria-pressed', String(!note.hidden));
      }
      function tap(value) {
        if (busy) return;
        if (drafts.get(id) === value) {
          drafts.delete(id);
          dismissed.add(id);
        } else {
          drafts.set(id, value);
          dismissed.delete(id);
        }
        remember();
        sync();
        if (!note.hidden) note.focus();
      }
      fine.onclick = () => tap(null);
      change.onclick = () => tap(note.value);
      note.oninput = () => drafts.set(id, note.value);
      sync();
      item.append(actions(fine, change), note);
      buttons.push(fine, change, note);
      controls.push({id, note});
      return item;
    }

    const footer = el('footer'), send = el('button', 'choice-send', 'Send one reply');
    const check = el('button', '', 'Check choices');
    check.onclick = load;
    if (waiting) {
      const cancel = el('button', '', 'Cancel pending reply');
      cancel.onclick = async () => {
        if (busy) return;
        busy = true;
        try {
          await api(path, {method:'POST', headers:{'Content-Type':'application/json'},
            body:JSON.stringify({cancel:data.replyId})});
        } catch (_) {
          notice.textContent = 'Cancellation unconfirmed. Check choices.';
          busy = false;
          return;
        }
        busy = false;
        await load();
      };
      const help = data.owner
        ? 'Waiting for session ' + text(data.owner) + '. If it ended, cancel and send again.'
        : 'Waiting for a registered orchestrator to check saved answers.';
      list.append(el('p', '', help), actions(check, cancel));
    }
    page.forEach((row, i) => list.append(card(row, i)));
    if (controls.length) {
      footer.append(el('p', '', 'Send only the choices you tapped on this page.'), send);
      list.append(footer);
    }
    const navigation = actions();
    function navigate(label, to) {
      const button = el('button', '', label);
      button.onclick = () => {
        if (busy) return;
        render(data, to);
        notice.focus();
      };
      buttons.push(button);
      navigation.append(button);
    }
    if (offset) navigate('Previous cards', offset - 8);
    if (offset + 8 < rows.length) navigate('Next cards', offset + 8);
    if (navigation.children.length) list.append(navigation);
    if (data.flagged.length) {
      const flagged = el('details');
      flagged.append(el('summary', '', data.flagged.length + ' already flagged'));
      for (const row of data.flagged) {
        flagged.append(el('p', '', project(row) + (blocks(row) ? ' · Waits for you' : '')),
          el('bdi', '', text(row.choice)), el('p', '', text(row.flag)));
      }
      list.append(flagged);
    }

    send.onclick = async event => {
      if (busy || send.disabled || (event && event.detail > 1)) return;
      const flags = [], answered = [];
      for (const {note, id} of controls) {
        if (!drafts.has(id)) continue;
        answered.push(id);
        if (drafts.get(id) === null) continue;
        if (!note.value.trim()) {
          notice.textContent = 'Add a few words before sending.';
          note.focus();
          return;
        }
        flags.push({id, words:note.value});
      }
      if (!answered.length) {
        notice.textContent = 'Tap Fine or Change it on a choice first.';
        notice.focus();
        return;
      }
      busy = true;
      send.disabled = true;
      for (const button of buttons) button.disabled = true;
      send.textContent = 'Sending…';
      try {
        await api(path, {method:'POST', headers:{'Content-Type':'application/json'},
          body:JSON.stringify({seen:data.token, answered, flags})});
        for (const id of answered) drafts.delete(id);
        receipt = 'Sent. Waiting to be recorded.';
      } catch (error) {
        busy = false;
        if (error.status === 400) {
          for (const button of buttons) button.disabled = false;
          send.disabled = false;
          send.textContent = 'Send one reply';
          notice.textContent = error.message;
          notice.focus();
        } else {
          footer.replaceChildren(el('p', '', error.status === 409 ? error.message :
            'Reply unconfirmed. Check choices before sending again.'), check);
          check.focus();
        }
        return;
      }
      busy = false;
      await load();
    };
  }
  return load;
};
