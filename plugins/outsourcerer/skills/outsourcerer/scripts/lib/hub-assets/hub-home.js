/* Home and project rendering share the same decision queue and project summaries. */
(function () {
  // ---- the page never prints an id or a stored renew string ------------------------------------
  // Same id rules as lib/hub-lanename.sh (_OSRC_HUB_IDLIKE_JQ): Outsourcerer session prefixes, "--<digits>"
  // hash joins, hex runs of 6+ holding a digit, a whole value that is a slug ending in a number.
  const IDLIKE = [/(^|[^A-Za-z0-9])(osrc|outsourcerer)-/i, /--[0-9]/,
    /(^|[^A-Za-z0-9])(?=[0-9a-fA-F]*[0-9])[0-9a-fA-F]{6,}(?![A-Za-z0-9])/, /^[a-z0-9]+([-_][a-z0-9]+)*[-_][0-9]+[a-z]?$/];
  const idlike = (s) => typeof s === 'string' && IDLIKE.some((r) => r.test(s));
  const HOURS = /\d+\s*h\s*\d+\s*m|^\s*(in\s+)?\d+\s*h\s*$/i;   // "92h 32m", "in 120h 6m": an old build's countdown
  const RDAY = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'], RMON = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  // renewText(epoch s) -> "today · 18:40" | "tomorrow · 09:10" | "in 4 days · Thu 19 Nov" in the viewer's local time; "" when past.
  function renewText(sec, nowMs) {
    const t = new Date(sec > 1e11 ? sec : sec * 1000), now = new Date(nowMs || Date.now());
    if (!(t.getTime() > now.getTime())) return '';
    const day = (x) => Date.UTC(x.getFullYear(), x.getMonth(), x.getDate()) / 86400000, pad = (n) => String(n).padStart(2, '0');
    const d = Math.round(day(t) - day(now)), hm = pad(t.getHours()) + ':' + pad(t.getMinutes());
    return d === 0 ? 'today · ' + hm : d === 1 ? 'tomorrow · ' + hm : 'in ' + d + ' days · ' + RDAY[t.getDay()] + ' ' + t.getDate() + ' ' + RMON[t.getMonth()];
  }
  function cleanLimit(l, nowMs) {
    const o = Object.assign({}, l);
    if (typeof o.renews_at === 'number' && o.renews_at > 0) o.renews = renewText(o.renews_at, nowMs) || null;
    else if (typeof o.renews !== 'string' || HOURS.test(o.renews)) delete o.renews;
    return o;
  }
  function sentenceCase(s) {
    const t = String(s || '').replace(/[-_]+/g, ' ').replace(/\s+/g, ' ').trim();
    return t ? t.charAt(0).toUpperCase() + t.slice(1).toLowerCase() : '';
  }
  function isPromptTitle(s) {
    if (typeof s !== 'string') return false;
    return s.split(' · ').some((part) => {
      const t = part.trim();
      return t.startsWith('[') || t.length > 40 || /READ BEFORE/i.test(t);
    });
  }
  function ageSpan(min) {
    if (!(min >= 0)) return '';
    return min < 60 ? Math.max(1, Math.floor(min)) + ' min' : min < 2880 ? Math.floor(min / 60) + ' h' : Math.floor(min / 1440) + ' days';
  }
  function cardStaleInfo(p, nowMs) {
    if (!p || p.status === 'shipped' || p.source === 'live') return null;   // derived from live lanes: current by construction
    const hasText = Boolean(p.cardStale || p.next || p.eta || (typeof p.pct === 'number' && isFinite(p.pct)));
    if (!hasText) return null;
    const lim = (typeof p.cardStaleMin === 'number' && isFinite(p.cardStaleMin)) ? p.cardStaleMin : 30;
    const now = nowMs || Date.now();
    const rep = Date.parse(p.reportedAt || '');
    const min = !isNaN(rep) ? Math.floor((now - rep) / 60000)
      : (typeof p.cardAgeMin === 'number' && isFinite(p.cardAgeMin) ? p.cardAgeMin : null);
    if (min == null) return p.cardStale ? { min: lim, text: 'Last update from its session: ' + ageSpan(lim) + ' ago' } : null;
    if (min < lim) return null;
    return { min, text: 'Last update from its session: ' + ageSpan(min) + ' ago' };
  }
  // A project name keeps its human parts ("Widget Core · total-recall-85" -> "Widget Core").
  // Prompt-text titles (starting with '[', over 40 chars, or containing 'READ BEFORE') fall back to the folder name in sentence case.
  function cleanName(s, fallback) {
    if (typeof s !== 'string') return fallback;
    const parts = s.split(' · ').map((x) => x.replace(/\s*\b20\d\d[ _-]\d\d[ _-]\d\d\b\s*/g, ' ').trim()).filter((x) => x && !idlike(x));   // a folder's date is not part of the name
    return parts.length ? parts.join(' · ') : fallback;
  }
  function cleanProject(p, nowMs) {
    const o = Object.assign({}, p);
    if (o.id === 'unowned') o.name = 'Runs without a project';
    o.name = cleanName(o.name, (o.folder && !idlike(o.folder) && sentenceCase(o.folder)) || 'Project');
    if (isPromptTitle(o.name)) {
      const firstSeg = String(o.name).split(' · ').find((x) => x && !isPromptTitle(x) && !idlike(x));
      o.name = (o.folder && sentenceCase(o.folder)) || (firstSeg && sentenceCase(firstSeg)) || 'Project';
    }
    // unnamed: several lanes can get this same name, and they are still different work (join in hub-work.js).
    ['lanes', 'jobsWaiting'].forEach((k) => { if (Array.isArray(o[k])) o[k] = o[k].map((l) => (idlike(l.short) || !l.short ? Object.assign({}, l, { unnamed: true, short: 'Unnamed task' }) : l)); });
    if (cardStaleInfo(o, nowMs)) { o.cardStale = true; delete o.next; }
    return o;
  }
  // "Ships X" for a tile/hover: an eta value may already carry the verb ("Ship target 17:00 today")
  // or be a bare status word ("done"); never render "Ships Ship …" or "Ships done". "" hides the line.
  // A board's "release" is often its title ("Billing migration"), so only words that read as a time get the verb.
  const TIMELIKE = /\d{1,2}:\d{2}|\d\s*(m|min|mins|minutes?|h|hrs?|hours?|d|days?|w|weeks?|months?|am|pm)\b|\b(today|tonight|tomorrow|soon|now|morning|noon|evening|mon|tue|tues|wed|thu|thur|thurs|fri|sat|sun|monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b|\b(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.? \d|\d (jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)|\d{4}-\d{2}-\d{2}|\b(this|next|end of|early|late) (week|month|year)|^(after|once|when|before|by|within) /i;
  function shipEta(eta) {
    const et = String(eta || '').replace(/^ships?\s+/i, '').trim();
    if (!et || /^(done|shipped|live|cancelled?)$/i.test(et)) return '';
return TIMELIKE.test(et) ? 'Ships ' + et : '';
  }
  // sessionStamp(p) -> ms epoch of when the project's SESSION last reported its content:
  // card reportedAt, else a parseable board.updated, else last real activity (updatedAt).
  // Never the export/serve stamp — an 'Updated' label must say when the session's words
  // were last reported, not when this page was built. null when nothing is known.
  function sessionStamp(p) {
    if (!p) return null;
    for (const v of [p.reportedAt, p.boardUpdated, p.updatedAt]) {
      const t = Date.parse(v || ''); if (!isNaN(t)) return t;
    }
    return null;
  }
  window.OSRC_HUB_CLEAN = { timelike: (x) => TIMELIKE.test(String(x || '')), idlike, renewText, limit: cleanLimit, project: cleanProject, name: cleanName, sentenceCase, isPromptTitle, cardStale: cardStaleInfo, shipEta, sessionStamp };

  window.OSRC_HUB_HOME = function (ctx) {
    const { $, el, ic, paint, openDecs } = ctx;
    // ---- Undo toast (6 s) -------------------------------------------------------------------
    let utoastT = null, undoUntil = 0;
    function utoast(msg, undo) {
      // A late info message (e.g. a Refresh finishing) never takes a live Undo away from the user.
      if (!undo && Date.now() < undoUntil) return;
      undoUntil = undo ? Date.now() + 6000 : 0;
      const box = $('utoast') || (() => { const t = el('div', 'toast utoast'); t.id = 'utoast'; t.setAttribute('role', 'status'); document.body.appendChild(t); return t; })();
      box.replaceChildren(el('span', null, msg));
      if (undo) { const u = el('button', null, 'Undo'); u.type = 'button'; u.addEventListener('click', (e) => { e.stopPropagation(); box.hidden = true; undoUntil = 0; undo(); }); box.appendChild(u); }
      box.hidden = false; clearTimeout(utoastT); utoastT = setTimeout(() => { box.hidden = true; }, 6000);
    }

    // ---- Mark done --------------------------------------------------------------
    // Writes only through the viewer's own click. shippedBy:"user" tells every orchestrator to leave the
    // status alone; Move back clears it so the build can report again. Local mode: the adapter turns
    // db.doc('projects/<id>').update() into POST /api/projects/<id>/status.
    async function setShipped(p, on) {
      const db = ctx.db; if (!db) return;
      // A new move replaces the last one's Undo, or its own result would stay hidden behind it.
      undoUntil = 0; if ($('utoast')) $('utoast').hidden = true;
      // A pull since the click (Undo comes 0-6 s later) replaces every project object; act on the live one.
      p = ctx.projects.find((x) => x.id === p.id) || p;
      const prev = { status: p.status, shippedAt: p.shippedAt, shippedBy: p.shippedBy, prevStatus: p.prevStatus, updatedAt: p.updatedAt, reopened: p.reopened };
      const now = new Date().toISOString();
      const patch = on
        ? { status: 'shipped', reopened: null, shippedAt: now, shippedBy: 'user', prevStatus: p.status || 'building', updatedAt: now }
        : { status: (p.prevStatus && p.prevStatus !== 'shipped') ? p.prevStatus : 'building', shippedBy: null, shippedAt: null, updatedAt: now };
      Object.assign(p, patch); ctx.renderRail(); ctx.renderMain();
      const ref = db.doc('projects/' + p.id);
      try { try { await ref.update(patch); } catch (e1) { if (e1 && e1.final) throw e1; await ref.update(patch); } }
      catch (e) {
        Object.assign(p, prev); ctx.renderRail(); ctx.renderMain();
        const code = (e && (e.code || e.message)) || '';
        if (/not_granted|not_writer|permission|forbidden|denied|HTTP 403/i.test(code)) { ctx.canWrite = false; ctx.renderRail(); utoast('You can view this project but not change it.'); }
        else utoast('Not saved, try again.');
        return;
      }
      if (on) utoast('Marked ' + p.name + ' done', () => setShipped(p, false));
      else utoast(p.name + ' is back in Projects');
    }

    function doneBtn(p, id, after) {
      if (!ctx.db || ctx.canWrite === false) return null;
      const shipped = p.status === 'shipped', k = el('button', 'hcact'); k.type = 'button'; k.id = id || (shipped ? 'back-' : 'chk-') + p.id;
      k.append(ic(shipped ? 'rotate-ccw' : 'check'), document.createTextNode(shipped ? 'Move back to running' : 'Mark done'));
      k.addEventListener('click', (e) => { e.stopPropagation(); if (after) after(); setShipped(p, !shipped); });
      return k;
    }

    // Refresh remains available between reports.
    // Artifact mode asks the orchestrator through doc refresh/<kind--id>; its 5-minute check re-reads that
    // project or the limits. Pending asks are remembered for 10 min so re-renders keep the state.
    // Local mode re-exports right away (POST /api/refresh) and re-pulls, so nothing stays pending.
    const asked = {};
    function refreshBtn(st, old) {
      let rb = st.querySelector('.rfr'); const key = st.dataset.rk;
      if (!(old && key && ctx.db && ctx.canWrite !== false)) { if (rb) rb.remove(); return; }
      if (!rb) { rb = el('button', 'rfr'); rb.type = 'button'; rb.id = 'rfr-' + key.replace(/[^A-Za-z0-9_-]/g, '-') + (st.classList.contains('stamp-top') ? '-top' : ''); rb.addEventListener('click', (e) => { e.stopPropagation(); askRefresh(key, rb); }); st.append(rb); }
      const pend = asked[key] && Date.now() - asked[key] < 600000;
      rb.disabled = !!pend; rb.replaceChildren(ic('refresh-cw'), document.createTextNode(pend ? 'Refreshing…' : 'Refresh'));
      rb.title = pend ? 'Asked. The session updates this within about 5 minutes.' : (ctx.mode === 'local' ? 'Read this project again now' : 'Ask the session to read this again now');
      paint();
    }
    async function askRefresh(key, rb) {
      rb.dataset.at = rb.parentElement.dataset.at; asked[key] = Date.now(); rb.disabled = true; rb.replaceChildren(ic('refresh-cw'), document.createTextNode('Refreshing…')); paint();
      const [kind, id] = key.split(':');
      let got = null;
      try { got = await ctx.db.doc('refresh/' + key.replace(':', '--')).set({ kind, id: id || '', at: new Date().toISOString() }); }
      catch (e) { delete asked[key]; ctx.staleCheck(); utoast('Refresh failed. Try again.'); if (rb.isConnected) { rb.disabled = false; rb.replaceChildren(ic('refresh-cw'), document.createTextNode('Not sent, try again')); paint(); } return; }
      if (ctx.mode === 'local') {
        delete asked[key]; ctx.staleCheck();
        if (got && got.busy) { utoast('Still reading the current state. This page updates when it is done.'); return; }
        const still = document.getElementById(rb.id)?.parentElement?.dataset.at === rb.dataset.at;
        utoast(still ? 'Refreshed just now. No newer build activity.' : 'Refreshed just now.');
      }
    }


    const V = window.OSRC_HUB_VIEW;
    const Q = window.OSRC_HUB_QUEUE(ctx);
    const work = window.OSRC_HUB_WORK({ el, ic, fold: Q.fold });
    const away = window.OSRC_HUB_AWAY({ el, nameInto: (node, name) => { node.textContent = name; return node; },
      go: ctx.go, render: () => { if (!ctx.current) ctx.renderMain(); } });
    function views() {
      const sessions = ctx.sessions.filter(s => s.state === 'working');
      const projects = ctx.projects.map(p => V.project(p, openDecs(p), sessions));
      const other = sessions.filter(s => !projects.some(v => v.p.id === s.projectId));
      return { projects, other };
    }
    function projectRows(rows, kind) {
      const list = el('div', 'projects');
      for (const v of rows) {
        const { p } = v;
        const b = el('button', 'prow');
        b.addEventListener('click', () => ctx.go(p.id));
        b.id = kind + '-' + p.id;
        const name = el('strong', 'pt-name', p.name);
        if (kind === 'stuck') {
          const l = v.stuck[0];
          const since = V.movement(l) || p.reportedAt || p.updatedAt;
          b.append(name, el('span', '', [v.stuck.length > 1 ? V.number(v.stuck.length, 'task') + ' stopped' : V.reason(l),
            V.age(since), l.mainWait ? 'Open the original session' : 'Lead session to resume'].filter(Boolean).join(' · ')));
        } else {
          b.append(name, el('span', '', v.summary));
          if (kind === 'working' && v.agents) b.append(el('span', 'meta', V.number(v.agents, 'agent') + ' working'));
          if (kind === 'working' && v.eta) b.append(el('span', 'meta', 'Estimated finish ' + v.eta));
          if (kind === 'tile') b.append(el('span', V.warning(v) ? 'meta warning' : 'meta', [V.progress(v), V.stamp(p, v)].filter(Boolean).join(' · ')));
        }
        list.append(b);
      }
      return list;
    }
    function renderHome({ projects, other }) {
      const main = $('main'), header = el('header', 'home');
      main.replaceChildren(header);
      if (!projects.length && !other.length) {
        if (ctx.pullErr) {
          const expired = /HTTP 40[13]/.test(ctx.pullErr);
          header.append(el('h1', '', expired ? 'This tab is from an older Mission Control' : 'Mission Control is not answering'),
            el('p', '', expired ? 'Press Reopen to use the current page.' : 'Ask a session to open Mission Control.'));
          if (!expired) {
            const retry = el('button', '', 'Try again');
            retry.addEventListener('click', () => location.reload());
            header.append(retry);
          }
        } else {
          header.append(el('h1', '', 'Nothing is running right now'),
            el('p', '', 'To start, ask Claude Code to outsource a task, for example “outsource the test fixes to Codex”.'),
            el('code', '', 'outsourcerer bg edit "fix the failing tests"'));
        }
        return;
      }
      const named = projects.filter(v => v.p.id !== 'unowned');
      const loose = projects.find(v => v.p.id === 'unowned');
      const live = named.filter(v => v.live), stalled = named.filter(v => v.stuck.length);
      const stuckCounts = [stalled.length || !loose?.stuck.length ? V.number(stalled.length, 'project') : '',
        loose?.stuck.length ? V.number(loose.stuck.length, 'other run') : ''].filter(Boolean);
      const workingCounts = [live.length || !other.length && !loose?.live ? V.number(live.length, 'project') : '',
        other.length ? V.number(other.length, 'other session') : '', loose?.live ? 'other runs' : ''].filter(Boolean);
      const questions = projects.flatMap(v => v.open), n = questions.length;
      const old = questions.every(d => V.ms(d.askedAt) && Date.now() - V.ms(d.askedAt) > 7 * 86400000);
      const head = !n ? 'Nothing needs you' : V.number(n, 'question') + (n === 1 ? ' is open' : ' are open') +
        (old ? (n > 1 ? ', all over a week old' : ', over a week old') : '');
      const counts = el('p', 'lede');
      counts.append(el('span', stalled.length || loose?.stuck.length ? 'warning' : '', 'Stuck: ' + stuckCounts.join(', ')),
        el('span', '', 'Working: ' + workingCounts.join(', ')));
      header.append(el('h1', '', head), counts);
      Q.decisions(main, projects, true);
      function section(title, cls, rows) {
        const sec = el('section', cls);
        sec.append(el('h2', '', title), projectRows(rows, cls));
        main.append(sec);
        return sec;
      }
      if (stalled.length) section('Stuck', 'stuck', stalled);
      away.tick(projects);
      const changes = away.view(projects);
      if (changes) main.append(changes);
      if (live.length || other.length) {
        const sec = section('Working now', 'working', live);
        for (const s of other) {
          const row = el('div', 'prow');
          const name = s.name || s.model || 'Session';
          const detail = s.title && s.title !== name ? s.title :
            V.ms(s.activeAt) ? 'Last active ' + V.age(s.activeAt) + '.' : 'Work is underway.';
          row.append(el('strong', '', name), el('span', '', detail));
          sec.append(row);
        }
      }
      if (!projects.length) return;
      const sec = section('Projects', 'tile', named.filter(v => !v.closed && !v.quiet));
      for (const [title, rows] of [['Quiet', named.filter(v => v.quiet)], ['Shipped', named.filter(v => v.closed)],
        ['Runs without a project', loose ? [loose] : []]]) {
        if (rows.length) sec.append(Q.fold('home-' + title.split(' ')[0], title, projectRows(rows, 'tile')));
      }
    }

    function renderProject(v) {
      const p = v.p, main = $('main'), header = el('header');
      const stamp = el('div', V.warning(v) ? 'stamp-top meta warning' : 'stamp-top meta', V.stamp(p, v));
      stamp.dataset.rk = 'project:' + p.id;
      stamp.dataset.at = p.reportedAt || p.updatedAt || '';
      refreshBtn(stamp, true);
      const progress = v.total ? v.done + ' of ' + v.total + ' finished.' : '';
      const agents = v.agents ? V.number(v.agents, 'agent') + ' working.' : '';
      header.append(el('h1', '', p.name), stamp, el('p', 'lede',
        (p.id === 'unowned' ? [v.summary, agents] : [v.summary, agents, progress, v.finish]).filter(Boolean).join(' ')));
      if (p.exportError) header.append(el('p', 'err', 'Some project data might be missing. ' + p.exportError));
      for (const x of p.extraLinks || []) {
        if (!/^https:\/\//i.test(x.url)) continue;
        const a = el('a', '', x.t || 'Open project');
        a.href = x.url; a.target = '_blank'; a.rel = 'noopener noreferrer';
        header.append(a);
      }
      main.replaceChildren(header);
      Q.decisions(main, [v], false);
      work.append(main, v, 'stuck', 'Stuck');
      work.append(main, v, 'progress', 'In progress');
      work.append(main, v, 'waiting', 'Not started');
      work.append(main, v, 'finished', 'Finished');
      Q.past(main, p);
      const records = window.OSRC_HUB_HISTORY.records({ el, ic }, p);
      if (records) main.append(Q.fold('records-' + p.id, 'Releases, PRs and issues', records));
      const button = doneBtn(p, 'hdone-' + p.id);
      if (button) main.append(button);
    }
    return { renderHome, renderProject, views, refreshBtn, doneBtn, utoast };
  };
})();
