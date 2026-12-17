// Behaviour tests for Compare in index.html (the fourth workflow on the Deploy tab): the
// pickers and the match by name in workspace B, the options per item type, the request,
// polling bound to the operation, the grouped result and escaping of names. The page
// script runs in a sandbox with a fake document and a fake server; no request leaves this
// process.
// Run: node _compare-ui-tests.js
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const html = fs.readFileSync('index.html', 'utf8');
const script = html.match(/<script>([\s\S]*?)<\/script>/)[1].replace(/\binit\(\);\s*$/, '');

const WA = '00000000-0000-0000-0000-000000000a01';
const WB = '00000000-0000-0000-0000-000000000a02';
const RA = '00000000-0000-0000-0000-000000000b01';
const RB = '00000000-0000-0000-0000-000000000b02';
const RB2 = '00000000-0000-0000-0000-000000000b03';
const MA = '00000000-0000-0000-0000-000000000c01';
const DA = '00000000-0000-0000-0000-000000000d01';
const DB = '00000000-0000-0000-0000-000000000d02';
const HOSTILE = '"><img src=x onerror=alert(1)>';

function makeNode(id) {
  const classes = new Set();
  return {
    id, value: '', textContent: '', hidden: false, checked: false, disabled: false, style: {}, children: [], _innerHTML: '',
    get className() { return Array.from(classes).join(' '); },
    set className(v) { classes.clear(); String(v || '').split(/\s+/).filter(Boolean).forEach(c => classes.add(c)); },
    get innerHTML() { return this._innerHTML; },
    set innerHTML(v) { this._innerHTML = String(v); this.children = []; },
    classList: {
      add: (...c) => c.forEach(x => classes.add(x)), remove: (...c) => c.forEach(x => classes.delete(x)),
      toggle: (c, on) => { if (on === undefined ? !classes.has(c) : on) classes.add(c); else classes.delete(c); },
      contains: c => classes.has(c)
    },
    setAttribute(name, value) { this['attr:' + name] = value; }, getAttribute(name) { return this['attr:' + name] || null; }, removeAttribute() {}, addEventListener() {},
    appendChild(child) { this.children.push(child); return child; },
    querySelector: () => null,
    querySelectorAll(selector) { return selector === '.log-entry' ? this.children : []; },
    select() {}, scrollIntoView() {}, focus() {}
  };
}
const elements = new Map();
function element(id) {
  if (!elements.has(id)) elements.set(id, makeNode(id));
  return elements.get(id);
}

const calls = [];
const replies = {};
const catalog = {};
async function fakeFetch(url, options) {
  const full = String(url).replace('http://localhost', '');
  const [path, query] = full.split('?');
  const params = new URLSearchParams(query || '');
  const method = (options && options.method) || 'GET';
  const body = options && options.body ? JSON.parse(options.body) : null;
  calls.push({ method, path, query: query || '', body });
  if (path === '/api/catalog/items') {
    const data = catalog[params.get('workspaceId')];
    return { ok: !!data, status: data ? 200 : 404, json: async () => data || { ok: false, error: 'no workspace' } };
  }
  const handler = replies[method + ' ' + path];
  if (handler) return handler(body, params);
  return { ok: true, status: 200, json: async () => ({ ok: true }) };
}
const reply = (status, data) => () => ({ ok: status < 400, status, json: async () => data });

const storage = {};
const context = vm.createContext({
  window: { location: { origin: 'http://localhost' } },
  document: {
    getElementById: element, createElement: () => makeNode(''),
    querySelectorAll: () => [], addEventListener() {}, body: { dataset: {} }, activeElement: null
  },
  localStorage: { getItem: k => (k in storage ? storage[k] : null), setItem: (k, v) => { storage[k] = String(v); }, removeItem: k => { delete storage[k]; } },
  fetch: fakeFetch, alert: () => {}, confirm: () => true, URLSearchParams,
  setTimeout, clearTimeout, setInterval: () => 0, clearInterval: () => {},
  console, Date, Promise, JSON, Math, Object, Array, String, RegExp, Number, Set
});
vm.runInContext(script, context);
const run = code => vm.runInContext(code, context);
const plain = v => JSON.parse(JSON.stringify(v));
const flush = () => new Promise(resolve => setImmediate(resolve));

