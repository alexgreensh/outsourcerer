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
const project = {
  id: 'garden', name: 'Garden project', status: 'shipped', shippedAt: ago(20), reportedAt: ago(8),
  eta: 'about 2h', repo: 'sample/garden', counts: { decide: 99, finished: 1, total: 12 },
  decisions: [question('a', 1), question('b', 3), { ...question('c', 2), q: 'לשתול את Spring עכשיו?' },
    { ...question('d', 30), risk: 'irreversible' },
    { ...question('e', 5), options: [], rec: 'Wait' }, { ...question('f', 2), mainWait: true },
    { ...question('h', 2), q: ' ' }, { ...question('i', 1), status: 'note' },
    ...['j','k'].map(id => ({ ...question(id, 2), q: 'Past?', status: 'done', answer: 'Spring', answeredAt: ago(1) }))],
  jobsWaiting: [{ id: 'z', attention: 'approval', ask: 'owner', short: 'Check dates' },
    { id: 'y', attention: 'question', ask: 'lead', short: 'Review', why: 'The orchestrator stopped the lane.' }],
  lanes: [...Array.from({ length: 10 }, (_, i) => ({ id: 't' + i, short: 'Plant ' + i, status: 'Building', attention: 'working', builder: 'Gardener',
    model: 'Spring model', branch: 'season', issues: '#10 #11', prs: '#12', note: 'A delegate checks the board and gate.' })),
    { id: 'q', short: 'Plan', status: 'Not moving yet', attention: 'waiting' }, { id: 'r', short: 'Prepare', status: 'done', attention: 'finished' }],
  history: { items: [{ kind: 'pr', number: 9, title: 'Last season', url: 'https://github.com/sample/garden/pull/9' }] }
};
const raw = { generated_at: Date.now() / 1000, projects: [project], limits: [
    { name: 'Test plan', id: 'test', cap: 'weekly<=80', used: 58, state: 'low' },
    { name: 'Spent', id: 'spent', state: 'out', used: 100 },
    { name: 'Available', id: 'available', state: 'ok', used: 10 },
    { name: 'No reading', id: 'missing', state: 'unknown' }],
  also: [{ state: 'working', projectId: 'garden', name: 'Gardener' }, { state: 'working', name: 'Independent session' }] };
// The page reads what the engine really writes: a fixture shaped by hand once hid a mismatch between the two.
const home = fs.mkdtempSync(path.join(os.tmpdir(), 'hub-page-'));
const payload = JSON.parse(execFileSync('python3', ['-I', '-B', path.join(lib, 'hub_facts.py'), home], { input: JSON.stringify(raw) }));
fs.rmSync(home, { recursive: true, force: true });
payload.projects[0].decisions.push({ ...question('g', 1), ask: 'lead' });

async function audit(page) {
  const result = await page.evaluate(() => {
    const sizes = new Set(), walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    for (let node; (node = walker.nextNode());) {
      if (!node.textContent.trim()) continue;
      const range = document.createRange();
      range.selectNodeContents(node);
      if (range.getClientRects().length) sizes.add(parseFloat(getComputedStyle(node.parentElement).fontSize));
    }
    const actions = [...document.querySelectorAll('.queue [data-wait]')].filter(c =>
      c.querySelector('.q')?.textContent.trim() && c.querySelector('.opt:enabled, .write:enabled') && c.querySelector('textarea') && c.querySelector('.go'));
    const tooSmall = [...document.querySelectorAll('a,button,summary,input,textarea')].filter(e => {
      const r = e.getBoundingClientRect();
      return e.checkVisibility() && r.width && r.height && (r.width < 44 || r.height < 44);
    }).map(e => e.id || e.textContent);
    const overflow = [...document.querySelectorAll('.rail, .rail-mid, #plans, .main')].filter(e =>
      e.scrollWidth > e.clientWidth).map(e => e.id || e.className);
    return { sizes: [...sizes], tooSmall, overflow, width: document.documentElement.scrollWidth, viewport: innerWidth,
      banned: document.body.innerText.match(/\b(lanes?|tracks?|orchestrators?|unowned|boards?|gates?|delegates?)\b|—/i)?.[0],
      actionCount: actions.length, head: document.querySelector('.home h1')?.innerText };
  });
  assert.equal(result.width, result.viewport);
  assert.deepEqual(result.overflow, []);
  assert.deepEqual(result.tooSmall, []);
  assert.equal(result.banned, undefined);
  assert.ok(result.sizes.length <= 5 && result.sizes.every(n => [14,16,18,24,result.viewport <= 860 ? 30 : 40].includes(n)), result.sizes);
  if (result.head) assert.equal(parseInt(result.head) || 0, result.actionCount, 'each counted question has a form');
}

