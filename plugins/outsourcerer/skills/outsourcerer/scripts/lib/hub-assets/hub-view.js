/* Shared display rules for current exports and snapshots saved before the new fields. */
(function () {
  'use strict';
  const day = 86400000;
  const ms = t => typeof t === 'number' ? (t > 1e11 ? t : t * 1000) : Date.parse(t || '') || 0;
  const number = (n, word) => n + ' ' + word + (n === 1 ? '' : 's');
  function age(t) {
    if (!ms(t)) return '';
    const m = Math.max(0, Math.floor((Date.now() - ms(t)) / 60000));
    return m < 1 ? 'just now' : (m < 60 ? number(m, 'minute') :
      m < 1440 ? number(Math.floor(m / 60), 'hour') : number(Math.floor(m / 1440), 'day')) + ' ago';
  }
  const date = t => new Date(ms(t)).toLocaleDateString('en-GB', { day: 'numeric', month: 'short' });
  const heard = p => ms(p.reportedAt) || ms(p.boardUpdated) || ms(p.updatedAt);
  function stale(at) {
    const minutes = Math.floor((Date.now() - ms(at)) / 60000);
    return ms(at) && minutes > 45 ? 'No update for ' + age(at).replace(/ ago$/, '') : '';
  }
  // Silence only matters while work claims to be running. A resting project just says when it was last heard.
  const warning = v => v.live && v.p.status !== 'shipped' ? stale(Math.max(ms(v.p.updatedAt), heard(v.p))) : '';
  const stamp = (p, v) => v && warning(v) || (heard(p) ? 'Last heard ' + age(heard(p)) : 'No report yet');
  // Translate display text only. Keys, question revisions, URLs and submitted answers stay verbatim.
  const words = { lane: 'task', track: 'task', orchestrator: 'lead session', board: 'plan',
    gate: 'check', delegate: 'agent', unowned: 'without a project' };
  function plain(s) {
    return String(s ?? '').replace(/^\p{Extended_Pictographic}\S*\s+/u, '').replace(/\s*—\s*/g, ', ').replace(/\b(lane|track|orchestrator|board|gate|delegate|unowned)(s?)\b/gi,
      (_, k, many) => words[k.toLowerCase()] + many).replace(/\b(\d{2,}) h\b/g, (s, n) => n >= 24 ? number(Math.floor(n / 24), 'day') : s);
  }
  const irreversible = d => d.risk === 'irreversible' || d.irreversible === true ||
    /\birreversible\b|cannot be undone|can.t be undone/i.test([d.q, d.why, d.rec].join(' '));
  const order = (a, b) => Number(irreversible(b.d)) - Number(irreversible(a.d)) || ms(b.d.askedAt) - ms(a.d.askedAt);
  function estimate(p) {
    const said = ms(p.etaSaid) || heard(p), s = String(p.eta || '').trim();
    if (!s || !window.OSRC_HUB_CLEAN.timelike(s) || p.etaPast || !said) return '';
    const duration = /^(?:about |in |within |~)?(\d+(?:\.\d+)?)\s*(h|hrs?|hours?|m|mins?|minutes?|d|days?)$/i.exec(s);
    const clock = /^(?:about |by |at )?(\d{1,2}):(\d{2})$/.exec(s);
    let end;
    if (duration) end = said + Number(duration[1]) * ({ h: 3600000, m: 60000, d: day })[duration[2][0].toLowerCase()];
    else if (clock) end = new Date(said).setHours(+clock[1], +clock[2], 0, 0);
    else if (/^\d{4}-\d\d-\d\dT/.test(s)) end = ms(s);
    else if (Date.now() - said < day && /\d:\d\d|\d\s*(?:am|pm)\b/i.test(s) && p.etaPast === false) return s;
    if (!(end > Date.now())) return '';
    return (new Date(end).toDateString() === new Date().toDateString() ? '' : date(end) + ', ') +
      new Date(end).toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' });
  }
  const reasons = { approval: 'Approval is on hold', question: 'The lead session needs to answer',
    proof: 'Checks stopped', review: 'Review ended without a verdict', limit: 'Usage limit reached',
    stalled: 'No progress', failed: 'Task failed', blocked: 'Work stopped' };
  function reason(l) {
    const text = String(l.why || '').trim();
    return text && !/^[{[]/.test(text) ? text.replace(/\.$/, '') : reasons[l.attention] || reasons[l.state] || 'Work stopped';
  }
  const movement = l => ms(l.since) || ms(l.activeAt) || (Number.isFinite(l.stateAgeMin) ? Date.now() - l.stateAgeMin * 60000 : ms(l.startedAt));
  function grouped(p) {
    const g = { stuck: [], progress: [], waiting: [], finished: [] };
    const stalls = new Map((p.alerts || []).filter(a => a.kind === 'stalled' && a.lane).map(a => [a.lane, a]));
    const lanes = p.lanes || [];
    const known = new Set(lanes.map(l => (l.orch || p.id) + '/' + l.id));
    const jobs = [...(p.jobsWaiting || []), ...(p.proofStops || [])].filter(l => {
      const key = (l.orch || p.id) + '/' + l.id;
      if (known.has(key)) return false;
      known.add(key);
      return true;
    });
    const list = window.OSRC_HUB_WORK.join(lanes);
    for (let l of list.concat(jobs)) {
      const alert = stalls.get(l.id) || stalls.get(l.lane);
      if (alert) {
        stalls.delete(alert.lane);
        if (!l.since && l.attention === 'stalled') l = { ...l, since: alert.since };
      }
      const stage = window.OSRC_HUB_STAGE(l);
      if (l.proof?.stopped || l.reviewNeedsYou) g.stuck.push({ ...l, attention: l.proof?.stopped ? 'proof' : 'review' });
      else if (reasons[l.attention] || reasons[l.state] || stage === 'failed' || /^blocked\b/i.test(l.status) && stage !== 'done') g.stuck.push(l);
      else if (stage === 'done' || l.ended || l.state === 'done') g.finished.push(l);
      else if (stage === 'wait' || /^not moving yet/i.test(l.status)) g.waiting.push(l);
      else g.progress.push(l);
    }
    for (const alert of stalls.values()) {
      if (p.status === 'shipped' && ms(alert.since) <= ms(p.shippedAt)) continue;
      g.stuck.push({ id: alert.lane, short: 'Stopped task', attention: 'stalled', since: alert.since });
    }
    for (const d of p.decisions || []) {
      if ((d.mainWait || d.ask === 'lead') && d.status !== 'done' && d.q)
        g.stuck.push({ ...d, short: d.q, why: d.mainWait ? 'Open the original session to respond' : reasons.question, since: d.askedAt });
    }
    return { ...g, total: p.counts?.total ?? list.length, done: p.counts?.finished ?? g.finished.length };
  }
  const progress = v => v.closed ? '' : v.total ? v.done + ' of ' + v.total + ' finished' : Number.isFinite(v.p.pct) ? v.p.pct + '%' : '';
  function project(p, open, sessions) {
    const g = grouped(p), linked = sessions.filter(s => s.projectId === p.id);
    const shippedAt = ms(p.shippedAt), shipped = p.status === 'shipped';
    const agents = shipped && !p.reopened && !p.active ? 0 : p.sessionsNow ?? p.liveLanes ?? 0;
    const live = !!(linked.length || p.active || agents || p.counts?.working ||
      (p.active == null && (p.liveLanes || p.orchestrators?.some(o => o.state === 'working') ||
        g.progress.some(l => l.state === 'working' || l.session && l.attention === 'working'))));
    if (shipped && !p.reopened && !live) {
      g.stuck = g.stuck.filter(l => p.shippedBy !== 'user' && movement(l) > shippedAt);
    }
    const fresh = open.some(d => ms(d.askedAt) > shippedAt);
    const reopened = shipped && (live || fresh || g.stuck.length || p.reopened);
    const closed = shipped && !reopened;
    const quiet = !closed && !live && !g.stuck.length && !open.length && !p.reopened &&
      (p.quiet || p.status === 'idle' || p.status === 'paused') && Date.now() - heard(p) > day;
    const eta = closed ? '' : estimate(p);
    const said = ms(p.etaSaid) || heard(p);
    const last = said && (p.etaPast || p.eta && window.OSRC_HUB_CLEAN.timelike(p.eta)) ? ' Last estimate was ' + date(said) + '.' : '';
    const finish = eta ? 'Estimated finish ' + eta + '.' : 'No current end time.' + last;
    // A shipped project's old release plan predates the new activity.
    const recent = !shipped && !p.cardStale && Date.now() - heard(p) < day;
    const detail = [linked[0]?.title, g.progress.find(l => l.state === 'working')?.short,
      recent && p.next, recent && p.tagline].find(s => s && s !== p.name);
    // Loose runs share no goal, so they get a count and no finish line.
    const summary = p.id === 'unowned' && g.stuck.length ? number(g.stuck.length, 'run') + ' stopped.' : closed ? 'Shipped.' : p.reopened || (live ? (detail || (shipped ? 'Work has resumed.' : 'Work is underway.')) :
      g.stuck.length ? 'Work has stopped.' : open.length ? 'Waiting for your decision.' :
      p.status === 'paused' ? 'Paused.' : p.tagline || 'Nobody is working right now.');
    return { p, open, ...g, linked, live, closed, quiet, eta, finish, agents, summary: String(summary).replace(/([^.!?])$/, '$1.') };
  }
  window.OSRC_HUB_VIEW = { ms, number, age, date, stale, warning, stamp, plain, irreversible, order, reason, movement, progress, project };
})();
