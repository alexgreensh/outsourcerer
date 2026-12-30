/* Mission Control project page: the work itself. Every track is one row in the group that says where it
   stands; what is finished folds away. Served from /assets/hub-work.js (script-src 'self'). No network.
   Boards write statuses in their own words ("Landed", "Checked and merged", "Round 6 in review"), so
   stage() reads the words; lib/hub-truth.sh (dword) reads them the same way for the export. The export also
   knows the job behind the track, so where it names a stage it wins. One exception: a track being fixed after
   review counts as working there (an agent is on it) and stays with the reviews here. */
(function () {
  'use strict';
  const END = '(?=$|[,.;:!]| [(\u2013\u2014-])', ON = /^(blocked|waiting|parked|paused|on hold) (on|by|for|until) .*/;   // "Blocked by CI" is blocked
  const TO = /^(checked and merged|merged|landed|shipped|released|done|finished|completed?|closed|failed|crashed) (to|in) .*/;   // "Merged to main"
  const NUM = /^(checked and merged|merged|landed|shipped|released) (#|v)\d.*|^(failed) \d.*/;   // "Merged #12", "Failed 2 tests"; "Done 2 of 5" is not done
  const RULE = [
    ['done', new RegExp('^(checked and merged|merged|done|landed|shipped|released|live|finished|completed?|cancell?ed|closed|stopped|interrupted|aborted|skipped)' + END)],
    ['failed', new RegExp('^(failed|errored|error|timed out|timeout|wedged|crashed|killed|rejected)' + END)],
    ['wait', new RegExp('^(idle|queued|planned|to ?do|waiting|parked|paused|permission-blocked|blocked|can.t check|not started|on hold)' + END)],
    ['review', new RegExp('^(fixing review|fixing|reviewing|in review|review|reviewed|approved|unverified|done\\?|ready|ready to merge|ready for review|handed in)' + END)],
  ];
  const SAYS = { finished: 'done', failed: 'failed', ready: 'review', waiting: 'wait' };
  // stage(lane) -> done | failed | wait | review | work.
  function stage(l) {
    const s = String((l && l.status) || '').trim().toLowerCase().replace(/^round \d+ /, '').replace(ON, '$1').replace(TO, '$1').replace(NUM, '$1$3');
    const says = SAYS[l && l.attention]; if (says) return says;
    for (const [k, r] of RULE) if (r.test(s)) return k;
    return 'work';
  }
  window.OSRC_HUB_STAGE = stage;

  const GROUPS = [['you', 'Waiting on you'], ['stuck', 'Stuck'], ['failed', 'Failed'], ['work', 'Being built'], ['review', 'In review'], ['wait', 'Not moving yet'], ['done', 'Finished']];
  const WHY = { approval: 'Needs an approval', question: 'Asked its lead session a question', proof: 'Its checks failed three times', review: 'Its review ended without a verdict',
    stalled: 'Stopped, and a reminder did not wake it', limit: 'Hit a usage limit' };
  const DAY = 86400, since = (l) => { const h = l.since ? (Date.now() / 1000 - (l.since > 1e11 ? l.since / 1000 : l.since)) : 0; return h >= 3600 ? 'for ' + (h >= 2 * DAY ? Math.floor(h / DAY) + ' days' : Math.floor(h / 3600) + ' h') : ''; };
  const held = (g) => g === 'you' || g === 'stuck';
  const CAP = 8;
  // A chip that only repeats its group's name is noise; "Fixing review" or "Ready to merge" is news.
  const PLAIN = /^(building|running|working|review|in review|done|merged|failed)$/i;
  // One track run as several pieces (plan, build, speed, review) is one row that names its pieces.
  function join(xs) {
    const seen = new Map();
    xs.forEach((l) => { const k = [l.orch].concat(l.session || l.unnamed || l.team ? l.id : [l.short, l.status, l.pct]).join('\n'); if (seen.has(k)) seen.get(k).push(l); else seen.set(k, [l]); });
    return [...seen.values()].map((ls) => (ls.length < 2 ? ls[0] : Object.assign({}, ls[0], { pieces: ls })));
  }

  // How many tracks stand at each step of the board's flow. The step that names the status gets it; a status
  // no step names goes to the first step holding a word of the same stage, so no track goes missing.
  function steps(flow, lanes) {
    const words = flow.map((s) => (s && Array.isArray(s.match) ? s.match : []).map((w) => String(w).toLowerCase())), out = flow.map(() => []);
    join(lanes).forEach((l) => {
      const w = String(l.status || 'Building').trim().toLowerCase(), g = stage(l); let i = words.findIndex((m) => m.includes(w));
      if (i < 0) i = words.findIndex((m) => m.some((x) => stage({ status: x }) === g));
      if (i >= 0) out[i].push(l);
    });
    return out;
  }

  window.OSRC_HUB_WORK = function (ctx) {
    const { el, chip, refs, fold, pctOk } = ctx;

    function row(p, l, g) {
      const li = el('li', 'wrow g-' + g); const key = p.id + '--' + (l.orch && l.orch !== p.id ? l.orch + '--' : '') + l.id; li.id = 'lane-' + key; li.tabIndex = 0;
      if (g === 'you') { li.dataset.wait = 'l:' + key; li.tabIndex = -1; }
      const st = String(l.status || (g === 'work' ? 'Building' : '')), long = st.length > 22;   // a sentence is a note, not a label
      const main = el('div', 'w-main'), nm = el('span', 'w-nm', l.short || l.id); main.append(nm);
      const rf = refs(l.repo || p.repo, [l.issues, l.prs].filter(Boolean).join(' ')); if (rf) nm.append(rf);
      const themes = p.themes || [], uniq = (xs) => [...new Set(xs.filter(Boolean))].join(', '), ls = l.pieces || [l];
      const th = uniq(ls.map((x) => x.theme && ((themes.find((t) => t.k === x.theme) || {}).t || (themes.length ? '' : x.theme))));
      const sub = [held(g) ? [WHY[l.attention], since(l)].filter(Boolean).join(' ') : '', long ? st : '', l.pieces ? l.pieces.length + ' pieces' + (th ? ': ' + th : '') : th, uniq(ls.map((x) => x.model))].filter(Boolean).join(' · ');
      if (sub) main.append(el('span', 'w-sub', sub));
      if (l.team && Array.isArray(l.team.workers)) {
        const t = l.team;
        const cash = Number(t.cap) > 0 ? ' · $' + t.spent + '/$' + t.cap : '';
        main.append(el('span', 'w-sub', 'Team · ' + t.used + '/' + t.total + ' started · ' + t.limit + ' at once' + cash));
        t.workers.forEach((w) => main.append(el('span', 'w-sub',
          '↳ ' + [w.name, w.model, w.state, w.exit == null ? '' : 'exit ' + w.exit].filter(Boolean).join(' · '))));
      }
      const side = el('div', 'w-side');
      if (g !== 'done' && g !== 'wait' && pctOk(l)) side.append(el('span', 'w-pct', l.pct + '%'));   // "merged, 95%" says two things at once
      if (st && !long && !PLAIN.test(st) && !(g === 'stuck' && /^(idle|blocked)$/i.test(st))) side.append(chip(st.charAt(0).toUpperCase() + st.slice(1)));
      if (l.session && g !== 'done') side.append(ctx.openBtn(p, l));
      li.append(main, side); ctx.detail(li, l);
      li.setAttribute('aria-label', [l.short || l.id, st, held(g) && WHY[l.attention]].filter(Boolean).join(', '));
      return li;
    }

    function section(p, lanes, band) {
      const gone = p.life === 'left' && p.status !== 'shipped';   // its session ended, so nothing here will start
      const by = {}; GROUPS.forEach(([k]) => { by[k] = []; });
      // What waits on you comes first whatever its status says: a finished job can still need your verdict.
      lanes.concat(p.jobsWaiting || []).forEach((l) => { const b = band(p, l); by[held(b) ? b : stage(l)].push(l); });
      GROUPS.forEach(([k]) => { if (!held(k)) by[k] = join(by[k]); });   // each waiting one keeps its row, so rows and count agree
      const sec = el('section', 'work'); sec.append(el('h2', null, 'The work'));
      const n = (k) => by[k].length, line = [n('stuck') && n('stuck') + ' stuck', n('work') && n('work') + ' being built', n('review') && n('review') + ' in review', n('wait') && n('wait') + (gone ? ' left unfinished' : ' not moving yet'), n('done') && n('done') + ' finished'].filter(Boolean).join(', ');
      if (line) sec.append(el('p', 'sub', line + '.'));
      GROUPS.forEach(([k, t]) => {
        const xs = by[k]; if (!xs.length) return;
        const list = (ys) => { const ul = el('ul', 'wlist'); ys.forEach((l) => ul.append(row(p, l, k))); return ul; };
        const label = (gone && k === 'wait' ? 'Left unfinished' : t) + ' (' + xs.length + ')';
        if (k === 'done' || k === 'wait') { sec.append(fold('mc-w-' + k + '-' + p.id, label, list(xs), k === 'wait' && !n('work') && !n('review'))); return; }
        const box = el('div', 'wgroup'); box.append(el('h3', null, label), list(xs.slice(0, held(k) ? xs.length : CAP)));
        if (!held(k) && xs.length > CAP) box.append(fold('mc-w-' + k + '-' + p.id, (xs.length - CAP) + ' more', list(xs.slice(CAP)), false));
        sec.append(box);
      });
      return sec;
    }
    return { section };
  };
  window.OSRC_HUB_WORK.steps = steps;
  // The percentage is the newest board's. A card merged from several sessions lists more tracks than that board has.
  window.OSRC_HUB_WORK.avg = (p) => 'Average across ' + ((p.lanes || []).length > p.boardTracks ? 'the ' + p.boardTracks + ' track' + (p.boardTracks === 1 ? '' : 's') + ' of the newest board'
    : p.boardTracks + ' work track' + (p.boardTracks === 1 ? '' : 's'));
})();
