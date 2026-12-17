// Behaviour tests for the Deploy tab in index.html: hostile names in the plan, the
// Check/Deploy gating, choices sent back to Prepare, the confirmation before a real
// deployment, operation-bound polling and profile saves. The page script runs in a sandbox
// with a fake document and a fake server; no request leaves this process.
// Run: node _deploy-ui-tests.js
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const html = fs.readFileSync('index.html', 'utf8');
const script = html.match(/<script>([\s\S]*?)<\/script>/)[1].replace(/\binit\(\);\s*$/, '');

const T = '00000000-0000-0000-0000-000000000a09';
const W1 = '00000000-0000-0000-0000-000000000a01';
const D1 = '00000000-0000-0000-0000-000000000d01';
const T1 = '00000000-0000-0000-0000-000000000e01';
const T2 = '00000000-0000-0000-0000-000000000e02';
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
    setAttribute() {}, getAttribute() { return null; }, removeAttribute() {}, addEventListener() {},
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
async function fakeFetch(url, options) {
  const path = String(url).replace('http://localhost', '').split('?')[0];
  const method = (options && options.method) || 'GET';
  const body = options && options.body ? JSON.parse(options.body) : null;
  calls.push({ method, path, body });
  const handler = replies[method + ' ' + path];
  if (handler) return handler(body);
  return { ok: true, status: 200, json: async () => ({ ok: true }) };
}
const reply = (status, data) => () => ({ ok: status < 400, status, json: async () => data });

let confirmAnswer = true;
const confirms = [];
const alerts = [];
const storage = {};
const context = vm.createContext({
  window: { location: { origin: 'http://localhost' } },
  document: {
    getElementById: element, createElement: () => makeNode(''),
    querySelectorAll: () => [], addEventListener() {}, body: { dataset: {} }, activeElement: null
  },
  localStorage: { getItem: k => (k in storage ? storage[k] : null), setItem: (k, v) => { storage[k] = String(v); }, removeItem: k => { delete storage[k]; } },
  fetch: fakeFetch, alert: m => alerts.push(String(m)), confirm: m => { confirms.push(String(m)); return confirmAnswer; },
  setTimeout, clearTimeout, setInterval: () => 0, clearInterval: () => {},
  console, Date, Promise, JSON, Math, Object, Array, String, RegExp, Number, Set
});
vm.runInContext(script, context);
const run = code => vm.runInContext(code, context);

function plan(overrides) {
  return Object.assign({
    root: 'C:\\PBIP\\Sales', target: { id: T, name: 'BI DEV' }, itemTypes: ['SemanticModel', 'Report'], fileCount: 12,
    items: [{ type: 'SemanticModel', name: HOSTILE, folder: 'x', selected: true, action: 'update', note: '' },
            { type: 'Report', name: 'Sales', folder: 'y', selected: true, action: 'create', note: 'Connects to the deployed semantic model.' }],
    workspaces: [{ id: W1, name: '<b>PROD</b>', action: 'replace', references: 3, dataflowCount: 1, otherReferences: 1, otherKinds: ['<i>lakehouseId'] }],
    dataflows: [{ id: D1, name: HOSTILE, workspaceId: W1, references: 3, status: 'not-found', targetId: '', targetName: '', candidates: [] }],
    targetDataflows: [{ id: T1, name: 'Alpha' }, { id: T2, name: '</option><script>x()</script>' }],
    replacements: [{ kind: 'Workspace', from: W1, to: T, label: 'PROD' }],
    warnings: [], blockers: ['No dataflow in the target workspace matches ' + HOSTILE]
  }, overrides || {});
}

