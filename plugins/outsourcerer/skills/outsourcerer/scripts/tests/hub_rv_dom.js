// Shell suites run the page scripts in Node with a small DOM and controlled time.
'use strict';
const assert = require('node:assert/strict');
const fs = require('fs'), vm = require('vm'), path = require('path');
const dir = process.argv[2], section = process.argv[3] || '';
let fail = 0;
const ok = (c, m) => { console.log((c ? 'PASS: ' : 'FAIL: ') + m); if (!c) fail++; };
const read = (f) => fs.readFileSync(path.join(dir, f), 'utf8');
const tick = () => new Promise((r) => setImmediate(r));

class El {
  constructor(tag, cls, text) { this.tagName = String(tag).toUpperCase(); this.className = cls || ''; this.children = []; this.dataset = {}; this.attrs = {}; this.id = ''; this._text = text == null ? '' : String(text); this.listeners = {}; this.style = {}; this.title = ''; this.type = ''; const s = this; this.classList = { add(c) { s.className += ' ' + c; }, remove() {}, toggle() {}, contains: (c) => s.className.split(' ').includes(c) }; }
  append(...xs) { for (const x of xs) this.appendChild(typeof x === 'string' ? new El('#text', '', x) : x); }
  appendChild(x) { x.parentElement = this; this.children.push(x); return x; }
  replaceChildren(...xs) { this.textContent = ''; this.append(...xs); }
  get childElementCount() { return this.children.length; }
  getAttribute(k) { return this.attrs[k] ?? null; }
  contains(x) { return this.all().includes(x); }
  remove() { const p = this.parentElement; p.children = p.children.filter(x => x !== this); }
  fire(type, props = {}) {
    for (const f of this.listeners[type] || []) f({ target: this, preventDefault() {}, stopPropagation() {}, ...props });
  }
  click() { if (!this.disabled) this.fire('click'); }
  insertBefore(x) { this.children.unshift(x); return x; }
  get firstChild() { return this.children[0] || null; }
  setAttribute(k, v) { this.attrs[k] = v; if (k === 'id') this.id = v; }
  get textContent() { return this._text + this.children.map((c) => c.textContent).join(''); }
  set textContent(v) { this._text = String(v); this.children = []; }
  all() { return [this].concat(...this.children.map((c) => c.all())); }
  querySelector(sel) { return this.all().slice(1).find((e) => (sel[0] === '.' ? e.className.split(' ').includes(sel.slice(1)) : e.tagName === sel.toUpperCase())) || null; }
  querySelectorAll(sel) {
    if (sel === 'textarea[data-k]') return this.all().filter(e => e.tagName === 'TEXTAREA' && e.dataset.k);
    return [];
  }
  addEventListener(t, f) { (this.listeners[t] = this.listeners[t] || []).push(f); }
}

// A held approval without a response form never increases the question count.
async function f32() {
  const task = { id: 'one', short: 'Check dates', status: 'Building', attention: 'working' };
  const p = { ...project, lanes: [task], exported_at: 1 };
  const s = await page({ projects: [p] });
  assert.ok(!s.find('stuck-p'));
  task.attention = 'approval';
  p.exported_at++;
  await s.poll();
  const held = s.find('stuck-p');
  assert.ok(held);
  p.exported_at++;
  await s.poll();
  ok(s.document.title === 'Mission Control', 'no phantom question in the title');
  ok(s.find('stuck-p') === held, 'a timestamp alone does not replace the page');
  ok(held.textContent.includes('Approval is on hold'), 'the project retains the held approval');
}

// The liveness strip (hub-alive.js) on a fake fetch and clock.
function alive(fetchImpl) {
  const body = new El('body'), head = new El('head'), main = new El('main'); main.setAttribute('id', 'main'); body.append(main);
  const clock = { t: 1800000000000 }, store = {};
  const document = { readyState: 'complete', head, body, createElement: (t) => new El(t), createTextNode: (t) => new El('#text', '', t),
    getElementById: (id) => body.all().find((e) => e.id === id) || null, addEventListener() {} };
  const window = { fetch: fetchImpl, OSRC_HUB_ALIVE_NOW: () => clock.t };
  vm.runInNewContext(read('hub-assets/hub-alive.js'), { window, document, location: new URL('http://hub.test/'),
    sessionStorage: { getItem: (k) => store[k] || null, setItem() {} }, URL, Map, Date, setInterval: () => 0, console });
  const text = () => { const b = body.all().find((e) => e.id === 'osrc-alive'); return b ? b.querySelector('.al-text').textContent : ''; };
  return { window, clock, text, paint: () => window.OSRC_HUB_ALIVE.paint(), cls: () => body.all().find((e) => e.id === 'osrc-alive').className };
}
const res = (json) => ({ status: 200, ok: true, clone() { return { json: () => Promise.resolve(json) }; }, json: () => Promise.resolve(json) });
const hhmm = (ms) => { const d = new Date(ms); return String(d.getHours()).padStart(2, '0') + ':' + String(d.getMinutes()).padStart(2, '0'); };

