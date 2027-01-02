'use strict';
const assert = require('node:assert/strict');
const fixture = require('./hub_choices.json');
const fs = require('node:fs'), vm = require('node:vm');
const storage = new Map();
const window = {sessionStorage:{
  getItem:key => storage.get(key) || null,
  setItem:(key, value) => storage.set(key, value)
}};
const html = fs.readFileSync(__dirname + '/../lib/hub.html', 'utf8');
assert(html.includes('src="assets/hub-choices.js"') && html.includes("window.OSRC_HUB_CHOICES($('choices-body'), el, api,"));
for (const script of html.matchAll(/<script>([\s\S]*?)<\/script>/g)) new vm.Script(script[1]);
vm.runInNewContext(fs.readFileSync(__dirname + '/../lib/hub-assets/hub-choices.js', 'utf8'), {window, document:{createElementNS:(_, tag) => el(tag)}});
class Element {
  constructor(tag, className, textContent = '') {
    Object.assign(this, {tag, className, textContent, children: [], value: ''});
  }
  append(...nodes) { for (const node of nodes) node.parent = this; this.children.push(...nodes); }
  remove() { this.parent.children = this.parent.children.filter(n => n !== this); }
  replaceChildren(...nodes) { this.children = nodes; }
  setAttribute(k, v) { this[k] = v; }
  focus() { this.focused = true; }
  all() { return [this, ...this.children.flatMap(c => c.all())]; }
}
const el = (...args) => new Element(...args);
const root = el('div'), find = text => root.all().find(n => n.textContent === text);
const tag = name => root.all().find(n => n.tag === name);
const requests = [];
let asks = [];
let data = {...fixture, blocking:[{...fixture.blocking[0], revisit:'After migration', rejected:['<script>', 'נתיב חדש']}]}, fail = false;
const load = window.OSRC_HUB_CHOICES(root, el, async (path, opts) => {
  assert.equal(path, '/api/choices');
  if (opts) requests.push(JSON.parse(opts.body));
  if (fail) throw Object.assign(Error('Check the reply'), {status:fail});
  return data;
}, () => asks);
(async () => {
  fail = true;
  await load();
  fail = false;
  await find('Try again').onclick();
  assert(root.all().indexOf(find('Keep the old path')) < root.all().indexOf(find('שלום')));
  assert(find('שלום') && find('<script>') && find('Ada'));
  assert(find('Revisit: After migration'));
  const note = tag('textarea');
  assert(find('Change it'), 'each choice needs an explicit change button');
  find('Change it').onclick();
  const send = find('Send one reply');
  note.value = '  \n';
  await send.onclick();
  assert.equal(requests.length, 0);
  assert(find('Add a few words before sending.'));
  const rejected = find('נתיב חדש').parent.children;
  assert.deepEqual(rejected.slice(1).map(x => x.tag), ['bdi', 'span', 'bdi']);
  assert.equal(rejected[2].textContent, ' · ');
  assert(html.includes("'AWAY', 'CHOICES'"));
  note.value = 'שמור';
  note.oninput();
  fail = true;
  await Promise.all([send.onclick(), send.onclick()]);
  assert.deepEqual(requests, [{seen:'snapshot-a', answered:['b'], flags:[{id:'b', words:'שמור'}]}]);
  assert.equal(note.value, 'שמור');
  fail = false;
  await find('Check choices').onclick();
  assert.equal(tag('textarea').value, 'שמור');
  assert.equal(find('Change it')['aria-pressed'], 'true');
  for (const code of [400, 409]) {
    fail = code;
    await find('Send one reply').onclick();
    assert(find('Check the reply'));
    requests.pop();
  }
  fail = false;
  data = {...fixture, token:'next', blocking:[], open:[{...fixture.open[0], id:'new'}]};
  await find('Check choices').onclick();
  assert.equal(requests.length, 1);
  assert.equal(find('Fine')['aria-pressed'], 'false');
  await find('Send one reply').onclick();
  assert.equal(requests.length, 1);
  find('Fine').onclick();
  data = {...data, reply:'waiting', arrivals:true, open:[{...fixture.open[0], id:'later'}]};
  await find('Send one reply').onclick();
  assert(find('Sent. Waiting to be recorded. Other choices are still open.'));
  assert(!find('Send one reply'));
  data = {...data, reply:'recorded'};
  await find('Check choices').onclick();
  assert(find('Reply recorded. Other choices are still open.'));
  assert.deepEqual(requests[1], {seen:'next', answered:['new'], flags:[]});
  await find('Send one reply').onclick({detail:2});
  assert.equal(requests.length, 2);
  data = {...data, reply:'refused', arrivals:false};
  await load();
  assert(find('Reply refused or choices changed. Check the list and send again.'));
  data = {...data, reply:'waiting', replyId:'r1'};
  await load();
  data = {...data, reply:'cancelled', notes:{later:'Retry this'}};
  await find('Cancel pending reply').onclick();
  assert.deepEqual(requests.pop(), {cancel:'r1'});
  assert.equal(tag('textarea').value, 'Retry this');
  find('Change it').onclick();
  await load();
  assert(tag('textarea').hidden);
  const reopened = el('div');
  await window.OSRC_HUB_CHOICES(reopened, el, async () => data)();
  assert(reopened.all().find(n => n.tag === 'textarea').hidden);
  data = {...data, replyId:'second'};
  await load();
  assert(!tag('textarea').hidden);
  data = {...data, reply:'recorded', open:[]};
  await find('Send one reply').onclick();
  assert(find('No choices to review.'));
  const cards = () => root.all().filter(n => n.tag === 'article');
  assert.equal(cards().length, 0);
  data = {...data, importErrors:['Cannot import job A. Check choice-pending.']};
  await load();
  assert(find(data.importErrors[0]) && !find('Fine') && !find('Change it'));
  for (const count of [1,8,9]) {
    data = {...fixture, blocking:[], open:Array.from({length:count}, (_, i) =>
      ({...fixture.open[0], scope:'<img src=x>', id:String(i)})),
      flagged:[{...fixture.blocking[0], state:'flagged', flag:'still waiting'}]};
    await load();
    assert(find('still waiting') && find('<img src=x>') && !tag('img'));
    assert.equal(cards().length, Math.min(count,8));
    assert.equal(root.all().filter(n => n.tag === 'circle').length, cards().length);
    assert(tag('figcaption') && tag('svg')['aria-hidden'] === 'true');
  }
  assert(find('Showing 8 of 9'));
  find('Fine').onclick();
  find('Fine').onclick();
  await find('Send one reply').onclick();
  assert(find('Tap Fine or Change it on a choice first.'));
  find('Fine').onclick();
  find('Next cards').onclick();
  assert.equal(cards().length, 1);
  find('Fine').onclick();
  await find('Send one reply').onclick();
  assert.deepEqual(requests.pop().answered, ['8']);
  const sent = [];
  asks = [{project:'Garden', key:'q', question:{q:'Which tree?',options:['Oak','Pine']},
    send:async (...args) => { sent.push(args); asks = []; }}];
  data.blocking = [fixture.blocking[0], {...fixture.blocking[0], id:'no', undo:'no', choice:'Cannot undo'}];
  await load();
  assert.deepEqual(cards().slice(0,3).map(c => c.all().find(n => n.tag === 'h4').textContent),
    ['Cannot undo','Which tree?','Keep the old path']);
  assert.equal(root.all().filter(n => n.tag === 'rect').length, 3, 'two held choices and the question');
  tag('select').value = 'Oak';
  tag('select').onchange();
  await find('Send answer').onclick();
  assert.deepEqual(sent, [['Oak','']]);
  data = {...data, reply:'waiting',pendingIds:['0']};
  await find('Send one reply').onclick();
  assert.deepEqual(requests.pop().answered, ['0']);
  assert.equal(cards().length, 8);
  assert(!find('Fine'));
  data = {...fixture, blocking:[], open:[{...fixture.open[0], choice:'x'.repeat(150), why:'y'.repeat(200)}]};
  await load();
  assert(tag('h4').textContent.endsWith('…'));
  assert(find('x'.repeat(150)) && find('y'.repeat(200)));
  assert(find('x'.repeat(150)).parent === tag('details'));
  data = {...fixture, damaged:'hash', warning:'Cannot read choices.json'};
  await load();
  assert(!find('Send one reply'));
  await find('Set damaged reply aside').onclick();
  assert.deepEqual(requests.pop(), {setAside:'hash'});
  const failures = [];
  function check(ok, label) { if (!ok) failures.push(label); }
  for (const reply of ['cancelled','refused']) {
    data = {...fixture, reply, replyId:reply, notes:{'0':'Fix X'}, blocking:[],
      open:Array.from({length:17}, (_, i) => ({...fixture.open[0], id:String(i)}))};
    await load();
    assert.equal(tag('textarea').value, 'Fix X');
    find('Change it').onclick();
    find('Next cards').onclick();
    check(find('Next cards').parent.className === 'choice-actions', 'paging gap');
    find('Previous cards').onclick();
    cards()[1].all().find(n => n.textContent === 'Fine').onclick();
    await find('Send one reply').onclick();
    const body = requests.pop();
    check(body.answered.join() === '1' && !body.flags.length, reply + ' clear');
  }
  data = {...fixture, reply:'waiting', pendingIds:['b']};
  await load();
  check(find('Cancel pending reply').parent.className === 'choice-actions', 'cancel gap');
  data = {...fixture, open:[]};
  asks = Array.from({length:8}, (_, i) => ({key:String(i), project:'Garden',
    question:{q:'Switch?', why:'Cache full', rec:'Use SQLite'}}));
  await load();
  check(find('Cache full') && find('Use SQLite'), 'reason and recommendation');
  asks.pop();
  find('Next cards').onclick();
  check(cards().length === 8 && tag('svg').viewBox !== '0 0 272 0', 'clamp page');
  const caption = tag('figcaption').all().map(n => n.textContent).join(' ');
  check(caption.includes('Garden') && caption.includes('Help') && caption.includes('Waiting for you'), 'touches');
  // Everything that waits for the person says so, on its own card and in the legend.
  const base = fixture.blocking[0];
  data = {...fixture, blocking:[{...base, id:'held', project:'Shared', undo:'no'}], open:[{...base, id:'free', project:'Shared', undo:'yes'}]};
  asks = [{key:'ask', project:'Shared', question:{q:'Deploy now?', why:'Tests pass', rec:'Yes'}}];
  await load();
  const said = cards().map(c => c.all().map(n => n.textContent).join(' '));
  const numbers = test => said.map((s, i) => test(s) ? i+1 : 0).filter(Boolean);
  const held = numbers(s => s.includes('Deploy now?') || s.includes('Cannot be undone'));
  check(said.length === 3 && held.length === 2, 'two held cards of three');
  check(numbers(s => s.includes('Waiting for you')).join() === held.join(), 'held cards say they wait');
  const legend = tag('figcaption').all().map(n => n.textContent).join(' ');
  const free = [1,2,3].find(n => !held.includes(n));
  for (const n of held) check(!new RegExp('Can wait: [^·]*' + n).test(legend), 'legend says ' + n + ' can wait');
  check(legend.includes(String(free)), 'legend lists the free card');
  const css = fs.readFileSync(__dirname + '/../lib/hub-assets/hub-choices.css','utf8');
  assert(/\.choice-actions\s*\{[^}]*flex-wrap:wrap;[^}]*gap:8px/.test(css));
  assert.deepEqual(failures, []);
  console.log('PASS choices grouping, flag, duplicate click, reconnect, arrivals, empty and long lists');
})().catch(e => { console.error(e); process.exitCode = 1; });