async function main() {
  // The fourth workflow button and its form.
  assert.match(html, /id="selectCompareWorkflow"[^>]*>Compare</, 'Compare is a button in the workflow row');
  assert.match(html, /id="compareIncludeReport" checked/, 'the report is compared by default');
  assert.match(html, /id="compareIncludeModel" checked/, 'the model is compared by default');
  assert.match(html, /id="compareIncludeDataflows" checked/, 'the dataflows are compared by default');
  element('compareIncludeReport').checked = true;
  element('compareIncludeModel').checked = true;
  element('compareIncludeDataflows').checked = true;
  run("currentTab = 'deploy'");
  run("setDeployWorkflow('compare')");
  assert.equal(element('formCompare').style.display, '', 'the compare form is shown');
  assert.equal(element('controlsCompare').style.display, '');
  assert.equal(element('compareOutput').style.display, '');
  ['formDeploy', 'formDownload', 'formPromotion'].forEach(id => assert.equal(element(id).style.display, 'none', id + ' is hidden'));
  assert.equal(element('selectCompareWorkflow')['attr:aria-pressed'], 'true');
  assert.equal(element('pageTitle').textContent, 'Compare workspaces');
  assert.equal(element('btnCompareRun').disabled, true, 'nothing chosen: Compare disabled');

  catalog[WA] = { ok: true, reports: [{ id: RA, name: 'Tender Dashboard', datasetId: MA, datasetWorkspaceId: WA }], semanticModels: [{ id: MA, name: 'Tender model' }], dataflows: [{ id: DA, name: 'Dictionaries' }] };
  catalog[WB] = { ok: true, reports: [{ id: RB, name: 'tender dashboard', datasetId: MA, datasetWorkspaceId: WB }, { id: RB2, name: 'Other' }], semanticModels: [{ id: MA, name: 'Tender Dashboard' }], dataflows: [{ id: DB, name: 'Dictionaries' }] };

  // Side A offers all three kinds; side B only the kind chosen in A.
  run(`pickCompareWorkspace('a', { id: '${WA}', name: 'BI EURASIA DEV' })`);
  const itemsA = await run("compareItemPickerItems('a')");
  assert.deepEqual(plain(itemsA.map(i => i.group)), ['Reports', 'Semantic models', 'Dataflows'], 'A offers reports, semantic models and dataflows');
  run(`pickCompareItem('a', ${JSON.stringify(itemsA[0].value)})`);
  run(`pickCompareWorkspace('b', { id: '${WB}', name: 'BI EURASIA TEST' })`);
  await flush(); await flush();
  assert.deepEqual(JSON.parse(JSON.stringify(run('compareSelection.b.item'))), { type: 'Report', id: RB, name: 'tender dashboard' }, 'the report with the same name (any case) is chosen in B');
  assert.match(element('compareMatchNote').textContent, /^Chosen by name/);
  const itemsB = await run("compareItemPickerItems('b')");
  assert.deepEqual(plain(itemsB.map(i => i.group)), ['Reports', 'Reports'], 'B offers only reports when A is a report');
  assert.equal(element('btnCompareRun').disabled, false, 'both sides chosen: Compare enabled');
  ['compareIncludeReportRow', 'compareIncludeModelRow', 'compareIncludeDataflowsRow'].forEach(id => assert.equal(element(id).hidden, false, id + ' is offered for a report'));

  // The user can choose another item in B.
  run(`pickCompareItem('b', ${JSON.stringify(itemsB[1].value)})`);
  assert.equal(run('compareSelection.b.item.id'), RB2);
  assert.equal(element('compareMatchNote').textContent, '', 'a manual choice clears the note');

  // A semantic model: no report option; two same-named models are not guessed.
  run(`pickCompareItem('a', ${JSON.stringify(itemsA[1].value)})`);
  assert.equal(element('compareIncludeReportRow').hidden, true, 'a model has no report option');
  assert.equal(element('compareIncludeModelRow').hidden, false);
  await flush(); await flush();
  assert.equal(run('compareSelection.b.item'), null, 'no model named "Tender model" in B: nothing is chosen');
  assert.match(element('compareMatchNote').textContent, /has no semantic model named "Tender model"/);
  assert.equal(element('btnCompareRun').disabled, true, 'B not chosen: Compare disabled');

  catalog[WB].dataflows.push({ id: '00000000-0000-0000-0000-000000000d09', name: 'DICTIONARIES' });
  run("catalogItemsCache['" + WB + "'] = undefined; delete catalogItemsCache['" + WB + "']");
  run(`pickCompareItem('a', ${JSON.stringify(itemsA[2].value)})`);
  await flush(); await flush();
  assert.equal(run('compareSelection.b.item'), null, 'two dataflows with the name: nothing is guessed');
  assert.match(element('compareMatchNote').textContent, /has 2 items of this type named "Dictionaries"/);
  assert.equal(element('compareIncludeGroup').hidden, true, 'a dataflow is compared on its own');
  run(`pickCompareItem('b', { type: 'Dataflow', id: '${DB}', name: 'Dictionaries' })`);
  assert.equal(element('btnCompareRun').disabled, false);
  assert.deepEqual(JSON.parse(JSON.stringify(run('compareRequestBody()'))), { itemType: 'Dataflow', workspaceA: WA, itemA: DA, workspaceB: WB, itemB: DB, includeReport: false, includeModel: false, includeDataflows: true }, 'a dataflow request');

  // Back to the report, with only the report and model ticked.
  run(`pickCompareItem('a', ${JSON.stringify(itemsA[0].value)})`);
  await flush(); await flush();
  element('compareIncludeDataflows').checked = false;
  run('onCompareOptionsChanged()');
  const saved = JSON.parse(storage['compare-form']);
  assert.equal(saved.includeDataflows, false, 'the options are remembered');
  assert.equal(saved.b.workspaceId, WB, 'the workspaces are remembered');
  element('compareIncludeReport').checked = false;
  element('compareIncludeModel').checked = false;
  run('onCompareOptionsChanged()');
  assert.equal(element('btnCompareRun').disabled, true, 'nothing ticked: Compare disabled');
  element('compareIncludeReport').checked = true;
  element('compareIncludeModel').checked = true;
  run('onCompareOptionsChanged()');

  // A refusal is shown and leaves Compare available.
  replies['POST /api/compare/start'] = reply(409, { ok: false, error: 'A comparison is already running' });
  await run('runCompare()');
  assert.equal(element('compareNote').textContent, 'A comparison is already running');
  assert.equal(element('btnCompareRun').disabled, false);

  // A run: the request, polling bound to the operation, the result.
  replies['POST /api/compare/start'] = reply(200, { ok: true, operationId: 'op-1' });
  replies['GET /api/compare/status'] = reply(200, { operationId: 'op-1', running: true, phase: 'downloading', progress: 'Downloading report B', logs: [{ time: '10:00:00', text: 'Compare report A ' + HOSTILE }] });
  await run('runCompare()');
  const start = calls.filter(c => c.path === '/api/compare/start').at(-1);
  assert.deepEqual(start.body, { itemType: 'Report', workspaceA: WA, itemA: RA, workspaceB: WB, itemB: RB, includeReport: true, includeModel: true, includeDataflows: false }, 'the request names both items and the options');
  await run('pollCompareStatus()');
  assert.equal(element('btnCompareRun').disabled, true, 'running: Compare disabled');
  assert.equal(element('statusBadge').textContent, 'Comparing');
  assert.equal(element('compareNote').textContent, 'Downloading report B...');
  assert.ok(!element('logsCompare').children[0].innerHTML.includes('<img'), 'log lines are escaped');

  replies['GET /api/compare/status'] = reply(200, { operationId: 'someone-else', running: false, phase: 'done', logs: [] });
  await run('pollCompareStatus()');
  assert.equal(element('btnCompareRun').disabled, true, 'another operation\'s status is ignored');

  const result = {
    operationId: 'op-1', itemType: 'Report', a: { name: 'Tender Dashboard', workspaceName: 'BI EURASIA DEV' }, b: { name: HOSTILE, workspaceName: 'BI EURASIA TEST' },
    sections: [
      { id: 'report', title: 'Report', status: 'compared', messages: [], counts: { changed: 1, onlyInA: 0, onlyInB: 1, idsOnly: 0 },
        groups: [{ name: "Page '" + HOSTILE + "'", rows: [
          { kind: 'Visual', label: 'card ' + HOSTILE, change: 'Changed', what: ['moved or resized'], idsOnly: false, details: [] },
          { kind: 'Page', label: 'Page settings', change: 'Only in B', what: ['whole page, 3 visuals'], idsOnly: false, details: [] }], idsOnly: [] }] },
      { id: 'model', title: 'Semantic model', status: 'compared', messages: ['note <b>'], a: { name: 'Tender', workspaceName: 'BI EURASIA DEV' }, b: { name: 'Tender', workspaceName: 'BI EURASIA TEST' },
        counts: { changed: 1, onlyInA: 0, onlyInB: 0, idsOnly: 1 },
        groups: [{ name: 'Table Sales', rows: [{ kind: 'measure', label: 'Measure Total', change: 'Changed', what: ['expression'], idsOnly: false, details: [{ part: 'expression', a: 'SUM(<x>)', b: 'SUM(y)', truncated: false }] }],
          idsOnly: [{ kind: 'partition', label: 'Partition Sales', change: 'Changed', what: ['source'], idsOnly: true, details: [{ part: 'source', a: 'a', b: 'b', truncated: false }] }] }] },
      { id: 'dataflows', title: 'Dataflows', status: 'failed', message: 'Report B <i>needs</i> Contributor.', messages: [], counts: {}, groups: [] }
    ]
  };
  replies['GET /api/compare/status'] = reply(200, { operationId: 'op-1', running: false, phase: 'done', logs: [{ time: '10:01:00', text: '=== COMPARED ===' }],
    summary: [{ id: 'report', title: 'Report', status: 'compared', counts: result.sections[0].counts }, { id: 'model', title: 'Semantic model', status: 'compared', counts: result.sections[1].counts }, { id: 'dataflows', title: 'Dataflows', status: 'failed', counts: {} }] });
  replies['GET /api/compare/result'] = (body, params) => ({ ok: params.get('operationId') === 'op-1', status: params.get('operationId') === 'op-1' ? 200 : 404, json: async () => result });
  await run('pollCompareStatus()');
  assert.equal(element('compareSummaryTitle').textContent, 'Compared');
  const summaryText = element('compareSummaryMessage').innerHTML.replace(/<[^>]+>/g, ' ');
  assert.match(summaryText, /Report:\s+1 changed\s*,\s+1 only in B/);
  assert.match(summaryText, /Dataflows:\s+could not be compared/);
  assert.match(summaryText, /Nothing was changed or saved/);
  assert.equal(element('statusBadge').textContent, 'Compared');
  assert.equal(element('btnCompareRun').disabled, false, 'finished: Compare available again');
  assert.equal(calls.filter(c => c.path === '/api/compare/result').at(-1).query, 'operationId=op-1', 'the result is read for this operation');
  const markup = element('compareResult').innerHTML;
  assert.ok(!markup.includes('<img') && !markup.includes('<i>') && !markup.includes('<x>') && markup.includes('note &lt;b&gt;') && !markup.includes('note <b>'), 'every name, message and expression is escaped');
  { const m = markup.match(/<[^>]*\son\w+=/); assert.ok(!m, 'the result has no inline handlers: ' + (m ? m[0] : '')); }
  assert.match(markup, /<h3>Report<\/h3>/);
  assert.match(markup, /<h5>Page &#39;|<h5>Page '/, 'rows are grouped by page');
  assert.match(markup, /moved or resized/);
  assert.match(markup, /whole page, 3 visuals/);
  assert.match(markup, /<details><summary>[^<]*(?:<span[^>]*>)?Show expression in A and B/, 'a changed expression can be expanded');
  assert.match(markup, /1 item\(s\) differ only in IDs/, 'IDs-only rows are in their own collapsed group');
  assert.match(markup.replace(/<\/?span\b[^>]*>/g, ''), /Not compared\. Report B &lt;i&gt;needs/, 'a section that failed says why');

  // A failed run.
  replies['GET /api/compare/status'] = reply(200, { operationId: 'op-1', running: false, phase: 'failed', error: 'Report B could not be downloaded <b>', logs: [] });
  await run('pollCompareStatus()');
  assert.equal(element('compareSummaryTitle').textContent, 'Comparison failed');
  assert.ok(!element('compareSummaryMessage').innerHTML.includes('<b>'), 'the error is escaped');

  // After a reload the saved choices come back, and the latest result is shown.
  run("compareSelection = { a: { workspaceId: '', workspaceName: '', item: null }, b: { workspaceId: '', workspaceName: '', item: null } }");
  run('restoreCompareForm()');
  assert.equal(run('compareSelection.a.item.id'), RA, 'item A is restored');
  assert.equal(run('compareSelection.b.workspaceId'), WB, 'workspace B is restored');
  element('compareResult').innerHTML = '';
  replies['GET /api/compare/status'] = reply(200, { operationId: 'op-1', running: false, phase: 'done', logs: [], summary: [] });
  await run('attachCompare()');
  assert.match(element('compareResult').innerHTML, /<h3>Semantic model<\/h3>/, 'the latest result is shown after a reload');

  run("setDeployWorkflow('download')");
  assert.equal(element('formCompare').style.display, 'none', 'leaving Compare hides its form');
  assert.equal(element('selectCompareWorkflow')['attr:aria-pressed'], 'false');

  console.log('Compare UI tests OK');
}

main().catch(error => { console.error(error); process.exitCode = 1; });