// F33: the hub answers 200 with its last lanes and export_error: the strip must not say "Live".
async function f33() {
  const since = 1800000000 - 600;
  const P = alive(() => Promise.resolve(res({ generated_at: since - 60, projects: [], export_error: 'export failed', export_error_since: since })));
  await P.window.fetch('/api/projects'); await tick(); await tick(); P.clock.t += 3000; P.paint();
  ok(P.text() === 'Not live: export failing since ' + hhmm(since * 1000) + ' (export failed) · project data from 11 min ago', 'F33: a failing export says since when and why (got: ' + P.text() + ')');
  ok(P.cls() === 'al-warn', 'F33: the strip is a warning');
  const Q = alive(() => Promise.resolve(res({ generated_at: 1800000000, projects: [] })));
  await Q.window.fetch('/api/projects'); await tick(); await tick(); Q.clock.t += 2000; Q.paint();
  ok(Q.text() === 'Live · updated 2s ago', 'F33: a healthy export still reads Live (got: ' + Q.text() + ')');
}

// F34: a restarted hub serves the previous run's export.json (warming) until its first export lands.
async function f34() {
  let warm = true, generated = 1800000000 - 3600;
  const P = alive(() => Promise.resolve(res({ generated_at: generated, projects: [], warming: warm })));
  await P.window.fetch('/api/projects'); await tick(); await tick(); P.paint();
  ok(P.text() === 'Starting: showing the last saved state from 1 h ago until the first export finishes', 'F34: warming says it shows the last saved state (got: ' + P.text() + ')');
  warm = false; await P.window.fetch('/api/projects'); await tick(); await tick(); P.paint();
  ok(P.text() === 'Live · data from 1 h ago', 'an old snapshot keeps its real age after restart');
  generated = 1800000000;
  await P.window.fetch('/api/projects'); await tick(); P.paint();
  ok(/^Live · updated 0s ago/.test(P.text()), 'F34: the first fresh export returns the strip to Live (got: ' + P.text() + ')');
}

