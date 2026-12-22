// hub_states.js <hub-work.js>: reads "status<TAB>job state<TAB>category<TAB>attention<TAB>rollup<TAB>now" lines (the export's reading of
// each status word) and prints PASS/FAIL: the page must put the track where the export says it stands.
'use strict';
const fs = require('fs'), vm = require('vm'), w = {};
vm.runInNewContext(fs.readFileSync(process.argv[2], 'utf8'), { window: w, document: {} });
// attention -> the page groups that agree with it. A track being fixed after review has an agent on it, so the
// export says working while the page keeps it with the reviews.
const OK = { finished: ['done'], failed: ['failed'], ready: ['review'], waiting: ['wait'], working: ['work'] }, FIX = /^(fixing|reviewing)/;
const ROLL = { finished: /^done-/, failed: /^stuck$/, ready: /^done-/, waiting: /^waiting$/, working: /^working$/ };
fs.readFileSync(0, 'utf8').trimEnd().split('\n').forEach((line) => {
  const [s, state, cat, att, roll, now] = line.split('\t'), page = w.OSRC_HUB_STAGE({ status: s, attention: att });
  const fits = (g) => (OK[att] || []).includes(g) || (FIX.test(s) && att === 'working' && g === 'review');
  const good = fits(page) && (state || fits(w.OSRC_HUB_STAGE({ status: s })));   // the word alone reads the same too
  const same = good && ROLL[att].test(roll) && (now === 'true') === (att === 'working');
  console.log((same ? 'PASS: ' : 'FAIL: ') + (s || '(no status)') + (state ? ' + ' + state : '') + ' -> ' + page + (same ? '' : ' but export says ' + [cat, att, roll, 'now=' + now].join(', ')));
});
