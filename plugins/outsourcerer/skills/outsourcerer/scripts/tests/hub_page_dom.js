// Render the actual page in an isolated browser. All requests resolve to local files or synthetic data.
'use strict';
const assert = require('node:assert/strict');
const path = require('node:path');
const fs = require('node:fs');
const os = require('node:os');
const { execFileSync } = require('node:child_process');
const lib = path.join(__dirname, '../lib');
const day = 86400000;
const ago = n => new Date(Date.now() - n * day).toISOString();
const question = (id, days) => ({ id, q: 'Pick ' + id + '?', askedAt: ago(days), status: 'wait', options: ['Spring', 'Fall'] });
const now = Math.floor(Date.now() / 1000);
const lead = (id, state, days) => [{ id, state, lastAt: now - Math.round(days * 86400), name: id }];
const garden = {
  id: 'garden', name: 'Garden project', status: 'building', reportedAt: ago(0.01), repo: 'sample/garden', orchestrators: lead('garden', 'working', 0),
  decisions: [question('a', 0.1), { ...question('c', 0.2), q: 'לשתול את Spring עכשיו?' }, { ...question('d', 2), risk: 'irreversible' }, question('b', 0.3),
    { ...question('f', 0.2), mainWait: true }, { ...question('h', 0.2), q: ' ' }, { ...question('i', 1), status: 'note' },
    { ...question('j', 2), q: 'Past?', status: 'done', answer: 'Spring', answeredAt: ago(1) }],
  lanes: [{ id: 't1', short: 'Plant roses', status: 'Building', attention: 'working', model: 'Spring model' },
    { id: 'r', short: 'Prepare soil', status: 'Done', attention: 'finished' }]
};
// Its session ended days ago: its question and its unfinished row must not ask for anybody.
const old = { id: 'shed', name: 'Shed project', status: 'building', reportedAt: ago(3), repo: 'sample/shed', orchestrators: lead('shed', 'gone', 3),
  next: 'Paint the door', decisions: [question('z', 4)], lanes: [{ id: 'x', short: 'Paint', status: 'Building' }] };
const shipped = { id: 'pond', name: 'Pond project', status: 'shipped', shippedAt: ago(1), reportedAt: ago(1), repo: 'sample/pond', orchestrators: lead('pond', 'idle', 1), decisions: [], lanes: [] };
const raw = { generated_at: Date.now() / 1000, projects: [garden, old, shipped], limits: [
    { name: 'Test plan', id: 'test', cap: 'weekly<=80', used: 58, state: 'low' },
    { name: 'Spent', id: 'spent', state: 'out', used: 100 },
    { name: 'Available', id: 'available', state: 'ok', used: 10 },
    { name: 'No reading', id: 'missing', state: 'unknown' }],
  also: [{ state: 'working', name: 'Garden project' }, { state: 'working', name: 'Independent session' }] };
// The page reads what the engine really writes: a fixture shaped by hand once hid a mismatch between the two.
const home = fs.mkdtempSync(path.join(os.tmpdir(), 'hub-page-'));
const payload = JSON.parse(execFileSync('python3', ['-I', '-B', path.join(lib, 'hub_facts.py'), home], { input: JSON.stringify(raw) }));
fs.rmSync(home, { recursive: true, force: true });
payload.projects[0].decisions.push({ ...question('g', 1), ask: 'lead' });

async function audit(page, where) {
  const wide = await page.evaluate(() => ({ page: document.documentElement.scrollWidth - innerWidth,
    out: [...document.querySelectorAll('.main *')].filter(e => e.checkVisibility() && e.getBoundingClientRect().right > innerWidth + 1
      && !e.closest('[style*="overflow"]')).slice(0, 3).map(e => e.className || e.tagName) }));
  assert.ok(wide.page <= 0, where + ' scrolls sideways: ' + JSON.stringify(wide));
}