// Use the actual script order, local adapter and renderers. Only transport, timers and DOM are substitutes.
async function page(data, { hash = '', storage = new Map(), viewer = false } = {}) {
  const html = read('hub.html'), body = new El('body'), document = new El('document');
  const find = id => body.all().find(e => e.id === id);
  const create = tag => {
    const e = new El(tag);
    e.focus = () => { document.activeElement = e; };
    e.setSelectionRange = (start, end, direction) => Object.assign(e, { selectionStart: start, selectionEnd: end, selectionDirection: direction });
    return e;
  };
  for (const [, tag, id] of html.split('<script')[0].matchAll(/<(\w+)[^>]*\sid="([^"]+)"/g)) {
    const e = create(tag);
    e.id = id;
    (id === 'welcome' ? find('main') : id === 'plist-empty' ? find('plist') : body).append(e);
  }
  find('welcome').append(create('h1'), create('p'));
  Object.assign(document, { body, title: 'Mission Control', documentElement: create('html'), createElement: create,
    createTextNode: t => new El('#text', '', t), getElementById: find, querySelector: s => body.querySelector(s) });
  const timers = new Map(), intervals = [], posts = [], errors = [];
  const location = new URL('http://hub.test/?t=fixture' + hash);
  const state = { data, answers: {}, posts, find, document, storage, now: Date.now() };
  const localStorage = { getItem: k => storage.get(k), setItem: (k, v) => storage.set(k, v) };
  const win = {
    document, location, localStorage, sessionStorage: localStorage, URL, URLSearchParams, AbortController,
    Date: class extends Date { static now() { return state.now; } },
    history: { replaceState(_, title, url) { location.href = new URL(url, location); }, pushState() {} },
    scrollY: 0, scrollTo() {}, addEventListener() {},
    matchMedia: () => ({ matches: false, addEventListener() {} }),
    console: { error(...args) { errors.push(args.join(' ')); } },
    setInterval(f, ms) { intervals.push({ f, ms }); }, clearInterval() {},
    setTimeout(f, ms) { timers.set(f, ms); return f; }, clearTimeout(f) { timers.delete(f); },
    async fetch(url, opts) {
      if (opts.headers['X-Hub-Token'] !== 'fixture') errors.push('missing test header');
      if (url === '/api/answers') {
        if (!opts.body) return res(state.answers);
        const answer = JSON.parse(opts.body);
        posts.push(answer);
        if (state.hang) return new Promise((resolve, reject) => opts.signal.addEventListener('abort', () => reject(Error('timeout'))));
        return res({ answer });
      }
      if (url.endsWith('/status')) {
        const { status } = JSON.parse(opts.body);
        posts.push(status);
        data.projects[0].status = status === 'restore' ? 'building' : status;
        return res({});
      }
      return res(state.data);
    }
  };
  win.window = win;
  if (viewer) {
    const db = { collection: name => ({ onSnapshot: cb => cb({ docs: (data[name] || []).map(p => ({ id: p.id, data: () => p })) }) }) };
    win.claude = { use: async key => key === 'db' ? db : { can: async () => false } };
  }
  vm.createContext(win);
  for (const [, src, inline] of html.matchAll(/<script(?: src="assets\/([^"]+)")?>([\s\S]*?)<\/script>/g))
    vm.runInContext(src ? read('hub-assets/' + src) : inline, win, { filename: src || 'hub.html' });
  async function settle() { await tick(); assert.deepEqual(errors, []); }
  await settle();
  return Object.assign(state, { win, settle, main: find('main'),
    async poll() { win.OSRC_HUB_RETRY(); await settle(); },
    async fire(ms) {
      const callbacks = [...timers].filter(([, delay]) => delay === ms).map(([f]) => f);
      callbacks.push(...intervals.filter(t => t.ms === ms).map(t => t.f));
      assert.ok(callbacks.length, 'timer for ' + ms);
      for (const f of callbacks) { timers.delete(f); f(); }
      await settle();
    } });
}

const project = { id: 'p', name: 'Garden', status: 'building' };
async function agents() {
  for (const [fields, count] of [[{ sessionsNow: 6 }, 6], [{ sessionsNow: 0 }, 0], [{}, 1], [{ status: 'shipped', sessionsNow: 4 }, 0]]) {
    const { find, main, win } = await page({ projects: [{ ...project, liveLanes: 1, ...fields }] });
    assert.equal(win.OSRC_HUB_VIEW.project({ liveLanes: 1, ...fields }, [], []).agents, count);
    const counts = () => main.textContent.match(/\d+ agents? working/g) || [];
    const expected = count ? [count + (count === 1 ? ' agent' : ' agents') + ' working'] : [];
    assert.deepEqual(counts(), expected);
    find('tile-p').click();
    assert.deepEqual(counts(), expected);
  }
  ok(true, 'Home and project use the current session count, including zero and older exports');
}
async function empty() {
  const s = await page({ starting: true });
  assert.ok(s.find('welcome') && s.find('plist-empty'));
  assert.doesNotMatch(s.main.textContent, /nothing is running/i);
  s.data = { projects: [] };
  await s.fire(1000);
  assert.match(s.main.textContent, /nothing is running/i);
  assert.match(s.main.querySelector('code').textContent, /outsourcerer bg edit/);
  ok(true, 'startup polls again before showing an empty project list');
}
async function resets() {
  const limits = ['ok', 'out', 'low', 'unknown'].map((state, i) => ({
    id: state, name: 'Plan ' + i, state, left: [65, 0, 20, 4][i] + '% left', renews: 'tomorrow · 12:10'
  }));
  const { find } = await page({ projects: [], limits });
  for (const l of limits) {
    const row = find('lim-' + l.id);
    assert.equal(row.tagName, 'DETAILS');
    assert.ok(row.querySelector('summary').textContent.includes(l.name));
    assert.equal(row.textContent.includes('tomorrow · 12:10'), l.state !== 'unknown');
  }
  assert.match(find('lim-ok').textContent, /65% left/);
  assert.match(find('lim-out').textContent, /Used up/);
  assert.match(find('lim-unknown').textContent, /No current reading/);
  assert.doesNotMatch(find('lim-unknown').textContent, /4%/);
  assert.ok(find('all-plans').contains(find('lim-ok')) && !find('all-plans').contains(find('lim-out')));
  ok(true, 'all plans are reachable, exhausted and unknown readings stay distinct');
}

