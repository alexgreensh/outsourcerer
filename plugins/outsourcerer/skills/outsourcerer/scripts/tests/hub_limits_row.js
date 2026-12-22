// Render the Mission Control limits rows with the page's own renderLimits (lib/hub.html) and hub-plans.js, and
// print for each row "<id>\t<the word a screen reader hears>\t<bars drawn>\t<the row's text>". Input on stdin:
// the limits array the page receives (what _osrc_hub_limits exports). Hover cards are not rendered.
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const page = fs.readFileSync(path.join(__dirname, '../lib/hub.html'), 'utf8');
const cut = (a, b) => { const i = page.indexOf(a), j = page.indexOf(b, i); if (i < 0 || j < 0) throw new Error('hub.html changed: ' + a); return page.slice(i, j); };
const src = cut('  const LSTATE = ', '\n') + '\n' + cut('  function renderLimits()', '  const grown = ');

const plansJs = fs.readFileSync(path.join(__dirname, '../lib/hub-assets/hub-plans.js'), 'utf8');
function node(tag) {
  const n = { tag, className: '', id: '', textContent: '', children: [], dataset: {}, style: {}, attrs: {},
    setAttribute(k, v) { this.attrs[k] = v; }, addEventListener() {},
    classList: { add(c) { n.className += ' ' + c; } },
    append(...xs) { xs.forEach((x) => this.children.push(typeof x === 'string' ? { textContent: x, children: [] } : x)); },
    appendChild(x) { this.children.push(x); return x; }, replaceChildren() { this.children = []; } };
  return n;
}
const text = (n) => (n.children.length ? String(n.textContent || '') + n.children.map(text).join('') : String(n.textContent || ''));
const count = (n, c) => (String(n.className || '').split(' ').includes(c) ? 1 : 0) + n.children.reduce((a, x) => a + count(x, c), 0);
const ids = { llist: node('div'), lstamp: node('span') };
const ctx = {
  limits: JSON.parse(fs.readFileSync(0, 'utf8')), plansChecked: 0, db: null, H: null, window: {},
  $: (id) => ids[id] || null,
  el: (tag, cls, t) => { const e = node(tag); if (cls) e.className = cls; if (t != null) e.textContent = t; return e; },
  document: { createElement: node, createTextNode: (t) => ({ textContent: t, children: [] }) },
  ic: () => node('i'), hlogo: () => node('span'), pop() {}, staleCheck() {},
};
vm.runInNewContext(plansJs + src + '\nrenderLimits();', ctx);
ids.llist.children.filter((r) => /^lrow/.test(r.className)).forEach((r) => {
  const word = String(r.attrs['aria-label'] || '').replace(/^[^:]*: /, '').split(', ')[0];
  process.stdout.write([r.id.replace(/^lim-/, ''), word, count(r, 'lbar'), r.children.map(text).join(' ').replace(/\s+/g, ' ').trim()].join('\t') + '\n');
});
