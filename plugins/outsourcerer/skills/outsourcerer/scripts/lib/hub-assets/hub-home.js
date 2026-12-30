/* Mission Control Home, ported from an approved design mock.
   Lives outside hub.html so the page stays under the 1,000-line rule; served by `hub serve` from
   /assets/hub-home.js (script-src 'self'). hub.html calls window.OSRC_HUB_HOME(ctx) with getters for
   its live state and the helpers it already has, and gets back the Home renderer, the Mark done flow
   and the stale-stamp Refresh button. If this file fails to load, hub.html falls back to the project view. */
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
  function decStaleInfo(p, d, nowMs) {
    if (!d || d.status === 'done') return null;
    const limH = (p && typeof p.decisionStaleH === 'number' && isFinite(p.decisionStaleH)) ? p.decisionStaleH : 2;
    const now = nowMs || Date.now();
    const raw = d.snooze && Date.parse(d.snooze.until) <= now ? d.snooze.until : d.confirmedAt || d.askedAt || (p && p.reportedAt) || '';
    const ts = Date.parse(raw);
    if (isNaN(ts)) {
      if (!d.stale) return null;
      const h0 = Math.max(limH, Math.floor(d.staleHours || limH));
      const s0 = h0 >= 48 ? Math.floor(h0 / 24) + ' days' : h0 + ' h';
      return { hours: h0, text: 'Asked ' + s0 + ' ago, so check it still matters' };
    }
    const ageH = (now - ts) / 3600000;
    if (!(ageH >= limH)) return null;
    const h = Math.max(limH, Math.floor(ageH));
    const s = h >= 48 ? Math.floor(h / 24) + ' days' : h + ' h';
    return { hours: h, text: (d.confirmedAt ? 'Last confirmed ' : 'Asked ') + s + ' ago, so check it still matters' };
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
    o.name = cleanName(o.name, (o.folder && !idlike(o.folder) && sentenceCase(o.folder)) || 'Orchestrator session');
    if (isPromptTitle(o.name)) {
      const firstSeg = String(o.name).split(' · ').find((x) => x && !isPromptTitle(x) && !idlike(x));
      o.name = (o.folder && sentenceCase(o.folder)) || (firstSeg && sentenceCase(firstSeg)) || 'Orchestrator session';
    }
    // unnamed: several lanes can get this same name, and they are still different work (join in hub-work.js).
    ['lanes', 'jobsWaiting'].forEach((k) => { if (Array.isArray(o[k])) o[k] = o[k].map((l) => (idlike(l.short) || !l.short ? Object.assign({}, l, { unnamed: true, short: 'Unnamed task' }) : l)); });
    if (o.id === 'unowned') {   // runs somebody started on their own: say so in plain words
      o.name = 'Loose runs';
      const m = /(\d+) more finished/.exec(o.tagline || ''); o.tagline = 'Started on their own, outside any project.' + (m ? ' ' + m[1] + ' more finished in the last day.' : '');
    }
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
  // One rule for "still waiting on you", shared by the headline, the sidebar, the tab title and the queue.
  // Finished with: it shipped, or its session ended and nobody is coming back (lib/hub_life.py says which).
  const over = (p) => !!p && (p.status === 'shipped' || p.life === 'left');
  // A question waits while its session does. It folds once that session ended, once you wrote in its chat after it
  // asked, or on a shipped project after a week without a word.
  function decOld(p, d) { if (d && d.left) return true; if (!p || p.status !== 'shipped') return false; const x = decStaleInfo(p, d); return !!x && x.hours >= 168; }
  // A leading emoji draws wider than the space it is given, so it sits in its own box.
  function nameInto(n, text, el) {
    const m = /^(\p{Extended_Pictographic}\S*)\s+(.+)$/u.exec(String(text || ''));
    if (m) n.append(el('span', 'nemo', m[1]), document.createTextNode(m[2])); else n.textContent = String(text || '');
    return n;
  }
  window.OSRC_HUB_CLEAN = { over, decOld, nameInto, timelike: (x) => TIMELIKE.test(String(x || '')), idlike, renewText, limit: cleanLimit, project: cleanProject, name: cleanName, sentenceCase, isPromptTitle, cardStale: cardStaleInfo, decStale: decStaleInfo, shipEta, sessionStamp };

  window.OSRC_HUB_HOME = function (ctx) {
    const { $, el, ic, paint, openDecs, byWeight } = ctx;
    const grown = new Set();   // a tile's bar animates the first time only; re-renders set it directly
    // Tiles use a short stamp, local time, from the project's real last change
    // (updatedAt). The full stamp stays on the project page. Long stamps squeezed the bars and wrapped the stale pill.
    const MON = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    // Local time, never UTC. "23:00" today, "yesterday 23:00", else "Mon 16 Nov, 09:10".
    const DAY = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
    function localStamp(ms) {
      const d = new Date(ms), pad = (n) => String(n).padStart(2, '0'), hm = pad(d.getHours()) + ':' + pad(d.getMinutes());
      const day = (x) => new Date(x.getFullYear(), x.getMonth(), x.getDate()).getTime();
      const diff = Math.round((day(new Date()) - day(d)) / 86400000);
      return diff === 0 ? hm : diff === 1 ? 'yesterday ' + hm : DAY[d.getDay()] + ' ' + d.getDate() + ' ' + MON[d.getMonth()] + ', ' + hm;
    }
    function shortStamp(iso, fallback) {
      const t = Date.parse(iso || ''); return isNaN(t) ? fallback : localStamp(t);
    }
    // Every 'Updated' on a project is the session's last report, never the export
    // stamp. projFresh draws the project-page stamp + stale hero line (same cardStale rule as
    // Home); etaAsOf dates a stale release line 'as of …'; freshText feeds the page footer.
    const freshText = (p) => { const ep = sessionStamp(p); return ep ? localStamp(ep) : String((p && p.updated) || 'not yet'); };
    function projFresh(p, host) {
      const ep = sessionStamp(p);
      if (p.updated || ep) {
        const st = el('p', 'stamp-top'); st.dataset.rk = 'project:' + p.id; st.dataset.at = ep ? new Date(ep).toISOString() : (p.updatedAt || '');
        st.dataset.live = over(p) ? '' : '1';
        st.append(ic('clock'), el('span', 'stw', 'Updated ' + freshText(p))); host.prepend(st);
      }
      const cst = cardStaleInfo(p); if (cst) host.append(el('p', 'pt-stale', cst.text));
    }
    const endedAgo = (p) => ageSpan((Date.now() / 1000 - p.endedAt) / 60) + ' ago';
    // The first line of a project page: what is happening, in one or two plain sentences.
    function lede(p, asks, stuck) {
      const n = agents(p), one = (k, a, b) => k + ' ' + (k === 1 ? a : b), out = [];
      if (n) out.push(one(n, 'agent is', 'agents are') + ' working' + (p.status === 'shipped' ? ' on it again' : '') + '.');
      else if (p.status === 'shipped') out.push('This one shipped.'); else if (p.life === 'left' || p.life === 'closed') out.push('Its session ended ' + endedAgo(p) + ', so nothing here is moving.'); else if (p.status === 'paused') out.push('Paused.'); else out.push('Nobody is working on it right now.');
      if (stuck && p.status !== 'shipped') out.push(one(stuck, 'agent is', 'agents are') + ' stuck.');
      if (asks) out.push(one(asks, 'question waits', 'questions wait') + ' for you.');
      if (p.movedOn) out.push('Its session has moved on since its last report, so the old plan is hidden.');
      if (p.tagline) out.push(p.tagline);
      return out.join(' ');
    }
    function etaAsOf(p) {
      if (!p || !p.eta || !cardStaleInfo(p)) return '';
      const bu = Date.parse(p.boardUpdated || ''), rep = Date.parse(p.reportedAt || '');
      const t = !isNaN(bu) ? localStamp(bu) : (!isNaN(rep) ? localStamp(rep) : String(p.boardUpdated || ''));
      return t ? 'as of ' + t : '';
    }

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

    // ---- Mark done from the rail --------------------------------------------------------------
    // Writes only through the viewer's own click. shippedBy:"user" tells every orchestrator to leave the
    // status alone; Move back clears it so the build can report again. Local mode: the adapter turns
    // db.doc('projects/<id>').update() into POST /api/projects/<id>/status.
    async function setShipped(p, on) {
      const db = ctx.db; if (!db) return;
      // A new move replaces the last one's Undo, or its own result would stay hidden behind it.
      undoUntil = 0; if ($('utoast')) $('utoast').hidden = true;
      // A pull since the click (Undo comes 0-6 s later) replaces every project object; act on the live one.
      p = ctx.projects.find((x) => x.id === p.id) || p;
      const prev = { status: p.status, shippedAt: p.shippedAt, shippedBy: p.shippedBy, prevStatus: p.prevStatus };
      const now = new Date().toISOString();
      const patch = on
        ? { status: 'shipped', shippedAt: now, shippedBy: 'user', prevStatus: p.status || 'building', updatedAt: now }
        : { status: (p.prevStatus && p.prevStatus !== 'shipped') ? p.prevStatus : 'building', shippedBy: null, shippedAt: null, updatedAt: now };
      Object.assign(p, patch); ctx.renderRail(); ctx.renderMain();
      const ref = db.doc('projects/' + p.id);
      try { try { await ref.update(patch); } catch (e1) { if (e1 && e1.final) throw e1; await ref.update(patch); } }
      catch (e) {
        Object.assign(p, prev); ctx.renderRail(); ctx.renderMain();
        const code = (e && (e.code || e.message)) || '';
        if (/not_granted|not_writer|permission|forbidden|denied|HTTP 403/i.test(code)) { ctx.canWrite = false; ctx.renderRail(); utoast('You can view this board but not change it.'); }
        else utoast('Not saved, try again.');
        return;
      }
      if (on) utoast('Moved ' + p.name + ' to Shipped', () => setShipped(p, false));
      else utoast(p.name + ' is back in Running now');
    }

    // One Mark done / Move back button, used in the rail card and the project page header (the header
    // copy is the one a phone or a keyboard can reach). Same click, same Undo, same shippedBy/shippedAt.
    function doneBtn(p, id, after) {
      if (!ctx.db || ctx.canWrite === false || (over(p) && p.status !== 'shipped')) return null;   // an ended one is already filed
      const shipped = p.status === 'shipped', k = el('button', 'hcact'); k.type = 'button'; k.id = id || (shipped ? 'back-' : 'chk-') + p.id;
      k.append(ic(shipped ? 'rotate-ccw' : 'check'), document.createTextNode(shipped ? 'Move back to running' : 'Mark done, move to Shipped'));
      k.addEventListener('click', (e) => { e.stopPropagation(); if (after) after(); setShipped(p, !shipped); });
      return k;
    }

    // ---- Refresh on stale stamps (>45 min) ----------------------------------------------------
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
      rb.title = pend ? 'Asked. The lead session updates this within about 5 minutes.' : (ctx.mode === 'local' ? 'Read this project again now' : 'Ask the lead session to read this again now');
      paint();
    }
    async function askRefresh(key, rb) {
      asked[key] = Date.now(); rb.disabled = true; rb.replaceChildren(ic('refresh-cw'), document.createTextNode('Refreshing…')); paint();
      const [kind, id] = key.split(':');
      let got = null;
      try { got = await ctx.db.doc('refresh/' + key.replace(':', '--')).set({ kind, id: id || '', at: new Date().toISOString() }); }
      catch (e) { delete asked[key]; ctx.staleCheck(); utoast('Refresh failed. Try again.'); if (rb.isConnected) { rb.disabled = false; rb.replaceChildren(ic('refresh-cw'), document.createTextNode('Not sent, try again')); paint(); } return; }
      if (ctx.mode === 'local') {
        delete asked[key]; ctx.staleCheck();
        if (got && got.busy) { utoast('Still reading the current state. This page updates when it is done.'); return; }
        const still = document.querySelector('[data-rk="' + key + '"].stale');
        utoast(still ? 'Refreshed just now. No newer build activity.' : 'Refreshed just now.');
      }
    }

    // ---- Live summary line ---------------------------------------------------------------------
    // The tick rewrites p.summary from real lane state ("5 lanes: 3 building, 1 done") every 10 min. It sits under
    // the progress bar with the Updated stamp, in the stamp's type; the tagline stays the description. None, no line.
    function sumLine(p) {
      const s = typeof p.summary === 'string' ? p.summary.trim() : ''; if (!s) return null;
      const d = el('span', 'psum', s); d.id = 'psum-' + p.id;
      const at = shortStamp(p.summaryAt, ''); if (at) d.title = 'Lane summary as of ' + at;
      return d;
    }

    // ---- Progress -----------------------------------------------------------------------------
    // A project or lane that never reported progress has no pct: it shows no number and no bar. 0 is a real 0.
    const hasPct = (x) => typeof (x && x.pct) === 'number' && isFinite(x.pct);

    // ---- Live lanes ----------------------------------------------------------------------------
    const ended = (l) => { const g = window.OSRC_HUB_STAGE ? window.OSRC_HUB_STAGE(l) : ''; return g === 'done' || g === 'failed' || l.state === 'done'; };   // any spelling (hub-work.js)
    const liveLanes = (p) => (p.lanes || []).filter((l) => !ended(l));

    // ---- Home: the first screen. One glance answers "what needs me". --------------------------
    const cmpDec = (a, b) => (decStaleInfo(a.p, a.d) ? 1 : 0) - (decStaleInfo(b.p, b.d) ? 1 : 0) || byWeight(a.d, b.d);
    function isQuiet(p) {
      if (!p || over(p)) return false;
      if (p.exportError || agents(p) > 0) return false;   // a project that could not be read is not a quiet one
      const AT = window.OSRC_HUB_ATTN; if (AT && AT.stuck && AT.stuck(p)) return false;
      if (openDecs(p).some((d) => !decOld(p, d))) return false;
      const limH = (typeof p.staleHours === 'number' && isFinite(p.staleHours)) ? p.staleHours : 24;
      const rep = Date.parse(p.reportedAt || '');
      if (!isNaN(rep) && (Date.now() - rep) < limH * 3600000) return false;
      return true;
    }
    // ---- Truth lines: the loud orchestrator alerts, each session's state, and the report's age ----------
    // (lib/hub-truth.sh). "lanes running, orchestrator idle N min" and "lane finished N min ago, nobody
    // picked it up" are the failures that cost the most time, so they sit on the tile itself.
    const LOUD = ['orch-idle', 'unpicked'];
    function truthLines(p) {
      const out = [];
      (Array.isArray(p.alerts) ? p.alerts : []).filter((a) => LOUD.includes(a.kind)).slice(0, 3)
        .forEach((a) => { const n = el('p', 'pt-stale'); n.append(ic('triangle-alert'), document.createTextNode(' ' + a.text)); out.push(n); });
      const os = Array.isArray(p.orchestrators) ? p.orchestrators : [];
      if (os.filter((o) => o.state !== 'gone').length > 1) out.push(el('p', 'pt-tag', 'Sessions: ' + os.map((o) => (o.state === 'working' ? 'working' : o.state === 'gone' ? 'gone' : 'idle ' + ageSpan(o.idleMin || 0)) + (o.lanes ? ' (' + o.lanes + (o.lanes === 1 ? ' agent)' : ' agents)') : '')).join(' · ')));
      const r = p.reported;
      if (p.source === 'live' && r && typeof r.ageMin === 'number') {
        const said = r.next && r.next === p.next ? '' : [r.status, typeof r.pct === 'number' ? r.pct + '%' : '', r.next].filter(Boolean).join(', ');
        if (said) out.push(el('p', 'pt-tag', 'Its session last said ' + ageSpan(Math.max(1, r.ageMin)) + ' ago: ' + said));
      }
      return out;
    }
    // What a project row needs from here (hub-queue.js draws it).
    // sessionsNow is the count; liveLanes only says whether anything runs (0 or 1), so it is never shown as a number.
    // A session doing the work itself counts too: counts.working is the export's own number (lib/hub_facts.py).
    // Once its session ended only the engine's own count speaks: a row left at "Building" works for nobody.
    const agents = (p) => /^(left|closed)$/.test(p.life) && p.status !== 'shipped' ? (p.counts && p.counts.working) || 0 : Math.max(p.status !== 'shipped' && p.counts ? p.counts.working || 0 : 0, p.status === 'shipped' ? (p.active ? Math.max(1, p.sessionsNow || 0) : 0) : typeof p.sessionsNow === 'number' ? p.sessionsNow : p.liveLanes == null ? liveLanes(p).length : p.liveLanes);
    function barOf(p) {
      const bar = el('div', 'bar'); const fill = el('span'); bar.appendChild(fill);
      bar.setAttribute('role', 'progressbar'); bar.setAttribute('aria-valuenow', String(p.pct)); bar.setAttribute('aria-valuemin', '0'); bar.setAttribute('aria-valuemax', '100'); bar.setAttribute('aria-label', p.name + ' progress');
      if (grown.has(p.id)) { fill.style.transition = 'none'; fill.style.width = p.pct + '%'; } else { grown.add(p.id); requestAnimationFrame(() => { fill.style.width = p.pct + '%'; }); }
      return bar;
    }
    function stampOf(p) {
      const sEp = sessionStamp(p); if (!p.updated && !sEp) return null;
      const u = el('span', 'lst'); u.dataset.at = sEp ? new Date(sEp).toISOString() : (p.updatedAt || ''); u.dataset.live = (p.status === 'shipped' || p.status === 'paused') ? '' : '1';
      u.dataset.words = '1'; u.dataset.rk = 'project:' + p.id; u.dataset.base = (p.status === 'paused' ? 'Paused since ' : 'Updated ') + (sEp ? localStamp(sEp) : shortStamp(p.updatedAt, p.updated));
      u.append(el('span', 'lstx', u.dataset.base)); return u;
    }
    function notesOf(p) {
      const out = p.status === 'shipped' ? [] : truthLines(p);   // how old the report is: the stamp on the right says it
      if (p.exportError) { const x = el('p', 'pt-stale'); x.append(ic('triangle-alert'), document.createTextNode(' ' + String(p.exportError))); out.push(x); }   // a project the export could not read
      const PF = window.OSRC_HUB_PROOF; if (PF) PF.tileLines(p, { el, ic }).filter((n) => n.classList.contains('stop')).forEach((n) => out.push(n));
      return out;
    }
    const Q = typeof window.OSRC_HUB_QUEUE === 'function' ? window.OSRC_HUB_QUEUE(ctx, { decStale: decStaleInfo, decOld, nameInto, cmpDec, ageSpan, hasPct, cardStale: cardStaleInfo, shipEta, agents, over, endedAgo, bar: barOf, stamp: stampOf, notes: notesOf, render: () => renderHome() }) : null;

    const away = typeof window.OSRC_HUB_AWAY === 'function' ? window.OSRC_HUB_AWAY({ el, nameInto, ageSpan, go: (id) => ctx.go(id), render: () => { if (!ctx.current) renderHome(); } }) : null;
    function renderHome() {
      let awaySec = null;
      const projects = ctx.projects, db = ctx.db, go = ctx.go;
      const main = $('main'); main.replaceChildren();   // no hide(): an open card re-anchors after the render (keepHover)
      const live = projects.filter((p) => !over(p));
      const working = projects.filter((p) => agents(p) > 0);
      const shipped = projects.filter(over), left = shipped.filter((p) => p.status !== 'shipped').length;
      const q = Q ? Q.split(projects) : { now: [], older: [] }, all = q.now;
      const ph = el('header', 'ph home');
      const AT = window.OSRC_HUB_ATTN, sum = (k, xs) => (AT && AT[k] ? xs.reduce((a, p) => a + AT[k](p), 0) : 0);
      const others = (ctx.sessions || []).filter((s) => s.state === 'working' && s.harness !== 't3' && !projects.some((p) => p.id === s.projectId));
      const nAsk = all.length + sum('needs', projects), nStuck = sum('stuck', live), nWork = working.length + others.length;
      const err = ctx.pullErr, oldKey = /HTTP 40[13]/.test(err || '');   // a key from an older hub is not "hub down"
      const say = (n, one, many) => n + ' ' + (n === 1 ? one : many);
      const h1 = el('h1');
      if (!projects.length) h1.textContent = oldKey ? 'This tab is from an older Mission Control' : err ? 'Cannot reach the local hub' : db ? 'Nothing is running right now' : 'Sign in to see your projects';
      else if (nAsk) h1.append(el('span', 'swipe', say(nAsk, 'question', 'questions')), document.createTextNode(nAsk === 1 ? ' needs you' : ' need you'));
      else h1.textContent = nWork ? 'Nothing is waiting on you' : 'Nothing is running right now';
      const sub = !projects.length ? (oldKey ? 'Its key no longer opens the data. Press Reopen below, or run "outsourcerer mc".' : err ? 'Is hub serve running? (' + err + ')' : db ? 'This page fills in by itself the moment a Claude Code session hands work to Outsourcerer.' : 'Open this board on claude.ai while signed in.')
        : [nWork ? say(nWork, 'piece of work is', 'pieces of work are') + ' moving.' : live.length ? 'Nobody is working right now.' : left ? 'Everything you started has shipped or ended.' : 'Everything you started has shipped.',
          nStuck ? say(nStuck, 'agent is', 'agents are') + ' stuck, with nothing for you to answer.' : ''].filter(Boolean).join(' ');
      ph.append(h1, el('p', 'lede', sub));
      if (!projects.length && db && !err) {   // an empty page says how to start, never a blank
        const how = el('div', 'empty-how');
        const a = el('p', null, 'To start one, ask Claude Code to outsource a task, for example “outsource the test fixes to Codex”.');
        const b = el('p'); b.append(document.createTextNode('Or run it yourself: '), el('code', null, 'outsourcerer bg edit "fix the failing tests"'));
        how.append(a, b); ph.append(how);
      }
      main.append(ph);
      if (away && !err) { away.tick(projects); const w = away.view(projects); if (w) awaySec = w; }
      if (Q) {
        const sec = Q.queue(q, 'Waiting for your answer'); if (sec) main.append(sec);
        const later = ctx.reminders && ctx.reminders(projects); if (later) main.append(later);
        if (awaySec) main.append(awaySec);
        // A project you shipped stays shipped; while a session works on it again it also shows here.
        const active = live.filter((p) => !isQuiet(p)).concat(shipped.filter((p) => agents(p) > 0)), quiet = live.filter((p) => isQuiet(p));
        active.sort((a, b) => (agents(b) > 0) - (agents(a) > 0));   // working first; the export's order inside each group
        const list = active.length ? active : (!live.length ? shipped : []);
        if (list.length) { const s2 = el('section'); s2.append(el('h2', null, active.length ? 'Your projects' : left ? 'Shipped and ended' : 'Shipped'), Q.rows(list)); main.append(s2); }
        if (others.length && !err) { const s3 = el('section'); s3.append(el('h2', null, 'Also working now'), Q.sessions(others)); main.append(s3); }
        if (quiet.length) main.append(Q.fold('quiet-fold', 'mc-quiet-open', quiet.length + (quiet.length === 1 ? ' quiet project' : ' quiet projects'), Q.rows(quiet), false));
      }
      if (ctx.t3Threads && ctx.t3Threads.length) {
        const list = el('details');
        list.append(el('summary', null, 'T3 Code threads · read-only (' + ctx.t3Threads.length + ')'));
        for (const t of ctx.t3Threads) list.append(el('p', null, [t.name, t.model, t.state, t.key].join(' · ')));
        main.append(list);
      }
      if (live.length && shipped.length) main.append(el('p', 'foot', shipped.length + (left ? ' shipped or ended, listed under Shipped and ended' : ' shipped, listed under Shipped') + '.'));
      ctx.staleCheck(); paint();
    }

    return { renderHome, lede, refreshBtn, setShipped, utoast, doneBtn, sumLine, hasPct, agents, localStamp, freshText, projFresh, etaAsOf, sessionStamp };
  };
})();