async function intake() {
  const now = Date.now(), session = 'outsourcerer-video--1285105';
  const p = { ...project, name: 'Widget Core · widget-core-85', repo: 'acme/widget',
    lanes: [{ id: 'a', short: session, session, model: 'Test model' },
      { id: 'b', short: 'Video', issues: '#1 #2', prs: '#3' }],
    history: { github: 'unreachable', items: [{ kind: 'release', local: true, tag: 'v1.2' }, { kind: 'lane', title: 'Video' }] } };
  const limits = [{ id: 'a', renews: 'in 92h 32m' }, { id: 'b', renews: 'in 92h 32m', renews_at: now / 1000 + 4 * 86400 }];
  const { main, find, win } = await page({ projects: [p], limits }, { hash: '#p' });
  assert.equal(main.querySelector('h1').textContent, 'Widget Core');
  assert.doesNotMatch(main.textContent, /outsourcerer-video|1285105|widget-core-85/);
  assert.match(main.textContent, /Unnamed task/);
  assert.match(main.textContent, /Test model/);
  assert.equal(main.querySelector('.task-line').querySelector('strong').textContent, 'Unnamed task');
  assert.equal((main.textContent.match(/Video/g) || []).length, 1);
  assert.deepEqual(main.all().filter(e => e.tagName === 'A').map(e => e.href),
    ['issues/1', 'issues/2', 'pull/3'].map(s => 'https://github.com/acme/widget/' + s));
  assert.match(find('records-p').textContent, /GitHub is unavailable.*local tags.*v1\.2/);
  assert.doesNotMatch(find('llist').textContent, /92h 32m/);
  const C = win.OSRC_HUB_CLEAN;
  assert.equal(C.limit(limits[0], now).renews, undefined);
  assert.match(C.limit(limits[1], now).renews, /^in 4 days · [A-Z][a-z]{2} \d{1,2} [A-Z][a-z]{2}$/);
  assert.match(find('lim-b').textContent, /Resets [A-Z][a-z]{2} \d{1,2} [A-Z][a-z]{2}/);
  ok(true, 'project links, offline history, human task names and reset dates reach the page');
}

const ask = { id: 'D1', status: 'wait', q: 'Ship it?', options: ['Yes', 'No'] };
async function owners() {
  const decisions = ['east', 'west'].map(owner => ({ ...ask, owner }));
  const { main, find, posts, settle } = await page({ projects: [{ ...project, decisions }] });
  for (const prefix of ['tp-', 'dec-', 'opt-', 'note-', 'send-']) {
    const ids = main.all().filter(e => e.id.startsWith(prefix)).map(e => e.id);
    assert.equal(new Set(ids).size, ids.length);
    for (const owner of ['east', 'west']) assert.ok(ids.includes(prefix + owner + '-D1' + (prefix === 'opt-' ? '-0' : '')));
  }
  find('opt-east-D1-0').click();
  assert.ok(find('send-west-D1').disabled);
  find('opt-west-D1-1').click();
  find('send-west-D1').click();
  await settle();
  assert.deepEqual(posts.map(a => [a.id, a.project, a.decision, a.choice]), [['west--D1', 'west', 'D1', 'No']]);
  assert.equal(find('opt-east-D1-0').getAttribute('aria-pressed'), 'true');
  ok(true, 'merged projects keep each owner’s buttons, drafts and submitted answer separate');
}

