/* Mission Control plans card helpers (0.16.3). Served from /assets/hub-plans.js; hub.html calls
   window.OSRC_HUB_PLANS.windows(row, el, ic) and falls back to its single "Renews" line when this file
   is missing. Every metered window (Claude and Codex 5-hour + weekly, Devin today + week,
   Antigravity's model groups) gets a bar with what is left and its own renew time. */
(function () {
  const SHORT = { claude5h: '5 hours', claude7d: 'Week', codex5h: '5 hours', codexwk: 'Week' };
  const DAY = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'], MON = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  const two = (n) => String(n).padStart(2, '0');
  // renew(epoch s) -> "today · 18:40" | "tomorrow · 09:10" | "in 4 days · Thu 19 Nov", viewer's local time; "" when past.
  function renew(t) {
    const ms = Number(t) > 1e11 ? Number(t) : Number(t) * 1000; if (!isFinite(ms) || ms <= Date.now()) return '';
    const d = new Date(ms), n = new Date(), day = (x) => Math.round(new Date(x.getFullYear(), x.getMonth(), x.getDate()) / 864e5);
    const k = day(d) - day(n), hm = two(d.getHours()) + ':' + two(d.getMinutes());
    return k === 0 ? 'today · ' + hm : k === 1 ? 'tomorrow · ' + hm : 'in ' + k + ' days · ' + DAY[d.getDay()] + ' ' + d.getDate() + ' ' + MON[d.getMonth()];
  }
  function list(l) {
    const w = l && l.windows && typeof l.windows === 'object' ? l.windows : {};
    return Object.keys(w).map((k) => Object.assign({ k }, w[k] || {}))
      .filter((x) => typeof x.left === 'number' || x.note);
  }
  // Model-group names as Antigravity prints them, shortened for a 260px rail.
  const short = (t) => String(t || '').replace(/Claude and GPT Models/i, 'Claude/GPT').replace(/Gemini Models/i, 'Gemini').replace(/ · 5 hours$/, ' · 5h');
  // "in 4 days · Thu 3 Dec" -> "Thu 3 Dec"; today and tomorrow keep their time.
  const when = (w) => (w.renews || renew(w.renews_at)).replace(/^in \d+ days · /, '');
  // How long a window runs, from its label or key; 0 = unknown, and then no pace is claimed.
  const HOURS = (w) => { const t = (w.label || '') + ' ' + w.k; return /5 ?h/i.test(t) ? 5 : /today|day$/i.test(t) ? 24 : /week|wk|7d/i.test(t) ? 168 : 0; };
  // Will it last? Compares what is used with how much of the window has passed. even = the percent that would be
  // left with even use (the tick on the bar). Nothing is projected from the first tenth of a window.
  function pace(w, now) {
    const h = HOURS(w), at = Number(w.renews_at) * 1000, left = Math.max(0, Math.min(100, w.left)), n = now || Date.now();
    if (left <= 10) return { tone: 'lb-out' };
    if (!h || !at || at <= n) return { tone: left <= 25 ? 'lb-low' : 'lb-ok' };
    const gone = 1 - (at - n) / (h * 36e5), used = 100 - left, even = Math.max(0, Math.min(100, 100 - gone * 100));
    if (gone < 0.1 || used < 5) return { tone: 'lb-ok', even };
    const out = at - h * 36e5 + (gone / (used / 100)) * h * 36e5;   // when it would hit zero at this rate
    return used / gone > 110 && at - out > h * 36e5 * 0.1 ? { tone: 'lb-low', even, out } : { tone: 'lb-ok', even };
  }
  // A clock time for today and tomorrow, else the weekday.
  const clock = (ms) => { const d = new Date(ms); return two(d.getHours()) + ':' + two(d.getMinutes()); };
  const inDays = (ms) => { const a = new Date(), b = new Date(ms); return Math.round((new Date(b.getFullYear(), b.getMonth(), b.getDate()) - new Date(a.getFullYear(), a.getMonth(), a.getDate())) / 864e5); };
  const dayOf = (ms) => { const k = inDays(ms); return k <= 0 ? clock(ms) : k === 1 ? 'tomorrow ' + clock(ms) : DAY[new Date(ms).getDay()]; };
  // A plan is one or more tanks. Windows over the same models (5 hours and week) are one tank, and the one with
  // least left is what stops you, so only that one is drawn; Antigravity's two model groups are two tanks.
  function tanks(l) {
    const by = new Map();
    list(l).forEach((w) => { const t = short(w.label || SHORT[w.k] || w.k), i = t.indexOf(' · '), g = i > 0 ? t.slice(0, i) : '', a = by.get(g) || []; a.push(Object.assign({ name: g, span: i > 0 ? t.slice(i + 3) : t }, w)); by.set(g, a); });
    return Array.from(by.values(), (a) => a.reduce((m, w) => (typeof w.left === 'number' && (typeof m.left !== 'number' || w.left < m.left) ? w : m)));
  }
  function bar(w, p) {
    const left = Math.max(0, Math.min(100, w.left)), b = document.createElement('span'), f = document.createElement('span');
    b.className = 'lbar ' + p.tone; f.className = 'lbf'; f.style.width = left + '%'; b.append(f);

    b.setAttribute('role', 'img'); b.setAttribute('aria-label', Math.round(left) + '% left');
    return b;
  }
  // The sentence under a tank: only when something is wrong, so a healthy plan stays two short lines.
  function says(w, p) {
    const at = Number(w.renews_at) * 1000;
    if (p.tone === 'lb-out') return (w.left <= 0 ? 'Used up' : 'Nearly out') + (at > Date.now() ? ' until ' + dayOf(at) : '');
    if (p.out && p.out < at) return 'At this pace, empty ' + (inDays(p.out) <= 1 ? 'by ' : 'on ') + dayOf(p.out);
    return '';
  }
  // The one word for a plan. "Out" only when nothing is left or your own cap stopped it: 10% left is nearly out.
  function word(l, words) {
    const n = tanks(l).map((w) => w.left).filter((x) => typeof x === 'number');
    return l.state === 'out' && !l.cap && n.length && Math.min(...n) > 0 ? 'Nearly out' : words[l.state || 'ok'] || l.state;
  }
  const left = (w) => { const n = document.createElement('span'), u = document.createElement('span'); n.className = 'lfn'; n.textContent = Math.round(w.left) + '%'; u.className = 'lfu'; u.textContent = ' left'; n.append(u); return n; };
  // Sidebar: name and percent on one line, the bar and its reset on the next.
  // A reading too old to trust arrives as "unknown": no bar, because a bar reads as a live number.
  function rows(l, el, name) {
    if (l && l.state === 'unknown') return null;
    const ts = tanks(l).filter((w) => typeof w.left === 'number'); if (!ts.length) return null;
    return ts.map((w, i) => {
      const p = pace(w), t = el('span', 'tank'), nm = el('span', 'nm'); nm.append(name(i), el('span', 'nmt', (l.name || l.id) + (w.name ? ' · ' + w.name : '')));
      const r = when(w); t.append(nm, left(w), bar(w, p), el('span', 'lwr', r ? r.replace(/^(today|tomorrow) · /, (m, d) => (d === 'today' ? '' : 'tomorrow ')) : w.span));
      const s = says(w, p); if (s) t.append(el('span', 'lsay', s));
      return t;
    });
  }
  // Hover card: every window of the plan, each with its bar and reset.
  function windows(l, el) {
    const ws = l && l.state === 'unknown' ? [] : list(l);   // too old to trust: its age in words, no bar
    if (!ws.length) return l && l.short ? el('span', 'lwhy', l.short) : null;
    const box = el('span', 'lwins');
    ws.forEach((w) => {
      const line = el('span', 'lwin'); line.append(el('span', 'lwl', short(w.label || SHORT[w.k] || w.k)));
      if (typeof w.left === 'number') { const t = when(w); line.append(el('span', 'lwv', Math.round(w.left) + '% left'), bar(w, pace(w))); if (t) line.append(el('span', 'lwr', 'Resets ' + t)); }
      else { line.append(el('span', 'lwv lwn', /paused/i.test(w.note || '') ? 'Paused' : (w.note || ''))); if (w.note) line.title = w.note; }
      box.append(line);
    });

    return box;
  }
  function startChecks(button, refresh) {
    async function check() {
      if (button.disabled) return;
      button.disabled = true;
      if (button.dataset) button.dataset.state = 'checking';   // renderLimits reads this: the stamp yields to the one 'Checking…' state
      button.textContent = 'Checking…';
      try {
        await refresh();
        button.textContent = 'Recheck';
      } catch {
        button.textContent = 'Retry';
      } finally {
        button.disabled = false;
        if (button.dataset) button.dataset.state = 'idle';
      }
    }
    button.hidden = false;
    button.onclick = check;
    check();
    const timer = setInterval(check, 300000);
    return () => clearInterval(timer);
  }
  function summary(l) {
    if (l.state === 'unknown') return { text: l.stale && l.left ? l.left : 'No current reading', low: false };
    const cap = Number(String(l.cap ?? '').match(/(?:^|<=)\s*(\d+(?:\.\d+)?)%?$/)?.[1]);
    const used = l.used ?? (100 - parseFloat(l.left));
    const left = l.usable ?? (Number.isFinite(used) ? Math.max(0, (Number.isFinite(cap) ? cap : 100) - used) : null);
    const low = !!(l.low || l.cap_tripped || ['out','low'].includes(l.state) || left != null && left <= 25);
    const amount = Number.isFinite(left) ? Number(left.toFixed(1)) + '% left' : '';
    const text = Number.isFinite(cap) && amount ? amount + ' before your ' + cap + '% cap' :
      left === 0 || l.state === 'out' && !amount ? 'Used up' : amount || l.left || (l.paid ? 'Pay per use' : 'No current reading');
    return { text: left > 0 && left <= 10 && !Number.isFinite(cap) ? text + ' · Nearly out' : text, low };
  }
  function plan(l, el) {
    const row = el('details', 'lrow'), title = el('summary');
    row.id = 'lim-' + l.id;
    const { text, low } = summary(l);
    const label = word(l, { unknown: 'No reading', ok: 'Available', low: 'Running low', out: 'Used up' });
    row.setAttribute('aria-label', (l.name || l.id) + ': ' + (text.includes('Nearly out') ? 'Nearly out' : label) + ', ' + text);
    if (low) row.classList.add('low');
    title.append(el('strong', '', l.name || l.id), el('span', '', text));
    if (l.renews && l.state !== 'unknown') title.append(el('span', '', 'Resets ' + l.renews.replace(/^in \d+ days · /, '')));
    row.append(title);
    const detail = windows(l, el);
    if (detail) row.append(detail);
    if (l.source) row.append(el('span', '', 'Source: ' + l.source));
    const F = window.OSRC_HUB_FOLD;
    if (F) {
      row.open = F.get(row.id);
      row.addEventListener('toggle', () => F.set(row.id, row.open));
    }
    return row;
  }
  window.OSRC_HUB_PLANS = { summary, plan, windows, rows, word, tanks, pace, says, list, renew, startChecks };
})();
