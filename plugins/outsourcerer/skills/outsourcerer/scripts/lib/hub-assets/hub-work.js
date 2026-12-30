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

  // One track run as several pieces (plan, build, speed, review) is one row that names its pieces.
  function join(xs) {
    const seen = new Map();
    xs.forEach((l) => { const k = [l.orch].concat(l.session || l.unnamed || l.team || l.attention === 'question' || l.attention === 'approval' ? l.id : [l.short, l.status, l.pct, l.attention]).join('\n'); if (seen.has(k)) seen.get(k).push(l); else seen.set(k, [l]); });
    return [...seen.values()].map((ls) => (ls.length < 2 ? ls[0] : Object.assign({}, ls[0], { pieces: ls })));
  }


  function refs(box, repo, raw, pr, el, seen) {
    const known = /^[\w.-]+\/[\w.-]+$/.test(repo || '');
    for (const match of String(raw || '').matchAll(/(?:^|[\s,#]|\/(?:issues|pull)\/)(\d+)\b/g)) {
      const n = match[1], key = [repo, pr, n].join('/');
      if (seen.has(key)) continue;
      seen.add(key);
      const a = el(known ? 'a' : 'span', 'ref', (pr ? 'PR #' : 'Issue #') + n);
      if (known) {
        a.href = 'https://github.com/' + repo + (pr ? '/pull/' : '/issues/') + n;
        a.target = '_blank';
        a.rel = 'noopener noreferrer';
      }
      box.append(a);
    }
  }
  function builder(l) {
    if (l.builder || l.provider || l.harness) return l.builder || l.provider || l.harness;
    const model = String(l.model || '');
    if (/devin/i.test(model)) return 'Devin';
    if (/gpt|codex/i.test(model)) return 'Codex';
    if (/opus|sonnet|haiku|claude/i.test(model)) return 'Claude';
    return model.split(/[\s/]/)[0] || 'Builder unknown';
  }
  function work({ el, ic, fold }) {
    const V = window.OSRC_HUB_VIEW;
    function row(p, l, group) {
      const key = [p.id, l.orch || '', l.id].join('--');
      const li = el('li', 'wrow'), bar = el('div', 'task-line');
      const more = el('div', 'task-detail'), pieces = l.pieces || [l];
      const raw = l.unnamed ? 'Unnamed task' : l.short || l.title || 'Task';
      const name = raw.replace(/^to (?:opus|sonnet|gpt|codex)\S*\s+(\w)/i, (_, c) => c.toUpperCase()).replace(/^Orch$/, 'Coordination');
      const b = el('button', 'task');
      b.id = 'lane-' + key;
      more.id = 'detail-' + key;
      b.setAttribute('aria-controls', more.id);
      function expand(open) {
        more.hidden = !open;
        b.setAttribute('aria-expanded', String(open));
      }
      expand(window.OSRC_HUB_FOLD.get(more.id));
      b.addEventListener('click', () => {
        window.OSRC_HUB_FOLD.set(more.id, more.hidden);
        expand(more.hidden);
      });
      const status = group === 'stuck' ? [V.reason(l), V.age(V.movement(l))].filter(Boolean).join(' · ') :
        l.status || (group === 'finished' ? 'Finished' : group === 'waiting' ? 'Not started' : 'In progress');
      const label = el('span');
      const builders = [...new Set(pieces.map(builder))].filter(b => group !== 'stuck' || b !== 'Builder unknown');
      label.append(el('strong', '', name), el('span', 'meta', [...builders, status,
        group === 'progress' && Number.isFinite(l.pct) ? l.pct + '%' : ''].filter(Boolean).join(' · ')));
      b.append(ic('chevron-right'), label);
      bar.append(b);
      const links = el('div', 'actions'), seenRefs = new Set(), details = new Set();
      for (const part of pieces) {
        const repo = part.repo || p.repo || p.history?.repo;
        refs(links, repo, part.issues, false, el, seenRefs);
        refs(links, repo, part.prs, true, el, seenRefs);
        const lines = [part.model, part.branch && 'Branch: ' + part.branch, part.reviewer && 'Reviewed by ' + part.reviewer,
          window.OSRC_HUB_PROOF?.stamp(part), part.proof?.why, ...(part.proof?.lines || []).slice(-4), part.reviewNeedsYou?.why,
          part.theme && p.themes?.find(t => t.k === part.theme)?.t, part.note];
        for (const w of part.team?.workers || []) lines.push([w.name, w.model, w.state].filter(Boolean).join(' · '));
        for (const line of lines.filter(Boolean)) {
          if (!details.has(line)) more.append(el('p', '', line));
          details.add(line);
        }
        if (part.session && /^[a-zA-Z0-9_.:-]+$/.test(part.session)) {
          const copy = el('button', '', 'Copy Terminal command');
          copy.addEventListener('click', async () => {
            const cmd = 'tmux attach -t ' + part.session;
            try { await navigator.clipboard.writeText(cmd); copy.textContent = 'Copied'; }
            catch { copy.textContent = cmd; }
          });
          more.append(copy);
        }
      }
      // A few links sit beside the task. A long list opens with its details.
      if (links.childElementCount > 3) more.prepend(links); else bar.append(...links.children);
      if (!more.childElementCount) more.append(el('p', '', 'No further details yet.'));
      li.append(bar, more);
      return li;
    }
    function append(main, v, group, title) {
      const xs = v[group];
      if (!xs.length) return;
      const list = rows => {
        const ul = el('ul', 'wlist');
        for (const l of rows) ul.append(row(v.p, l, group));
        return ul;
      };
      const key = 'work-' + group + '-' + v.p.id;
      if (group === 'finished' || group === 'waiting') {
        main.append(fold(key, title + ' (' + xs.length + ')', list(xs)));
        return;
      }
      const sec = el('section', group);
      sec.append(el('h2', '', title));
      if (group === 'stuck') sec.append(el('p', '', 'The lead session handles these tasks.'));
      const cap = group === 'progress' ? 8 : xs.length;
      sec.append(list(xs.slice(0, cap)));
      if (xs.length > cap) sec.append(fold(key, 'Show ' + (xs.length - cap) + ' more', list(xs.slice(cap))));
      main.append(sec);
    }
    return { append };
  }
  window.OSRC_HUB_WORK = Object.assign(work, { join });
})();
