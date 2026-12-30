// hub_attn_dom.js <lib/hub-assets dir>: runs hub-attn.js (bands, title, favicon, notification, keys) and the
// decision-card ids of hub-decide.js in node against a minimal DOM stub and a fake clock. Prints PASS/FAIL
// lines. Driven by test_hub_attn.sh. No browser, no network.
'use strict';
const fs = require('fs'), vm = require('vm'), path = require('path');
const dir = process.argv[2];
let pass = 0, fail = 0;
const ok = (c, m) => { if (c) { pass++; console.log('PASS: ' + m); } else { fail++; console.log('FAIL: ' + m); } };

class El {
  constructor(tag, cls, text) { this.tagName = String(tag).toUpperCase(); this.className = cls || ''; this.children = []; this.dataset = {}; this.attrs = {}; this.id = ''; this._text = text == null ? '' : String(text); this.listeners = {}; this.parent = null; this.rect = { left: 0, top: 100, width: 300, bottom: 200 }; this.disabled = false; this.style = {}; const self = this; this.classList = { add(c) { self.className += ' ' + c; }, remove() {}, toggle() {} }; }
  append(...xs) { xs.forEach((x) => { const n = typeof x === 'string' ? new El('#text', '', x) : x; n.parent = this; this.children.push(n); }); }
  appendChild(x) { this.append(x); return x; }
  remove() { if (this.parent) this.parent.children = this.parent.children.filter((c) => c !== this); this.parent = null; }
  setAttribute(k, v) { this.attrs[k] = v; }
  get textContent() { return this._text + this.children.map((c) => c.textContent).join(''); }
  set textContent(v) { this._text = String(v); this.children = []; }
  all() { return [this].concat(...this.children.map((c) => c.all())); }
  matches(sel) { return sel === '[data-wait]' ? this.dataset.wait != null : sel[0] === '.' ? this.className.split(' ').includes(sel.slice(1)) : this.tagName === sel.toUpperCase(); }
  querySelectorAll(sel) { return this.all().slice(1).filter((e) => e.matches(sel)); }
  querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
  closest(sel) { for (let e = this; e; e = e.parent) if (e.matches(sel)) return e; return null; }
  addEventListener(t, f) { (this.listeners[t] = this.listeners[t] || []).push(f); }
  click() { (this.listeners.click || []).forEach((f) => f({ stopPropagation() {} })); }
  focus() { doc.activeElement = this; }
  scrollIntoView() {}
  getBoundingClientRect() { return this.rect; }
}
const body = new El('body'), icon = new El('link'); icon.href = 'data:image/svg+xml,orig';
const doc = { title: 'Outsourcerer Mission Control', hidden: false, body, activeElement: null, listeners: {},
  createElement: (t) => (t === 'canvas' ? { width: 0, height: 0, getContext: () => ({ fillText() {}, beginPath() {}, arc() {}, fill() {}, stroke() {} }), toDataURL: () => 'data:image/png;base64,DOT' } : new El(t)),
  createTextNode: (t) => new El('#text', '', t),
  querySelector: (s) => (s === 'link[rel="icon"]' ? icon : body.querySelector(s)), querySelectorAll: (s) => body.querySelectorAll(s),
  addEventListener(t, f) { (this.listeners[t] = this.listeners[t] || []).push(f); } };
const notes = [], store = {};
let clock = 1800000000000;
class FakeDate extends Date { static now() { return clock; } }
const Notification = function (t, o) { notes.push({ t, o }); }; Notification.permission = 'granted'; Notification.requestPermission = () => Promise.resolve('granted');
const win = { innerHeight: 800 };
const sb = { window: win, document: doc, Date: FakeDate, Notification, setInterval: () => 0, Promise, console,
  localStorage: { getItem: (k) => (k in store ? store[k] : null), setItem: (k, v) => { store[k] = String(v); } } };
win.Notification = Notification; win.localStorage = sb.localStorage;
vm.createContext(sb);
vm.runInContext(fs.readFileSync(path.join(dir, 'hub-attn.js'), 'utf8'), sb);
vm.runInContext(fs.readFileSync(path.join(dir, 'hub-decide.js'), 'utf8'), sb);
const el = (t, c, x) => new El(t, c, x);
const key = (k, target) => { const e = { key: k, target: target || body, defaultPrevented: false, preventDefault() { this.defaultPrevented = true; } }; doc.listeners.keydown.forEach((f) => f(e)); return e; };

// A stopped job never creates a question by itself, even across repeated exports.
const T = win.OSRC_HUB_ATTN.internals.Tracker(), none = () => [];
const project = { id: 'p', name: 'Garden', lanes: [{ id: 'task', attention: 'approval' }] };
for (const attention of ['approval','stalled','question','review','limit','proof']) {
  project.lanes[0].attention = attention;
  const r = T.update([project], none);
  ok(!r.count && !r.fresh.length, attention + ' without a form is not a decision');
}
const fresh = T.update([project], () => [{ id: 'D1', q: 'Ready?' }]);
ok(fresh.count === 1 && fresh.fresh[0] === project, 'new owner question appears once');