async function main() {
  run("currentTab = 'deploy'");
  element('deployPath').value = 'C:\\PBIP\\Sales';
  element('deployWorkspaceId').value = T;
  element('deployItemModel').checked = true;
  element('deployItemReport').checked = true;
  element('deploySnapshot').checked = true;  // checked in the markup
  assert.match(html, /id="deploySnapshot" checked>/, 'the copy is on by default');
  run('deployEnv = { available: true }');

  // 1. Hostile names render as text; handlers carry only a row number.
  run(`setPickerText('dws', '${T}')`);
  replies['POST /api/deploy/prepare'] = reply(200, { ok: true, planId: 'plan-1', plan: plan() });
  await run('prepareDeploy(true)');
  assert.equal(calls.at(-1).body.workspaceName, '', 'a workspace ID is not sent as its name');
  assert.equal(run('pickerSelectedText.dws'), 'BI DEV', 'the picker shows the name Power BI returned');
  const markup = element('deployPlan').innerHTML;
  assert.ok(!markup.includes('<img'), 'no image tag from a name');
  assert.ok(!markup.includes('<script'), 'no script tag from a dataflow name');
  assert.ok(!markup.includes('<b>PROD'), 'workspace names are escaped');
  assert.ok(!markup.includes('<i>lakehouseId') && markup.includes('other source'), 'other sources are shown, escaped');
  const handlers = markup.match(/\son\w+="[^"]*"/g) || [];
  assert.ok(handlers.length >= 2, 'the plan has its select handlers');
  handlers.forEach(h => assert.match(h, /^ onchange="onDeploy(WorkspaceAction|DataflowChoice)\(\d+, this\.value\)"$/));
  assert.match(markup, /needs-choice/, 'an unresolved dataflow is marked');
  assert.equal(calls.at(-1).body.refresh, true, 'the Prepare button asks for fresh lookups');

  // 2. Blockers keep Check and Deploy disabled; a clean plan enables them.
  assert.equal(element('btnDeployRun').disabled, true, 'blocked plan: Deploy disabled');
  assert.equal(element('btnDeployCheck').disabled, true, 'blocked plan: Check disabled');

  // 3. A choice prepares again with that choice and without forcing fresh lookups.
  replies['POST /api/deploy/prepare'] = reply(200, { ok: true, planId: 'plan-2', plan: plan({ blockers: [], dataflows: [{ id: D1, name: 'Alpha', workspaceId: W1, references: 3, status: 'chosen', targetId: T1, targetName: 'Alpha', candidates: [] }] }) });
  await run(`onDeployDataflowChoice(0, '${T1}')`);
  const choiceCall = calls.at(-1);
  assert.equal(choiceCall.path, '/api/deploy/prepare');
  assert.equal(choiceCall.body.refresh, false);
  assert.deepEqual(choiceCall.body.dataflowChoices, [{ fromId: D1, toId: T1 }]);
  assert.equal(element('btnDeployRun').disabled, false, 'clean plan: Deploy enabled');
  assert.equal(element('btnDeployCheck').disabled, false, 'clean plan: Check enabled');

  run('deployEnv = { available: false }; updateDeployButtons()');
  assert.equal(element('btnDeployRun').disabled, true, 'no Python: Deploy disabled');
  run('deployEnv = { available: true }; updateDeployButtons()');

  // 4. Editing the folder after Prepare withdraws the plan.
  element('deployPath').value = 'C:\\PBIP\\Other';
  run('onDeployInputChanged()');
  assert.equal(element('btnDeployRun').disabled, true, 'an edit disables Deploy');
  assert.equal(element('deployPlan').innerHTML, '', 'an edit clears the plan');
  element('deployPath').value = 'C:\\PBIP\\Sales';
  await run('prepareDeploy(true)');
  assert.equal(element('btnDeployRun').disabled, false);

  // 5. A real deployment asks first; declining sends nothing.
  confirmAnswer = false;
  const before = calls.length;
  await run('runDeploy(false)');
  assert.equal(calls.length, before, 'declined: no run request');
  assert.match(confirms.at(-1), /BI DEV/);
  assert.match(confirms.at(-1), /UPDATE the existing item/);
  assert.match(confirms.at(-1), /A copy of the items it updates is saved on this computer first/, 'the confirmation says a copy is saved');
  element('deploySnapshot').checked = false;
  await run('runDeploy(false)');
  assert.match(confirms.at(-1), /NO copy of the items it updates is saved/, 'the confirmation warns when the copy is off');

  confirmAnswer = true;
  replies['POST /api/deploy/run'] = reply(200, { ok: true, operationId: 'op-1' });
  let statusState = { operationId: 'other', running: true, phase: 'publishing', logs: [{ time: '10:00:00', text: 'not ours' }] };
  replies['GET /api/deploy/status'] = () => ({ ok: true, status: 200, json: async () => statusState });
  await run('runDeploy(false)');
  const runCall = calls.filter(c => c.path === '/api/deploy/run').at(-1);
  assert.deepEqual(runCall.body, { planId: 'plan-2', checkOnly: false, snapshot: false }, 'the request says the copy is off');
  assert.equal(element('deploySnapshot').checked, true, 'turning the copy off applies to one run only');
  assert.equal(element('btnDeployRun').disabled, true, 'a used plan cannot be deployed twice');
  await run('pollDeployStatus()');
  assert.equal(element('logsDeploy').children.length, 0, 'another operation is not shown');

  statusState = {
    operationId: 'op-1', kind: 'deploy', running: false, phase: 'done', target: { id: T, name: 'BI DEV' },
    staging: { totalReplacements: 4, filesChanged: 2 },
    snapshot: { path: '', items: [], skipped: true, reason: 'turned off' },
    published: [{ type: 'SemanticModel', name: HOSTILE, id: 'model-guid' }],
    logs: [{ time: '10:00:01', text: '<img src=x>' }, { time: '10:00:02', text: '=== DEPLOYED ===' }]
  };
  await run('pollDeployStatus()');
  const logs = element('logsDeploy').children;
  assert.equal(logs.length, 2);
  assert.ok(!logs[0].innerHTML.includes('<img'), 'log text is escaped');
  assert.match(logs[1].innerHTML, /log-text success/);
  assert.equal(element('deploySummaryTitle').textContent, 'Deployed');
  assert.ok(!element('deploySummaryDetails').innerHTML.includes('<img'), 'published names are escaped');
  assert.match(element('deploySummaryDetails').innerHTML, /4 ID replacement/);
  assert.equal(element('statusBadge').textContent, 'Deployed');
  assert.match(element('deploySummaryDetails').innerHTML, /No copy of the replaced items was saved/, 'a run without a copy says so');
  assert.equal(element('btnDeployCopySnapshot').hidden, true);

  // 5b. A run that saved a copy shows where; a failed copy marks its own step.
  statusState = { ...statusState, snapshot: { path: 'C:\\Users\\me\\deploy-snapshots\\20261214-<b>', items: [{ type: 'SemanticModel', name: 'Sales', files: 3 }], skipped: false, reason: '' } };
  run('showDeploySummary(' + JSON.stringify(statusState) + ')');
  assert.match(element('deploySummaryDetails').innerHTML, /as they were before this run are saved in/);
  assert.ok(!element('deploySummaryDetails').innerHTML.includes('<b>'), 'the copy path is escaped');
  assert.equal(element('btnDeployCopySnapshot').hidden, false, 'the copy path can be copied');
  run("updateDeployDots('snapshot')");
  assert.equal(element('dotDeploySnapshot').className, 'dot active');
  assert.equal(element('dotDeployCopy').className, 'dot done');

  // 6. Check passes through without a confirmation and keeps the plan usable.
  replies['POST /api/deploy/prepare'] = reply(200, { ok: true, planId: 'plan-3', plan: plan({ blockers: [] }) });
  await run('prepareDeploy(true)');
  const confirmCount = confirms.length;
  replies['POST /api/deploy/run'] = reply(200, { ok: true, operationId: 'op-2' });
  await run('runDeploy(true)');
  assert.equal(confirms.length, confirmCount, 'Check needs no confirmation');
  assert.equal(calls.filter(c => c.path === '/api/deploy/run').at(-1).body.checkOnly, true);
  statusState = { operationId: 'op-2', kind: 'check', running: false, phase: 'done', target: { id: T, name: 'BI DEV' }, published: [], logs: [] };
  await run('pollDeployStatus()');
  assert.equal(element('btnDeployRun').disabled, false, 'after Check the plan can still be deployed');

  // 7. A refused run shows the reason; a stale plan must be prepared again.
  replies['POST /api/deploy/run'] = reply(409, { ok: false, error: 'The plan you reviewed is no longer the current one. Prepare again.' });
  await run('runDeploy(true)');
  assert.match(element('deployNote').textContent, /Prepare again/);
  assert.equal(element('btnDeployRun').disabled, true);

  // 8. A Prepare abandoned by choosing a profile or New profile does not leave the tab busy.
  let releasePrepare;
  replies['POST /api/deploy/prepare'] = () => new Promise(resolve => { releasePrepare = () => resolve({ ok: true, status: 200, json: async () => ({ ok: true, planId: 'late', plan: plan({ blockers: [] }) }) }); });
  const pending = run('prepareDeploy(true)');
  assert.equal(element('btnDeployPrepare').disabled, true, 'Prepare is busy while it runs');
  run('openNewDeployProfile()');
  element('deployPath').value = 'C:\\PBIP\\Sales';
  element('deployWorkspaceId').value = T;
  run('updateDeployButtons()');
  assert.equal(element('btnDeployPrepare').disabled, false, 'New profile frees the tab at once');
  releasePrepare();
  await pending;
  assert.equal(run('deployPlan'), null, 'the late reply is ignored');
  assert.equal(element('btnDeployPrepare').disabled, false, 'and the tab stays usable');

  // 9. Profiles: the choices are saved; a refused save keeps the previous list.
  run(`deployChoices = { workspaces: { '${W1}': 'keep' }, dataflows: { '${D1}': '${T1}' } }`);
  element('deployProfileName').value = 'Sales to DEV';
  replies['POST /api/deploy-profiles'] = body => ({ ok: true, status: 200, json: async () => ({ ok: true }) });
  await run('saveDeployProfile()');
  const saved = calls.filter(c => c.path === '/api/deploy-profiles' && c.method === 'POST').at(-1).body;
  assert.equal(saved.length, 1);
  assert.deepEqual(saved[0].workspaceActions, [{ id: W1, action: 'keep' }]);
  assert.deepEqual(saved[0].dataflowChoices, [{ fromId: D1, toId: T1 }]);
  replies['POST /api/deploy-profiles'] = reply(400, { ok: false, error: 'Two Deploy profiles are named x' });
  element('deployProfileName').value = 'Second';
  await run('saveDeployProfile()');
  assert.equal(run('deployProfiles.length'), 1, 'a refused save changes nothing');
  assert.match(alerts.at(-1), /Two Deploy profiles/);

  // 10. Rebind lives inside the Deploy tab: no Rebind pill; a switch picks the mode, and the
  // Deploy pill reopens the mode used last.
  assert.ok(!/id="pillRebind"/.test(html), 'there is no top-level Rebind tab');
  assert.ok(/id="deployModeSwitch"/.test(html) && /id="modeRebind"[^>]*onclick="switchTab\('rebind'\)"/.test(html), 'the Deploy tab has the manual rebind switch');
  assert.ok(/id="pillDeploy"[^>]*onclick="switchTab\(deployMode\)"/.test(html), 'the Deploy pill opens the last mode');
  run("switchTab('refresh')");
  assert.equal(element('deployModeSwitch').style.display, 'none', 'the switch is hidden outside Deploy');
  assert.ok(!element('pillDeploy').classList.contains('active'));
  run("switchTab('rebind')");
  assert.ok(element('pillDeploy').classList.contains('active'), 'the Deploy pill stays active in manual rebind');
  assert.ok(element('modeRebind').classList.contains('active') && !element('modeDeploy').classList.contains('active'), 'the switch shows manual rebind');
  assert.equal(element('deployModeSwitch').style.display, '');
  assert.equal(element('formRebind').style.display, '', 'the Rebind form shows');
  assert.equal(element('controlsRebind').style.display, '', 'Scan and Apply show');
  assert.equal(element('formDeploy').style.display, 'none');
  assert.equal(element('rebindProfileList').style.display, '', 'the saved Rebind profiles show');
  assert.equal(element('deployProfileList').style.display, 'none');
  assert.equal(storage['deploy-mode'], 'rebind');
  run("switchTab('partition-refresh')");
  run('switchTab(deployMode)');
  assert.equal(run('currentTab'), 'rebind', 'the Deploy pill reopens manual rebind');
  run("switchTab('deploy')");
  assert.equal(element('formDeploy').style.display, '');
  assert.equal(element('formRebind').style.display, 'none');
  assert.equal(element('rebindProfileList').style.display, 'none');
  assert.ok(element('modeDeploy').classList.contains('active'));
  assert.equal(storage['deploy-mode'], 'deploy');

  const pipeline = {
    pipelineId: W1, pipelineName: HOSTILE,
    source: { id: D1, name: 'Development', order: 0, workspaceId: T, workspaceName: 'Development workspace' },
    target: { id: T1, name: 'Test', order: 1, workspaceId: T2, workspaceName: 'Test workspace' }
  };
  const production = {
    pipelineId: W1, pipelineName: HOSTILE, source: pipeline.target,
    target: { id: W1, name: 'Production', order: 2, workspaceId: W1, workspaceName: 'Production workspace' }
  };
  const promotion = {
    transition: pipeline, action: 'update', report: { id: D1, name: HOSTILE },
    destinationReport: { id: T1, name: 'Paired report', modelId: T },
    sourceModel: { id: W1, name: 'Dev model' }, destinationModel: { id: T, name: 'Test model' },
    sourceDataflows: { available: true, items: [] },
    targetDataflows: { available: false, error: 'Lookup denied ' + HOSTILE },
    blockers: [], warnings: []
  };
  const promotionRoute = '/api/deploy/promotion/';
  const promotedLink = 'https://app.powerbi.com/groups/' + T2 + '/reports/' + T1;
  replies['POST ' + promotionRoute + 'options'] = reply(200, { transitions: [pipeline, production] });
  replies['POST ' + promotionRoute + 'reports'] = reply(200, { reports: [{ id: D1, name: HOSTILE }], models: [{ id: W1, name: 'Development model' }] });
  replies['POST ' + promotionRoute + 'preview'] = reply(200, { planId: 'promotion-plan', preview: promotion });
  element('deployPath').value = '';
  element('deployWorkspaceId').value = T;
  run("deployEnv = { available: false }");
  await run('openPromotion()');
  assert.equal(element('formPromotion').style.display, '');
  assert.equal(element('formDeploy').style.display, 'none');
  assert.equal(element('sidebarSubtitle').textContent, 'Promote a published report or semantic model through Fabric');
  assert.equal(element('promotionDataflowNotice').hidden, false);
  assert.match(element('promotionTransition').innerHTML, /Test to Production/);
  assert.ok(element('promotionTransition').innerHTML.includes('&lt;img'), 'stage option escapes the pipeline name');
  assert.ok(element('promotionReport').innerHTML.includes('&lt;img'), 'report options escape service names');
  assert.equal(element('promotionReport').value, '', 'published report is not assumed on standalone entry');
  element('promotionReport').value = D1;
  await run('previewPromotion()');
  assert.deepEqual(calls.at(-1).body, { reportId: D1, pipelineId: W1, sourceStageId: D1, targetStageId: T1 });
  assert.equal(element('btnPromotionConfirm').disabled, false, 'promotion needs neither a local folder nor Python');
  const reviewed = element('promotionPreview').innerHTML;
  assert.match(reviewed, /Development to Test/);
  assert.match(reviewed, /Update Paired report/);
  assert.match(reviewed, /No upstream dataflow links/);
  assert.match(reviewed, /Lookup denied/);
  assert.ok(!reviewed.includes('<img'), 'preview escapes service content');

  replies['POST ' + promotionRoute + 'diff'] = reply(200, { phase: 'unavailable', error: 'Definitions denied.' });
  await run('viewPromotionDifferences()');
  assert.match(element('promotionDifferences').textContent, /Definitions denied/);
  assert.equal(element('btnPromotionConfirm').disabled, false, 'optional differences can be unavailable');
  replies['POST ' + promotionRoute + 'diff'] = reply(200, {
    phase: 'ready', changes: [{ change: 'Added', page: 'Totals', kind: 'Visual', name: HOSTILE }]
  });
  await run('viewPromotionDifferences()');
  assert.match(element('promotionDifferences').innerHTML, /Added/);
  assert.ok(!element('promotionDifferences').innerHTML.includes('<img'), 'differences escape service content');

  const originalPromotionDelay = run('promotionDelay');
  run('promotionDelay = async () => {}');
  let finishComparison;
  let comparisonPolls = 0;
  replies['POST ' + promotionRoute + 'diff'] = () => {
    if (comparisonPolls++ === 0) return reply(202, { phase: 'loading', readyDefinitions: 1 })();
    return new Promise(resolve => { finishComparison = resolve; });
  };
  run('setStatus("Idle", "")');
  const comparison = run('viewPromotionDifferences()');
  assert.equal(element('statusBadge').textContent, 'Comparing reports');
  assert.equal(element('btnPromotionDifferences').textContent, 'Comparing...');
  await new Promise(resolve => setImmediate(resolve));
  assert.match(element('promotionDifferences').textContent, /1 of 2 definitions ready/);
  finishComparison(reply(200, { phase: 'ready', changes: [] })());
  await comparison;
  context.promotionDelay = originalPromotionDelay;
  assert.match(element('promotionDifferences').innerHTML, /No report content differences found between Development and Test/);
  assert.equal(element('btnPromotionDifferences').textContent, 'View differences');
  assert.equal(element('statusBadge').textContent, 'Idle');

  element('promotionNoteText').value = 'Ready for review';
  confirmAnswer = false;
  const beforePromotion = calls.length;
  await run('confirmPromotion()');
  assert.equal(calls.length, beforePromotion, 'declining confirmation sends nothing');
  assert.match(confirms.at(-1), /Development to Test/);
  confirmAnswer = true;
  replies['POST ' + promotionRoute + 'confirm'] = reply(409, { error: 'Preview changed.', changed: true });
  await run('confirmPromotion()');
  assert.equal(element('btnPromotionConfirm').disabled, true);
  assert.match(element('promotionMessage').textContent, /Preview changed/);

  await run('previewPromotion()');
  element('promotionNoteText').value = 'Ready for review';
  const accepted = { operationId: 'local-promotion', deploymentId: T1, reportName: HOSTILE, transition: pipeline, phase: 'submitted', running: true };
  replies['POST ' + promotionRoute + 'confirm'] = reply(200, accepted);
  await run('confirmPromotion()');
  assert.deepEqual(calls.at(-1).body, { planId: 'promotion-plan', note: 'Ready for review' });
  assert.equal(element('promotionStatusTitle').textContent, 'Deploying report');
  assert.equal(element('btnPromotionPreview').disabled, true);
  assert.equal(element('btnDeployRun').disabled, true);
  replies['GET ' + promotionRoute + 'status'] = reply(200, {
    ...accepted, phase: 'done', running: false, result: { action: 'update', name: 'Paired report', model: 'Test model', url: promotedLink }
  });
  await run('attachPromotion()');
  run('clearTimeout(promotionTimer); promotionTimer = null');
  assert.equal(element('promotionStatusTitle').textContent, 'Report deployed');
  assert.match(element('promotionStatusMessage').innerHTML, /Open destination report/);
  assert.ok(!element('promotionStatusMessage').innerHTML.includes('<img'));

  run("deployOperationId = 'publish-to-dev'");
  await run(`showPublishedPromotion({ operationId: 'publish-to-dev', kind: 'deploy', phase: 'done', target: { id: '${T}' }, published: [{ type: 'Report', id: '${D1}' }] })`);
  assert.equal(element('btnPromotePublished').hidden, false);
  await run('openPromotion(deployPublishedItem)');
  assert.equal(element('promotionReport').value, D1, 'publish hands off the returned service ID');

  const modelOnly = {
    ...promotion, report: undefined, destinationReport: undefined, action: 'update',
    sourceModel: { id: W1, name: 'Development model' }, destinationModel: { id: T, name: 'Test model' },
    sourceDataflows: { available: true, items: [{ id: T1, name: 'BI_Calendar', workspaceId: T }] }
  };
  assert.match(element('promotionReport').innerHTML, /optgroup label="Semantic models"/);
  element('promotionReport').value = W1;
  replies['POST ' + promotionRoute + 'preview'] = reply(200, { planId: 'model-only', preview: modelOnly });
  await run('onPromotionReportChanged()');
  assert.equal(calls.at(-1).body.modelId, W1);
  assert.equal(calls.at(-1).body.reportId, undefined);
  assert.match(element('promotionPreview').innerHTML, /Update Test model/);
  assert.match(element('promotionPreview').innerHTML, /BI_Calendar/);
  assert.equal(element('promotionConnected').innerHTML, '', 'upstream dataflows appear only as references');
  confirmAnswer = false;
  await run('confirmPromotion()');
  assert.match(confirms.at(-1), /update the paired destination semantic model/);
  run("renderPromotionStatus({ operationId: 'model-op', itemType: 'SemanticModel', itemName: 'Development model', phase: 'done', result: { action: 'update', id: 'model' } })");
  assert.equal(element('promotionStatusTitle').textContent, 'Semantic model deployed');

  element('promotionReport').value = D1;
  replies['POST ' + promotionRoute + 'preview'] = reply(200, {
    planId: 'report-with-model', preview: {
      ...promotion,
      connected: [
        { id: W1, name: 'Development model', type: 'SemanticModel', eligible: true, action: 'update' },
        { id: T1, name: 'BI_Calendar', type: 'Dataflow', eligible: true }
      ]
    }
  });
  await run('onPromotionReportChanged()');
  assert.match(element('promotionConnected').innerHTML, /Development model/);
  assert.doesNotMatch(element('promotionConnected').innerHTML, /BI_Calendar/);
  run('changePromotionConnected(0, true)');
  assert.equal(element('btnPromotionConfirm').disabled, true, 'changing the selected model requires another preview');
  await run('previewPromotion()');
  assert.deepEqual(calls.at(-1).body.connectedIds, [W1]);

  run("setDeployWorkflow('publish')");
  assert.equal(element('sidebarSubtitle').textContent, 'Publish a PBIP folder to any Workspace with automatic rebind with fabric-cicd');
  assert.equal(element('promotionDataflowNotice').hidden, true);
  assert.match(html, /id="promotionDataflowNotice" hidden>Dataflows are currently unsupported/);
  assert.match(html, /#promotionDataflowNotice\s*\{[^}]*background: var\(--warn-soft\)/);
  assert.match(html, /id="selectPublishWorkflow"[^>]*>Publish with rebind</);
  assert.match(html, /id="selectPromotionWorkflow"[^>]*>Deploy</);

  // Download PBIP: the third workflow, its pickers, the request, polling and the result.
  const R1 = '00000000-0000-0000-0000-000000000b01';
  const M1 = '00000000-0000-0000-0000-000000000c01';
  assert.match(html, /id="selectDownloadWorkflow"[^>]*>Download PBIP</);
  run("setDeployWorkflow('download')");
  assert.equal(element('formDownload').style.display, '', 'the download form is shown');
  assert.equal(element('formDeploy').style.display, 'none', 'the publish form is hidden');
  assert.equal(element('formPromotion').style.display, 'none', 'the promotion form is hidden');
  assert.equal(element('promotionDataflowNotice').hidden, true, 'the promotion notice is hidden');
  assert.equal(element('pageTitle').textContent, 'Download PBIP');
  assert.equal(element('btnDownloadRun').disabled, true, 'nothing chosen: Download disabled');

  replies['GET /api/catalog/items'] = reply(200, { ok: true, reports: [{ id: R1, name: HOSTILE, datasetId: M1, datasetWorkspaceId: W1 }], semanticModels: [{ id: M1, name: 'Sales model', isRefreshable: true }], dataflows: [] });
  run(`pickDownloadWorkspace({ id: '${W1}', name: 'BI DEV' })`);
  const sourceItems = await run('downloadItemPickerItems()');
  assert.deepEqual(sourceItems.map(i => i.group), ['Reports', 'Semantic models'], 'reports and models are offered');
  assert.equal(sourceItems[0].value.type, 'Report');
  assert.equal(sourceItems[1].value.type, 'SemanticModel');
  run(`pickDownloadItem(${JSON.stringify(sourceItems[0].value)})`);
  assert.equal(element('btnDownloadRun').disabled, true, 'no folder yet: Download disabled');
  element('downloadParent').value = 'C:\\Projects\\';
  run('onDownloadInputChanged()');
  assert.equal(element('btnDownloadRun').disabled, false, 'workspace, item and folder: Download enabled');
  assert.match(element('downloadTargetNote').textContent, /^Saved to C:\\Projects\\___img src=x onerror=alert\(1\)_\./, 'the target folder name is shown as the server will make it');
  assert.equal(JSON.parse(storage['download-form']).parent, 'C:\\Projects\\', 'the folder is remembered');

  run(`pickDownloadWorkspace({ id: '${T}', name: 'Other' })`);
  assert.equal(run('downloadSelection.item'), null, 'another workspace clears the chosen item');
  assert.equal(element('btnDownloadRun').disabled, true);
  run(`pickDownloadWorkspace({ id: '${W1}', name: 'BI DEV' })`);
  run(`pickDownloadItem(${JSON.stringify(sourceItems[0].value)})`);

  replies['POST /api/download/start'] = reply(409, { ok: false, error: 'A download is already running' });
  await run('runDownload()');
  assert.equal(element('downloadNote').textContent, 'A download is already running', 'a refusal is shown');
  assert.equal(element('btnDownloadRun').disabled, false, 'a refusal leaves Download available');

  replies['POST /api/download/start'] = reply(200, { ok: true, operationId: 'dl-1' });
  replies['GET /api/download/status'] = reply(200, { operationId: 'dl-1', running: true, phase: 'downloading', logs: [{ time: '10:00:00', text: 'Download report ' + HOSTILE }] });
  await run('runDownload()');
  const startCall = calls.filter(c => c.path === '/api/download/start').at(-1);
  assert.deepEqual(startCall.body, { workspaceId: W1, itemId: R1, itemType: 'Report', parentFolder: 'C:\\Projects\\' }, 'the request names the item and the folder');
  await run('pollDownloadStatus()');
  assert.equal(element('btnDownloadRun').disabled, true, 'running: Download disabled');
  assert.equal(element('statusBadge').textContent, 'Downloading');
  assert.ok(!element('logsDownload').children[0].innerHTML.includes('<img'), 'log lines are escaped');

  replies['GET /api/download/status'] = reply(200, { operationId: 'dl-1', running: false, phase: 'done', logs: [], result: { path: 'C:\\Projects\\Sales <b>', files: 12, binding: 'byConnection', reportSaved: true, modelSaved: false, warning: 'The semantic model could not be downloaded <i>' } });
  await run('pollDownloadStatus()');
  assert.equal(element('downloadSummaryTitle').textContent, 'Downloaded');
  assert.match(element('downloadSummaryMessage').innerHTML, /connects live/, 'a live-connected report is explained');
  assert.ok(!element('downloadSummaryMessage').innerHTML.includes('<b>'), 'the path is escaped');
  assert.ok(!element('downloadSummaryDetails').innerHTML.includes('<i>'), 'the warning is escaped');
  assert.equal(element('btnDownloadCopyPath').hidden, false, 'the path can be copied');
  assert.equal(element('statusBadge').textContent, 'Downloaded');
  assert.equal(element('btnDownloadRun').disabled, false, 'finished: Download available again');

  replies['GET /api/download/status'] = reply(200, { operationId: 'dl-1', running: false, phase: 'failed', error: 'The folder C:\\Projects\\Sales already exists and is not empty.', logs: [] });
  await run('pollDownloadStatus()');
  assert.equal(element('downloadSummaryTitle').textContent, 'Download failed');
  assert.match(element('downloadSummaryMessage').innerHTML, /already exists/);
  assert.equal(element('btnDownloadCopyPath').hidden, true);

  replies['GET /api/pick-folder'] = reply(200, { path: 'D:\\Exports' });
  await run('browseDownloadFolder()');
  assert.equal(element('downloadParent').value, 'D:\\Exports', 'Browse fills the folder');
  assert.match(calls.filter(c => c.path === '/api/pick-folder').at(-1).method, /GET/);

  run("setDeployWorkflow('publish')");
  assert.equal(element('formDownload').style.display, 'none', 'leaving Download hides its form');
  assert.equal(element('formDeploy').style.display, '', 'the publish form comes back');

  console.log('Deploy UI tests OK');
}

main().catch(error => { console.error(error); process.exitCode = 1; });