async function run(browser, width, colorScheme) {
  const page = await browser.newPage({ viewport: { width, height: 850 }, colorScheme, hasTouch: width === 390 });
  const errors = [], answers = {}, posts = [], moves = [];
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
    if (p === '/api/projects/garden/status') {
      const status = req.postDataJSON().status;
      moves.push(status);
      data.projects[0].status = status === 'restore' ? 'idle' : 'shipped';
      return route.fulfill({ json: { ok: true } });
    }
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
  await page.goto('http://hub.test/?t=fixture');
  const visible = sel => page.locator(sel).first().waitFor({ state: 'visible' });
  const text = sel => page.locator(sel).innerText();
  await visible('.queue');
  assert.match(await text('h1'), /^5 questions/);
  assert.deepEqual(await page.locator('.q:visible').allTextContents(), ['Pick d?', 'Pick a?', 'לשתול את Spring עכשיו?']);
  for (const [id, direction] of [['c', 'rtl'], ['a', 'ltr']]) {
    assert.equal(await page.locator('#dec-garden-' + id + ' .q').evaluate(q => getComputedStyle(q).direction), direction);
  }
  await audit(page);
  if (width === 390) {
    assert.equal(await page.locator('#rail').isVisible(), false);
    await page.click('#menu');
    await page.click('#lfold');
  }
  await page.click('#all-plans-head');
  for (const id of ['test', 'spent', 'available', 'missing']) {
    await page.click('#lim-' + id + ' summary');
    assert.equal(await page.locator('#lim-' + id).evaluate(row => row.open), true);
  }
  await audit(page);
  if (width === 390) await page.click('#menu');
  assert.match(await page.locator('#plans').textContent(), /22% left before your 80% cap/);
  await page.keyboard.press('?');
  await visible('.kb-help');
  await page.keyboard.press('Escape');
  assert.equal(await page.locator('.kb-help').count(), 0);
  const ids = new Set();
  for (let i = 0; i < 5; i++) {
    await page.keyboard.press('n');
    ids.add(await page.evaluate(() => document.activeElement.id));
  }
  assert.equal(ids.size, 5);
  assert.equal(await page.locator('.q:visible').count(), 5);
  assert.equal(await page.locator('.queue .write:visible:enabled').count(), 5);
  await audit(page);
  await page.click('#opt-garden-d-0');
  assert.equal(posts.length, 0);
  await page.fill('#note-garden-d', 'Keep this');
  const field = await page.locator('#note-garden-d').elementHandle();
  data.projects[0].summaryAt = Date.now();
  data.projects[0].name = 'Garden updates';
  await Promise.all([page.waitForResponse('**/api/projects'), page.evaluate(() => window.OSRC_HUB_RETRY())]);
  await page.waitForFunction(() => document.querySelector('#plist')?.textContent.includes('Garden updates'));
  assert.equal(await field.evaluate(e => e === document.activeElement && e.isConnected), true);
  data.projects[0].name = project.name;
  await page.click('#send-garden-d');
  await visible('.saved.err');
  assert.match(await text('.saved.err'), /Question withdrawn/);
  assert.equal(await page.inputValue('#note-garden-d'), 'Keep this');
  assert.match(await text('#osrc-alive'), /^Live/);
  await audit(page);
  refuse = false;
  await page.click('#send-garden-d');
  await visible('.sent');
  assert.match(await text('.sent'), /Pick d\?\s+Sent: Spring/);
  await audit(page);
  await page.click('.sent button');
  assert.equal(await page.inputValue('#note-garden-d'), 'Keep this');
  await page.click('#opt-garden-d-1');
  await page.click('#send-garden-d');
  await visible('.sent');
  assert.equal(posts.at(-1).choice, 'Fall');
  answers['garden--d'].at = ago(1);
  await page.reload();
  await visible('.queue');
  assert.equal(await page.locator('.sent:visible').count(), 0, 'an older answer waits in its fold');
  assert.match(await text('#waiting-answers-head'), /1 answer waiting/);
  answers['garden--d'].deliveredAt = ago(0);
  await page.reload();
  await visible('.queue');
  assert.equal(await page.locator('.sent').count(), 0);
  await page.click('#dec-garden-a .dismiss');
  assert.equal(posts.length, 3);
  await page.click('#dec-garden-a .opts .actions button:first-of-type');
  await visible('.sent');
  assert.equal(posts.at(-1).choice, 'No longer needed');
  await page.locator('#tile-garden').scrollIntoViewIfNeeded();
  const scroll = await page.evaluate(() => scrollY);
  await page.click('#tile-garden');
  await visible('.progress');
  assert.equal(await page.locator('#rail').isVisible(), width !== 390);
  assert.doesNotMatch(await text('.stuck'), /Plant|Prepare/, 'work in progress is never listed as stuck');
  assert.equal(await page.locator('.progress .task:visible').count(), 8);
  assert.match(await text('header'), /1 of 12 finished.*No current end time.*Last estimate was/);
  assert.equal(await page.locator('.progress li:first-child').first().locator('a').count(), 3);
  await page.locator('.progress .task').first().click();
  assert.match(await text('.progress'), /Spring model/);
  await page.click('#records-garden-head');
  await page.click('#past-garden-head');
  assert.equal(await page.locator('.hx-list a').count(), 1);
  assert.equal((await text('#past-garden')).match(/Past\?/g).length, 1);
  await audit(page);
  await page.goBack();
  await visible('.home');
  assert.ok(Math.abs(scroll - await page.evaluate(() => scrollY)) <= 2);
  await page.goForward();
  await visible('.progress');
  offline = true;
  await page.evaluate(() => window.OSRC_HUB_RETRY());
  await visible('#retry-load');
  assert.match(await text('h1'), /^Not connected\. Showing \d\d:\d\d/);
  offline = false;
  await page.click('#retry-load');
  await page.locator('#retry-load').waitFor({ state: 'detached' });
  assert.equal(await text('h1'), 'Garden project');
  await page.click('.stamp-top .rfr');
  await visible('#utoast');
  assert.match(await text('#utoast'), /No newer build activity/);
  await page.click('#hdone-garden');
  await page.locator('#hdone-garden', { hasText: 'Mark done' }).waitFor();
  await page.click('#hdone-garden');
  await page.click('#utoast button');
  await page.locator('#hdone-garden', { hasText: 'Mark done' }).waitFor();
  assert.deepEqual(moves, ['restore', 'shipped', 'restore']);
  data.projects[0].name = 'Garden';
  data.projects[0].lanes[0].short = '検査'.repeat(50) + 'Spring'.repeat(20);
  await page.reload();
  await visible('.progress');
  await audit(page);
  data.projects = [];
  data.also = [];
  await page.reload();
  await visible('.home');
  assert.match(await text('header'), /Nothing is running right now/);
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