// ---- notification text ----
const nt = win.OSRC_HUB_ATTN.internals.noteText([{ name: 'A' }, { name: 'B' }, { name: 'C' }, { name: 'D' }]);
ok(nt === 'A, B, C and 1 more: a question is open', 'one grouped notification: project names plus a fixed headline (' + nt + ')');

// ---- steady: on screen and unmoved about one second ----
let t = 0; const S = win.OSRC_HUB_ATTN.internals.Steady(() => t), R = { left: 0, top: 100, width: 10, bottom: 120 };
ok(!S('k', R, 800), 'a card seen for the first time does not take keys');
t = 900; ok(!S('k', R, 800), 'not yet after 0.9 s');
t = 1000; ok(S('k', R, 800), 'on screen and unmoved for 1 s: it takes keys');
t = 1100; ok(!S('k', { left: 0, top: 140, width: 10, bottom: 160 }, 800), 'a card that moved starts its second again');
t = 3000; ok(!S('k', { left: 0, top: 900, width: 10, bottom: 950 }, 800), 'an off-screen card never takes keys');

// ---- page: title, favicon dot, notification, keys ----
let decs = [];
const A = win.OSRC_HUB_ATTN({ el, openDecs: () => decs });
const D = win.OSRC_HUB_DECIDE({ el, ic: () => new El('i'), tags: () => new El('div'), flush() {}, get db() { return null; } });
store['osrc-hub-notify'] = '1';
const proj = (gen) => [{ id: 'p1', name: 'Garden app', exported_at: gen, lanes: [] }];
A.refresh(proj(1));
ok(doc.title === 'Outsourcerer Mission Control' && icon.href === 'data:image/svg+xml,orig', 'nothing waiting: the tab keeps its title and icon');
decs = [{ id: 'D1', owner: 's1', q: 'Keep the old planner?', options: ['Keep', 'Drop'] }];
doc.hidden = false; A.refresh(proj(2));
ok(doc.title === '(1) Mission Control' && icon.href === 'data:image/png;base64,DOT', 'one open question: "(1) Mission Control" and a dot on the favicon');
ok(notes.length === 0, 'no notification while the tab is visible');
decs.push({ id: 'D1', owner: 's2', q: 'Ship tonight?', options: ['Keep', 'Drop'] });
doc.hidden = true; A.refresh(proj(3));
ok(notes.length === 1 && notes[0].o.body === 'Garden app: a question is open' && notes[0].o.tag, 'hidden tab + opted in: one grouped notification on the transition');
A.refresh(proj(4));
ok(notes.length === 1, 'no repeat while the same items keep waiting');
store['osrc-hub-notify'] = '0'; decs.push({ id: 'D2', owner: 's2', q: 'More?', options: ['a'] }); A.refresh(proj(5));
ok(notes.length === 1, 'never without the opt-in click');
const A2 = win.OSRC_HUB_ATTN({ el, openDecs: () => decs }); doc.listeners.keydown.pop();   // one page, one key handler
store['osrc-hub-notify'] = '1'; doc.hidden = true; A2.refresh(proj(6));
ok(notes.length === 1, 'never on first load');
const A4 = win.OSRC_HUB_ATTN({ el, openDecs: () => decs }); doc.listeners.keydown.pop();
A4.refresh([]); A4.refresh(proj(7));
ok(notes.length === 2, 'an empty board then a first question still notifies');

// Merged card: two sessions' D1 -> distinct ids (P5).
const card = { id: 's1', name: 'Garden app' };
const c1 = D.decCard(card, decs[0]), c2 = D.decCard(card, decs[1]);
const ids = [c1, c2].map((c) => [c.id].concat(c.all().map((x) => x.id).filter(Boolean)));
ok(c1.id !== c2.id && ids[0].every((i) => !ids[1].includes(i)), 'two sessions\' D1 on one merged card get distinct ids (' + c1.id + ', ' + c2.id + ')');
body.append(c1, c2); c2.rect = { left: 0, top: 400, width: 300, bottom: 500 };