async function queue() {
  const storage = { get() { throw Error('blocked'); }, set() { throw Error('blocked'); } };
  const ago = h => new Date(Date.now() - h * 3600000).toISOString();
  const p = { ...project, status: 'shipped', decisions: [{ ...ask, askedAt: ago(1) }, { ...ask, id: 'rule', status: 'note' }] };
  const s = await page({ projects: [p] }, { storage });
  assert.equal(s.win.location.search, '');
  const C = s.win.OSRC_HUB_CLEAN, F = s.win.OSRC_HUB_FOLD;
  F.set('k', true); assert.equal(F.get('k'), true);
  F.set('k', false); assert.equal(F.get('k'), false); assert.equal(F.get('new', true), true);
  for (const label of ['Ship target 17:00 today', 'Friday', 'in 3 days', '~2h', 'Dec 24']) assert.ok(C.shipEta(label));
  for (const label of ['Billing migration and nightly sync', 'Search, the next big version', 'v0.19.2']) assert.equal(C.shipEta(label), '');
  assert.equal(C.name('Docs Site Redesign 2026 12 09 · Docs site', 'x'), 'Docs Site Redesign · Docs site');
  for (const h of [1, 72, 192]) {
    p.decisions[0].askedAt = ago(h);
    await s.poll();
    assert.equal(s.main.all().filter(e => e.dataset.wait).length, 1);
    assert.equal(s.main.querySelector('h1').textContent.includes('over a week old'), h > 168);
  }
  s.answers = { 'p--D1': { question: 'ship  IT?', choice: 'yes', deliveredAt: ago(1) }, 'p--D2': { choice: 'old', deliveredAt: ago(1) } };
  p.decisions.push({ ...ask, id: 'D2' }, { ...ask, id: 'D3' });
  await s.poll();
  assert.ok(!s.find('tp-p-D1') && !s.find('tp-p-D2') && s.find('tp-p-D3'));
  p.decisions[0].q = 'Different question?';
  await s.poll();
  assert.ok(s.find('tp-p-D1'));
  ok(true, 'blocked storage, release dates, question age, notes and reused answer ids');
}

async function freshness() {
  const base = new Date(2026, 0, 2, 0, 55).getTime();
  const ago = m => new Date(base - m * 60000).toISOString();
  const p = { ...project, active: true, updatedAt: ago(45), reportedAt: ago(80) };
  const limits = [{ id: 'yesterday', updatedAt: ago(56), updated: '23:59' },
    { id: 'today', updatedAt: ago(45), updated: '00:10' },
    { id: 'missing', state: 'unknown', updatedAt: ago(1) }];
  const s = await page({ projects: [p], limits });
  s.now = base;
  await s.fire(60000);
  assert.doesNotMatch(s.find('tile-p').textContent, /No update/);
  assert.equal(s.find('plan-stamp').textContent, 'Checked 00:10');
  s.now += 60000;
  await s.fire(60000);
  assert.match(s.find('tile-p').querySelector('.warning').textContent, /No update for 46 minutes/);
  assert.match(s.find('plan-stamp').textContent, /No update for 46 minutes.*00:10/);
  s.find('tile-p').click();
  assert.match(s.main.querySelector('.warning').textContent, /No update for 46 minutes/);
  assert.ok(s.main.querySelector('.rfr'));
  p.active = false;
  await s.poll();
  assert.match(s.main.textContent, /Last heard/, 'a resting project is not a warning');
  assert.doesNotMatch(s.main.querySelector('.stamp-top').className, /warning/);
  p.active = true;
  p.status = 'shipped';
  limits[1].updatedAt = ago(0);
  await s.poll();
  assert.doesNotMatch(s.main.textContent, /No update/);
  assert.equal(s.find('plan-stamp').textContent, 'Checked 00:55');
  ok(true, 'age advances without a changed poll, uses local time across midnight and exempts shipped projects');
}

async function folds() {
  const data = { projects: [{ ...project, status: 'shipped' }], limits: [{ id: 'test', state: 'ok' }] };
  const s = await page(data);
  const toggle = (id, open) => {
    const e = s.find(id);
    assert.equal(e.tagName, 'DETAILS');
    e.open = open; e.fire('toggle');
  };
  assert.equal(s.find('shipped').open, false);
  s.find('tile-p').click();
  assert.equal(s.find('shipped').open, true);
  toggle('shipped', false);
  await s.fire(60000);
  assert.equal(s.find('shipped').open, false);
  toggle('lim-test', true);
  toggle('all-plans', true);
  toggle('plans', false);
  const reload = await page(data, { storage: s.storage });
  for (const id of ['plans', 'all-plans', 'lim-test', 'shipped'])
    assert.equal(reload.find(id).open, ['lim-test', 'all-plans'].includes(id), id);
  ok(true, 'shipped opens on arrival and respects subsequent choices, plan folds survive reload');
}

