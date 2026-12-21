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
  const tone = (left) => (left <= 10 ? 'lb-out' : left <= 50 ? 'lb-low' : 'lb-ok');
  // One bar per window: label, how much is left, and when it renews. A plan with no meter gets one
  // plain line saying why (l.short), so a word never sits where a number belongs without a reason.
  function windows(l, el, ic) {
    const ws = list(l);
    if (!ws.length) return l && l.short ? el('span', 'lwhy', l.short) : null;
    const box = el('span', 'lwins');
    ws.forEach((w) => {
      const line = el('span', 'lwin');
      line.append(el('span', 'lwl', short(w.label || SHORT[w.k] || w.k)));
      if (typeof w.left === 'number') {
        const left = Math.max(0, Math.min(100, w.left));
        const bar = el('span', 'lbar ' + tone(left)), fill = el('span', 'lbf'); fill.style.width = left + '%'; bar.append(fill);
        bar.setAttribute('role', 'img'); bar.setAttribute('aria-label', Math.round(left) + '% left');
        line.append(bar, el('span', 'lwv', Math.round(left) + '%'));
        const t = when(w);
        if (t && left < 100) { const rn = el('span', 'lwr'); if (ic) rn.append(ic('rotate-ccw')); rn.append(document.createTextNode((left <= 0 ? 'back ' : '') + t)); line.append(rn); }
      } else {
        line.append(el('span', 'lwv lwn', /paused/i.test(w.note || '') ? 'Paused' : (w.note || '')));
        if (w.note) line.title = w.note;
      }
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
  window.OSRC_HUB_PLANS = { windows, list, renew, startChecks };
})();