// Keys
let e = key('n'); ok(doc.activeElement === c1 && e.defaultPrevented, 'n goes to the first waiting item');
e = key('n'); ok(doc.activeElement === c2, 'n again goes to the next');
e = key('p'); ok(doc.activeElement === c1, 'p goes back');
clock = 1800000000000; key('1', c1);
ok(!c1.querySelectorAll('.opt')[0].attrs['aria-pressed'] || c1.querySelectorAll('.opt')[0].attrs['aria-pressed'] === 'false', 'a key on a card just focused does nothing (not yet steady)');
clock += 1000; key('1', c1);
ok(c1.querySelectorAll('.opt')[0].attrs['aria-pressed'] === 'true', 'after one second unmoved, 1 picks the first option');
clock += 1000; key('2', c1);
ok(c1.querySelectorAll('.opt')[1].attrs['aria-pressed'] === 'true' && c1.querySelectorAll('.opt')[0].attrs['aria-pressed'] === 'false', '2 picks the second option');
const ta = c1.querySelector('textarea'); clock += 1000; key('1', ta);
ok(c1.querySelectorAll('.opt')[1].attrs['aria-pressed'] === 'true', 'keys are ignored in a text field');
c1.rect = { left: 0, top: 300, width: 300, bottom: 400 }; clock += 100; key('1', c1);
ok(c1.querySelectorAll('.opt')[1].attrs['aria-pressed'] === 'true', 'a card that just moved ignores keys');
let sent = 0; const go = c1.querySelector('.go'); go.listeners.click = [() => { sent++; }];
clock += 1000; key('1', c1); go.disabled = false; clock += 1000; key('Enter', c1);
ok(sent === 1, 'Enter sends the focused, steady card');
key('Enter', go); ok(sent === 1, 'Enter on a button is left to the browser');
key('?'); ok(body.querySelector('.kb-help') !== null, '? opens the keys help'); key('?'); ok(body.querySelector('.kb-help') === null, '? closes it');

key('?'); key('Escape'); ok(body.querySelector('.kb-help') === null, 'Escape dismisses key help');
// The work, one row per track (hub-work.js) and what changed while you were away (hub-away.js)
vm.runInContext(fs.readFileSync(path.join(dir, 'hub-work.js'), 'utf8'), sb);
const G = win.OSRC_HUB_STAGE, st = (s, a) => G({ status: s, attention: a });
ok(['done', 'Landed', 'Checked and merged', 'Merged, main green', 'shipped', 'Closed', 'Canceled'].every((x) => st(x, 'working') === 'done'), 'finished in any spelling is finished');
ok(['queued', 'Planned', 'waiting', 'parked', 'Blocked'].every((x) => st(x, 'working') === 'wait') && ['Review', 'Ready to merge', 'Fixing review', 'Handed in; merging after'].every((x) => st(x) === 'review'), 'queued work is not "working"; review is its own step');
ok(['Building', 'Done writing, testing now', 'Round 7 passed my checks', ''].every((x) => st(x, 'working') === 'work'), 'a sentence that only starts like a finish is still work');
for (const file of ['hub-home.js', 'hub-view.js', 'hub-away.js']) vm.runInContext(fs.readFileSync(path.join(dir, file), 'utf8'), sb);
const V = win.OSRC_HUB_VIEW;
const tasks = [{ id: 'one', short: 'Build', status: 'Building' }, { id: 'two', short: 'Test', status: 'Not moving yet' },
  { id: 'three', short: 'Check', status: 'review' }, { id: 'four', short: 'Send', status: 'Done' }];
const base = { id: 'garden', name: 'Garden', lanes: tasks, status: 'idle', eta: 'about 2h', reportedAt: new Date(clock - 4 * 36e5).toISOString() };
const view = V.project(base, [], []);
ok(view.progress.length === 2 && view.waiting.length === 1 && view.finished.length === 1, 'one group per task, waiting excluded from progress');
ok(!view.live && !view.eta && view.finish.includes('Last estimate was'), 'old plans do not imply live work or a current end time');
const shipped = { ...base, status: 'shipped', shippedBy: 'user', shippedAt: new Date(clock).toISOString() };
ok(V.project(shipped, [], []).closed && V.project(shipped, [], [{ projectId: 'garden' }]).live, 'live session reopens a shipped project');
ok(!V.project(shipped, [{ askedAt: new Date(clock + 1000).toISOString() }], []).closed, 'a new question brings the project back');
const stopped = { ...base, jobsWaiting: [{ id: 'stalled', attention: 'stalled' }, { id: 'broken', attention: 'failed' }] };
const v = V.project(stopped, [{ id: 'ask' }], []);
ok(v.stuck.length === 2 && !v.live, 'failures and stalls are separate from working tasks');
const before = { ...view, done: 0 };
const { snap, diff } = win.OSRC_HUB_AWAY.internals;
ok(diff(snap([before]), [v]).map(x => x.text).join(',') === '1 new question,1 task failed,1 task stuck,1 task finished', 'since you left puts questions and problems first');
let rendered = 0;
const AW = win.OSRC_HUB_AWAY({ el, nameInto: (n, t) => { n.append(t); return n; }, go() {}, render() { rendered++; } });
const mv = () => (doc.listeners.pointermove || []).forEach(f => f({}));
doc.hidden = false; mv(); AW.tick([before]);
clock += 3 * 3600000; AW.tick([v]); ok(!AW.view([v]), 'an unattended tab does not count as seen');
mv(); AW.tick([v]); const av = AW.view([v]);
ok(rendered && av && av.querySelectorAll('li').length === 4, 'a return shows up to four lines');
av.querySelector('.hcact').click(); ok(!AW.view([v]), 'Got it clears the summary');

console.log('RESULTS: ' + pass + ' pass ' + fail + ' fail');
process.exit(fail ? 1 : 0);
