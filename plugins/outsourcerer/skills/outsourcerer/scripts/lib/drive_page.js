// Evaluated in the page. Both arguments are JSON data, never source or selectors.
(function inspect(op, target) {
  const clean = s => (s || '').replace(/\s+/g, ' ').trim();
  const text = e => clean(e.innerText);
  const name = e => {
    const ids = clean(e.getAttribute('aria-labelledby'));
    const refs = ids && ids.split(' ').map(id => document.getElementById(id)?.textContent).join(' ');
    return clean(refs || e.getAttribute('aria-label') ||
      (e.labels && Array.from(e.labels).map(text).join(' ')) || e.alt ||
      (e.tagName === 'INPUT' && /submit|button/.test(e.type) && e.value) || e.title);
  };
  const shown = e => {
    const r = e.getBoundingClientRect();
    if (!r.width || !r.height || getComputedStyle(e).visibility !== 'visible') return false;
    for (let p = e; p; p = p.parentElement) {
      if (getComputedStyle(p).opacity === '0' || p.hidden) return false;
    }
    return true;
  };
  if (!document.body) return {problem: 'Page has no body yet'};
  const width = document.documentElement.clientWidth;
  const all = Array.from(document.body.getElementsByTagName('*')).filter(e => e instanceof HTMLElement && shown(e));
  if (op === 'summary') {
    const disabled = all.filter(e => e.disabled || e.getAttribute('aria-disabled') === 'true')
      .map(e => (name(e) || text(e)) + ' disabled').slice(0, 4);
    return [...disabled, text(document.body).slice(0, 260)].join('. ');
  }
  if (op === 'expect nothing overflows sideways') {
    const excess = Math.max(document.documentElement.scrollWidth, document.body.scrollWidth) - width;
    if (excess > 1) return {problem: 'Content extends ' + excess + 'px beyond the screen'};
    for (const e of all) {
      if (!e.matches('button, input, textarea, h1, h2, [role="dialog"], main, aside, article, section, form, div')) continue;
      const r = e.getBoundingClientRect();
      if (r.left < -1 || r.right > width + 1) {
        // A horizontally scrolling list may intentionally extend past its frame.
        let p = e.parentElement;
        while (p && p !== document.body && !/auto|scroll/.test(getComputedStyle(p).overflowX)) p = p.parentElement;
        if (!p || p === document.body || p.scrollWidth <= p.clientWidth)
          return {problem: 'Off screen: ' + (name(e) || text(e)).slice(0, 80)};
      }
    }
    return {};
  }
  const wanted = clean(target).toLowerCase();
  const byText = op === 'expect text' || op === 'wait for text';
  const matches = all.filter(e => byText ? text(e).toLowerCase().includes(wanted) :
    name(e).toLowerCase() === wanted || text(e).toLowerCase() === wanted);
  if (op === 'expect not visible') return matches.length ? {problem: target + ' is still visible'} : {};
  const action = 'button, a[href], input, textarea, select, summary, [role="button"], [tabindex], [contenteditable="true"]';
  const found = matches.find(e => e.matches(action)) || matches.pop();
  if (!found) return {problem: 'Cannot find ' + target};
  if (byText) return {};
  const e = found.closest(action) || found;
  if (op !== 'hit') e.scrollIntoView({block: 'center', inline: 'nearest', behavior: 'instant'});
  const r = e.getBoundingClientRect();
  const x = r.left + r.width / 2, y = r.top + r.height / 2;
  if (r.left < -1 || r.right > width + 1 || y < 0 || y > innerHeight)
    return {problem: target + ' is off screen'};
  const hit = document.elementFromPoint(x, y);
  if (!hit || !e.contains(hit))
    return {problem: target + ' is covered by ' + (hit && (name(hit) || text(hit) || hit.tagName) || 'another panel').slice(0, 80)};
  if (op !== 'expect visible' && (e.matches(':disabled') || e.getAttribute('aria-disabled') === 'true'))
    return {problem: target + ' disabled'};
  return {x, y};
})
