// hub_tanks.js <assets dir>: the plan tanks (hub-plans.js), the one fold (hub-queue.js) in node with a small DOM stub.
// Prints PASS/FAIL lines. Driven by test_hub_tanks.sh. No browser, no network.
'use strict';
const fs = require('fs'), vm = require('vm'), dir = process.argv[2];
let fail = 0;
const ok = (c, m, got) => { if (!c) fail++; console.log((c ? 'PASS: ' : 'FAIL: ') + m + (c || got === undefined ? '' : ' (got ' + JSON.stringify(got) + ')')); };
class El {
  get classList() { return { add: c => { this.className += ' ' + c; } }; }
  constructor(t) { this.tagName = t; this.children = []; this.attrs = {}; this.className = ''; this.style = {}; this._t = ''; this.on = {}; this.scrolled = 0; this.top = 0; }
  append(...x) { x.forEach((c) => this.children.push(c)); }
  setAttribute(k, v) { this.attrs[k] = v; }
  addEventListener(t, f) { this.on[t] = f; }
  getBoundingClientRect() { return { top: this.top }; }
  scrollIntoView() { this.scrolled++; }
  set textContent(v) { this._t = String(v); }
  get textContent() { return this._t + this.children.map((c) => c.textContent).join(' '); }
  all(c) { return this.children.flatMap((x) => (x.className.split(' ').includes(c) ? [x] : []).concat(x.all(c))); }
}
const el = (t, c, x) => { const e = new El(t); if (c) e.className = c; if (x != null) e.textContent = x; return e; };
const store = {}, window = {};
const box = { window, document: { createElement: (t) => new El(t), getElementById: () => null }, Map, Date, console, setInterval, clearInterval,
  localStorage: { getItem: (k) => (k in store ? store[k] : null), setItem: (k, v) => { store[k] = v; } } };
['hub-plans.js', 'hub-queue.js'].forEach((f) => vm.runInNewContext(fs.readFileSync(dir + '/' + f, 'utf8'), box));
const P = window.OSRC_HUB_PLANS, F = window.OSRC_HUB_FOLD, now = Date.now(), H = 36e5;
const wk = (left, goneH) => ({ k: 'claude7d', label: 'Week', left, renews_at: (now + (168 - goneH) * H) / 1000 });

ok(P.pace(wk(50, 84), now).tone === 'lb-ok', 'half used at half time is on pace');
ok(Math.round(P.pace(wk(50, 84), now).even) === 50, 'the tick sits where even use would be', P.pace(wk(50, 84), now).even);
ok(P.pace(wk(30, 50), now).tone === 'lb-low', 'a plan that will run out days early says so');
ok(/^At this pace, empty (on \w{3}|by (tomorrow )?\d\d:\d\d)$/.test(P.says(wk(30, 50), P.pace(wk(30, 50), now))), 'and names the day', P.says(wk(30, 50), P.pace(wk(30, 50), now)));
ok(P.pace(wk(14, 140), now).tone === 'lb-ok', 'little left close to the reset is no alarm');
ok(P.pace(wk(90, 5), now).tone === 'lb-ok', 'nothing is projected from the first tenth of a window');
ok(P.pace(wk(8, 160), now).tone === 'lb-out' && /^Nearly out until /.test(P.says(wk(8, 160), P.pace(wk(8, 160), now))), 'under 10% reads nearly out, with when it comes back');
ok(/^Used up until /.test(P.says(wk(0, 100), P.pace(wk(0, 100), now))), 'zero reads used up');
ok(P.pace({ k: 'x', label: 'Credits', left: 60 }, now).even === undefined, 'a window of unknown length gets no tick');
ok(P.pace({ k: 'claude7d', left: 60, renews_at: (now - H) / 1000 }, now).even === undefined, 'a reset already past gets no tick');

const claude = { id: 'claude', name: 'Claude', windows: { claude5h: { left: 80 }, claude7d: { left: 40 } } };
ok(P.tanks(claude).length === 1 && P.tanks(claude)[0].left === 40, 'windows over the same models are one tank: the tightest', P.tanks(claude));
const old = { id: 'agy', name: 'Antigravity', state: 'unknown', left: '2% left', windows: { a: { label: 'Week', left: 2 } } };
ok(P.plan(old, el).all('lbar').length === 0, 'a reading too old to trust draws no bar');
ok(P.plan({ ...old, state: 'out' }, el).all('lbar').length === 1, 'an exhausted plan keeps its bar');
const agy = { id: 'agy', name: 'Antigravity', windows: { a: { label: 'Gemini Models · 5 hours', left: 90 }, b: { label: 'Gemini Models · Week', left: 70 }, c: { label: 'Claude and GPT Models · Week', left: 20 } } };
ok(P.tanks(agy).map((t) => t.name + t.left).join() === 'Gemini70,Claude/GPT20', 'each model group is its own tank', P.tanks(agy).map((t) => t.name + t.left));
const row = P.plan(agy, el), windows = row.all('lwin');
ok(row.children[0].textContent.includes('Antigravity') && windows.length === 3 &&
  /Gemini.*90%/.test(windows[0].textContent) && /Gemini.*70%/.test(windows[1].textContent) &&
  /Claude\/GPT.*20%/.test(windows[2].textContent), 'expanded plans name every group and its reading', row.textContent);
ok(P.plan({ id: 'x', windows: {} }, el).all('lbar').length === 0, 'a plan with no meter draws no bar');
ok(row.all('lbar').map(b => b.attrs['aria-label']).join() === '90% left,70% left,20% left', 'a screen reader hears each percent');

const W = { ok: 'Working', out: 'Out', unknown: 'No reading' };
ok(P.word({ state: 'out', windows: { a: { label: 'Week', left: 9 } } }, W) === 'Nearly out' && P.word({ state: 'out', windows: { a: { label: 'Week', left: 0 } } }, W) === 'Out', '"Out" only when nothing is left');
ok(P.word({ state: 'out', cap: '40%', windows: { a: { label: 'Week', left: 60 } } }, W) === 'Out', 'your own cap stops a plan that still has room');
ok(P.windows(old, el) === null, 'expanded details hide stale readings too');
const late = new Date(now); late.setDate(late.getDate() + 1); late.setHours(2, 10, 0, 0);
ok(P.says({ k: 'claude5h', left: 0, renews_at: late.getTime() / 1000 }, { tone: 'lb-out' }) === 'Used up until tomorrow 02:10', 'a time after midnight says tomorrow', P.says({ k: 'claude5h', left: 0, renews_at: late.getTime() / 1000 }, { tone: 'lb-out' }));
const mk = (key, def) => F.make('f', key, '3 finished', el('div'), def, el, () => el('svg'));
const d = mk('k1', false); ok(d.open === false && d.children[0].tagName === 'summary' && d.children[0].children.length === 2, 'the whole heading row is the fold button');
d.open = true; d.on.toggle(); ok(mk('k1', false).open === true, 'an opened fold stays open after a refresh');
d.open = false; d.top = -300; d.on.toggle(); ok(d.scrolled === 1, 'closing from far down brings the heading back into view');
d.open = false; d.top = 40; d.on.toggle(); ok(d.scrolled === 1, 'closing one in view does not move the page');
const e = mk('k2', true); e.on.toggle(); ok(!('k2' in store), 'drawing a fold open is not the user choosing it');
e.open = false; e.on.toggle(); ok(store.k2 === '0', 'closing it is');
process.exit(fail ? 1 : 0);