async function run(browser, width, colorScheme) {
  const page = await browser.newPage({ viewport: { width, height: 850 }, colorScheme, hasTouch: width === 390 });
  const errors = [], answers = {}, posts = [];
  const data = structuredClone(payload);
  let offline = false, refuse = true;
  page.on('pageerror', e => errors.push(e.message));
  page.setDefaultTimeout(3500);
  await page.route('**/*', route => {
    const req = route.request(), url = new URL(req.url()), p = url.pathname;
    if (url.hostname !== 'hub.test') throw Error('Unexpected external request');
    if (p === '/') return route.fulfill({ path: path.join(lib, 'hub.html') });
    if (p.startsWith('/assets/')) return route.fulfill({ path: path.join(lib, 'hub-assets', p.slice(8)) });
    if (p === '/api/projects' && offline) return route.abort();
    if (p === '/api/projects' || p === '/api/refresh') return route.fulfill({ json: data });
    if (p === '/api/answers' && req.method() === 'GET') return route.fulfill({ json: answers });
    if (p === '/api/answers') {
      const data = req.postDataJSON();
      posts.push(data);
      if (refuse) return route.fulfill({ status: 400, json: { error: 'Question withdrawn' } });
      answers[data.id] = { ...data, at: new Date().toISOString() };
      return route.fulfill({ json: { answer: answers[data.id] } });
    }
    return route.fulfill({ status: 404, body: '' });
  });
  await page.clock.install();
  await page.goto('http://hub.test/?t=fixture');
  const text = sel => page.locator(sel).first().innerText();
  const visible = sel => page.locator(sel).first().waitFor({ state: 'visible' });
  const poll = () => page.clock.runFor(16000);   // the page asks again by itself every 15 s
  const home = async count => {
    await visible('.queue');
    assert.equal(parseInt(await text('h1')), count, 'the headline counts what a person can answer');
    assert.equal(await page.locator('.queue [data-wait]').count(), count, 'and each counted question has its card');
  };
  await home(4);
  const ask = await text('.queue');
  assert.match(ask, /Pick a\?|Pick b\?|Pick d\?/);
  assert.doesNotMatch(ask, /Pick z\?|Pick f\?|Past\?/, 'an ended session, a wait on the lead and a past answer ask nothing');
  const main = await text('.main');
  assert.doesNotMatch(main, /Paint the door/, 'an ended session promises no next step');
  assert.match(main, /2 shipped or ended/);
  await audit(page, 'home');

  // Typing survives a refresh; a refused answer says why and keeps the words.
  await page.goto('http://hub.test/?t=fixture#garden');
  await visible('#dec-garden-d');
  assert.equal(await page.locator('#dec-garden-c .q').evaluate(q => getComputedStyle(q).direction), 'rtl');
  await audit(page, 'project');
  const card = page.locator('#dec-garden-d'), note = card.locator('textarea');
  await card.locator('.opt').first().click();
  assert.equal(posts.length, 0, 'choosing sends nothing');
  await note.fill('Keep this');
  data.projects[0].summaryAt = Date.now(); data.projects[0].name = 'Garden updates';
  await poll();
  assert.equal(await note.inputValue(), 'Keep this', 'a refresh never eats what is being typed');
  await card.locator('.go').click();
  await page.waitForFunction(() => /withdrawn/i.test(document.querySelector('#dec-garden-d')?.innerText || ''));
  assert.equal(await note.inputValue(), 'Keep this');
  refuse = false;
  await card.locator('.go').click();
  await page.waitForFunction(() => !document.querySelector('#dec-garden-d .go:enabled'));
  assert.equal(posts.at(-1).choice, 'Spring');
  assert.equal(posts.at(-1).note, 'Keep this');
  await page.goto('http://hub.test/?t=fixture');
  await home(3);

  // An approval asked after shipping counts once, the same in the headline, the sidebar and the tab. One from before does not.
  const held = (id, attention, ask) => ({ id, short: 'Publish it', attention, ask, state: 'approval' });
  data.projects.find((p) => p.id === 'pond').lanes = [held('new', 'approval', 'owner'), held('then', 'approval', 'lead')];
  await page.reload();
  await page.waitForFunction(() => /^4 /.test(document.querySelector('h1')?.innerText || ''));
  assert.equal(await page.locator('#hcount').textContent(), '4', 'sidebar');
  assert.match(await page.title(), /^\(4\)/, 'tab');
  data.projects.find((p) => p.id === 'pond').lanes = [];

  // The ended project's own page: what is left is history, nothing is stuck or waiting.
  await page.goto('http://hub.test/?t=fixture#shed');
  await page.waitForFunction(() => /Shed project/.test(document.querySelector('.main')?.innerText || ''));
  const shed = await text('.main');
  assert.doesNotMatch(shed, /Stuck|Mark done|Being built/);
  assert.match(shed, /nothing to do/);
  await audit(page, 'ended project');

  offline = true;
  await poll();
  await page.waitForFunction(() => /^Not live/.test(document.querySelector('#osrc-alive')?.innerText.trim() || ''));
  offline = false;
  await poll();
  await page.waitForFunction(() => /^Live/.test(document.querySelector('#osrc-alive')?.innerText.trim() || ''));

  // Long names in any script, then nothing at all.
  data.projects[0].lanes[0].short = '検査'.repeat(50) + 'Spring'.repeat(20);
  await page.goto('http://hub.test/?t=fixture#garden');
  await page.reload();
  await visible('#dec-garden-a');
  await audit(page, 'long names');
  data.projects = []; data.also = [];
  await page.goto('http://hub.test/?t=fixture');
  await page.reload();
  await page.waitForFunction(() => /Nothing/.test(document.querySelector('.main')?.innerText || ''));
  assert.deepEqual(errors, []);
  await page.close();
  console.log('PASS Mission Control DOM', width, colorScheme);
}

(async () => {
  let driver;
  try { driver = require('playwright-core'); }
  catch (e) {
    if (e.code !== 'MODULE_NOT_FOUND') throw e;
    console.log('SKIP: browser checks require playwright-core and a local Chromium executable');
    return;
  }
  const browser = await driver.chromium.launch({ executablePath: process.env.CHROMIUM_PATH, args: ['--use-mock-keychain'] });
  try {
    await run(browser, 1440, 'light');
    await run(browser, 390, 'dark');
  } finally { await browser.close(); }
})().catch(e => { console.error(e); process.exitCode = 1; });
