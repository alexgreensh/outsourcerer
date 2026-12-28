// Render real card controls in a small DOM, without a browser or network.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs'), vm = require('node:vm'), path = require('node:path');
const read = (f) => fs.readFileSync(path.join(__dirname, '../lib', f), 'utf8');
const html = read('hub.html');
for (const script of html.matchAll(/<script>([\s\S]*?)<\/script>/g)) new vm.Script(script[1]);
new vm.Script(read('hub-assets/hub-home.js'));
class Element {
  constructor(tag, cls, text) {
    Object.assign(this, { tag, cls, textContent: text || '', children: [], events: {}, dataset: {},
      value: '', style: {}, isConnected: true, classList: { add() {}, remove() {}, toggle() {} } });
  }
  append(...args) { this.children.push(...args); }
  appendChild(x) { this.append(x); }
  setAttribute(key, value) { this[key] = value; }
  addEventListener(name, callback) { this.events[name] = callback; }
  all() { return [this, ...this.children.flatMap((child) => child.all())]; }
  find(text) { return this.all().find((child) => child.textContent === text); }
  input(value) { this.value = value; this.events.input(); }
}
const el = (...args) => new Element(...args);
const window = {}, document = { createElement: el, createTextNode: (x) => el('text', '', x) };
vm.runInNewContext(read('hub-assets/hub-decide.js'), { window, document });
const data = [], ctx = { el, ic: el, tags: () => el('tags'), flush() {},
  db: { card: async (body) => data.push(body), doc: () => { throw Error('A reminder or feedback sent an answer'); } } };
const D = window.OSRC_HUB_DECIDE(ctx);
const filters = html.slice(html.indexOf('  const same = (a, b)'), html.indexOf('  let wakeTimer'));
const open = new Function('answers', 'byWeight', filters + 'return openDecs;')(
  { 'author--D1': { question: 'Ready?', choice: 'Old' } }, () => 0);
const d = { owner: 'author', id: 'D1', revision: 'new', q: 'Ready?', options: ['Yes', 'No'],
  history: [{ q: 'Earlier wording?', answer: 'Old' }] };
const p = { id: 'project', decisions: [d] };
async function run() {
  assert.equal(open(p).length, 1);
  const c = D.decCard(p, d);
  assert.ok(c.find('Earlier wording?'));
  assert.ok(c.find('Earlier answer: Old'));
  c.all().find((x) => x.tag === 'textarea').input('answer draft');
  c.all().find((x) => x.type === 'text').input('shorter');
  await c.find('Save feedback').events.click();
  assert.equal(data[0].owner, 'author');
  assert.equal(data[0].action, 'feedback');
  assert.equal(data[0].value, 'shorter');
  assert.equal(data[0].revision, 'new');
  assert.equal(D.decCard(p, d).all().find((x) => x.tag === 'textarea').value, 'answer draft');
  await c.find('Until next report (24 h max)').events.click();
  assert.equal(data[1].value, 'report');
  const date = c.all().find((x) => x.type === 'datetime-local');
  date.input('2099-01-01T18:15');
  await c.find('Snooze').events.click();
  assert.equal(data[2].value, new Date(date.value).toISOString());
  d.snooze = { until: data[2].value };
  assert.equal(open(p).length, 0);
  await D.reminder(p, d).find('Bring back now').events.click();
  assert.equal(data[3].action, 'wake');
  d.snooze.until = '2001-01-01T00:00:00Z';
  assert.equal(open(p).length, 1);
  assert.equal(D.decCard(p, { ...d, revision: 'later' }).all().find((x) => x.tag === 'textarea').value, '');
  assert.match(html, /decCard: \(p, d\) => D && D\.decCard\(p, d\)/);
  assert.match(html, /\.card-tools \.actions .*flex-wrap: wrap/);
  assert.match(html, /\.card-tools input, .*var\(--ink\).*var\(--card\)/);
  console.log('PASS card DOM: history, drafts, author feedback, reminders, wake, queue counts and theme rules');
}
run().catch((e) => { console.error(e); process.exitCode = 1; });