async function home() {
  const p = { ...project, active: true, tagline: 'Check the seedlings', updatedAt: new Date().toISOString(), summary: '2 lanes: 2 working' };
  const data = { projects: [p] };
  const s = await page(data);
  assert.equal(s.find('homebtn').getAttribute('aria-current'), 'page');
  assert.match(s.find('tile-p').textContent, /Check the seedlings/);
  assert.doesNotMatch(s.main.textContent, /2 (lanes|tasks)/);
  for (const button of ['brand', 'homebtn', 'mobile-home']) {
    s.find('tile-p').click();
    assert.equal(s.main.querySelector('h1').textContent, p.name);
    s.find(button).click();
    assert.ok(s.main.querySelector('.home'));
  }
  const viewer = await page(data, { hash: '#p', viewer: true });
  assert.equal(viewer.main.querySelector('h1').textContent, p.name);
  assert.ok(!viewer.main.querySelector('.rfr') && !viewer.find('hdone-p'));
  s.find('tile-p').click();
  const done = () => s.find('hdone-p');
  assert.equal(done().tagName, 'BUTTON');
  assert.match(done().textContent, /Mark done/);
  done().click(); await s.settle();
  assert.match(done().textContent, /Move back/);
  s.main.querySelector('.rfr').click(); await s.settle();
  assert.match(s.find('utoast').textContent, /Undo/);
  s.find('utoast').querySelector('button').click(); await s.settle();
  assert.deepEqual(s.posts, ['shipped', 'restore']);
  done().click(); await s.settle();
  assert.equal(s.find('utoast').hidden, false);
  s.now += 6000;
  await s.fire(6000);
  assert.equal(s.find('utoast').hidden, true);
  ok(true, 'Home navigation, viewer permissions and six-second Undo through a late refresh');
}

async function drafts() {
  const p = { ...project, decisions: [ask] }, limits = [{ id: 'test', left: '50% left' }];
  const s = await page({ projects: [p], limits });
  const note = () => s.find('note-p-D1');
  const same = () => [note(), s.find('lim-test'), s.find('plist').firstChild];
  const before = same();
  p.exported_at = 1; p.summaryAt = 2; limits[0].exported_at = 3;
  await s.poll();
  same().forEach((element, i) => assert.equal(element, before[i], 'identical poll replaced a node'));
  s.find('opt-p-D1-0').click();
  note().value = 'שלום Spring'; note().fire('input'); s.document.fire('input'); note().focus();
  note().setSelectionRange(1, 3, 'backward');
  p.name = 'Orchard';
  await s.poll();
  assert.equal(note(), before[0], 'poll replaced the field while typing');
  s.document.fire('compositionstart', { target: note() });
  await s.fire(60000);
  assert.equal(note(), before[0], 'minute tick replaced a composing field');
  s.document.fire('compositionend', { target: note() });
  assert.notEqual(note(), before[0]);
  assert.equal(s.document.activeElement, note());
  assert.deepEqual([note().selectionStart, note().selectionEnd, note().selectionDirection], [1, 3, 'backward']);
  p.name = 'Thyme';
  const resting = note();
  await s.poll();
  assert.equal(note(), resting, 'poll replaced the field just after a key');
  s.now += 31000;
  await s.fire(60000);
  assert.notEqual(note(), resting, 'a cursor left in a box must not freeze the page');
  assert.equal(note().value, 'שלום Spring');
  s.document.fire('compositionstart', { target: note() });
  p.name = 'Herbs';
  await s.poll();
  const old = note();
  s.document.activeElement = null;
  s.document.fire('focusout', { target: old });
  await s.fire(0);
  assert.match(s.main.textContent, /Herbs/);
  s.find('tile-p').click();
  s.find('homebtn').click();
  assert.equal(note().value, 'שלום Spring');
  assert.equal(note().getAttribute('dir'), 'auto');
  assert.equal(s.find('tp-p-D1').getAttribute('dir'), 'auto');
  assert.equal(s.find('opt-p-D1-0').getAttribute('aria-pressed'), 'true');
  s.hang = true;
  const sending = note();
  s.find('send-p-D1').click();
  p.name = 'Meadow';
  await s.poll();
  assert.equal(note(), sending, 'poll replaced the sending form');
  s.find('tile-p').click();
  assert.equal(s.main.querySelector('h1').textContent, p.name);
  await s.fire(15000);
  assert.match(s.main.textContent, /Not sent, try again/);
  assert.equal(note().value, 'שלום Spring');
  assert.equal(s.find('send-p-D1').disabled, false);
  ok(true, 'poll identity, typing, composition, selection, navigation during send and timeout recovery');
}

const S = { F32: f32, F33: f33, F34: f34, agents, empty, resets, intake, owners, queue, freshness, folds, home, drafts };
(async () => {
  if (!S[section]) { console.log('FAIL: unknown section ' + section); process.exit(1); }
  await S[section]();
  process.exit(fail ? 1 : 0);
})();
