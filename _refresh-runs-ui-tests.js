// Behaviour tests for the Refresh tab's run cards in index.html: several runs at once, the
// selected run's log and status, polling that resumes after a reload. The page script runs
// in a sandbox with a fake document, fake timers and a fake server: nothing reaches Power BI.
// Run: node _refresh-runs-ui-tests.js
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const html = fs.readFileSync('index.html', 'utf8');
const script = html.match(/<script>([\s\S]*?)<\/script>/)[1].replace(/\binit\(\);\s*$/, '');

const WS = '00000000-0000-0000-0000-000000000101';
const MX = '00000000-0000-0000-0000-000000000301';
const MY = '00000000-0000-0000-0000-000000000302';
const RUN_OLD = '20261124-183005-9f0e7d6c';
const RUN_NEW = '20261124-210123-1a2b3c4d';
const RUN_STARTED = '20261125-090000-0a0b0c0d';

// --- fake document: elements keep appended children, so the log can be read back -----------
const elements = new Map();
function element(id) {
  if (!elements.has(id)) {
    const attributes = {};
    let children = [];
    let inner = '';
    const el = {
      id, value: '', textContent: '', innerText: '', className: '', hidden: false, checked: false, disabled: false,
      style: {}, scrollTop: 0, scrollHeight: 0,
      classList: { toggle() {}, add() {}, remove() {} },
      get innerHTML() { return inner; },
      set innerHTML(value) { inner = String(value); children = []; },
      appendChild(child) { children.push(child); return child; },
      querySelectorAll(selector) { return selector === '.log-entry' ? children.filter(c => c.className === 'log-entry') : []; },
      querySelector: () => null,
      setAttribute(name, value) { attributes[name] = String(value); },
      getAttribute(name) { return attributes[name]; },
      removeAttribute(name) { delete attributes[name]; },
      select() {}, scrollIntoView() {}, focus() {}
    };
    elements.set(id, el);
  }
  return elements.get(id);
}
const logLines = () => element('logsRefresh').querySelectorAll('.log-entry').map(entry => entry.innerHTML);

// --- fake server ----------------------------------------------------------------------------
const calls = [];
let runs = [];
const statuses = {};
let startReply = null;
let startBody = null;
async function fakeFetch(url, options) {
  // A real wait between calls, so a page that loops on fetches cannot starve the test's timeout.
  await new Promise(resolve => setImmediate(resolve));
  const full = String(url).replace('http://localhost', '');
  const path = full.split('?')[0];
  calls.push((options && options.method || 'GET') + ' ' + full);
  const reply = (status, body) => ({ ok: status < 400, status, json: async () => JSON.parse(JSON.stringify(body)) });
  if (path === '/api/refresh/runs') return reply(200, { ok: true, runs });
  if (path === '/api/refresh/status') {
    const id = new URLSearchParams(full.split('?')[1] || '').get('id');
    const status = statuses[id];
    if (!status) return reply(404, { ok: false, error: 'Run not found' });
    return reply(status.code || 200, status.body);
  }
  if (path === '/api/refresh/start') { startBody = JSON.parse(options.body); return reply(startReply.code, startReply.body); }
  return reply(200, { ok: true });
}
const statusCalls = () => calls.filter(call => call.startsWith('GET /api/refresh/status'));

function listStatus(extra) {
  return Object.assign({ running: false, result: 'Succeeded', startTime: '2026-11-24T18:30:05.0200000+01:00', endTime: '2026-11-24T19:41:52.7700000+01:00',
    dataflowStatus: 'Success', datasetStatus: 'Completed', emailStatus: 'Skipped', emailWarning: '', error: '' }, extra);
}
function fullStatus(lines, extra) {
  return Object.assign(listStatus(extra), {
    durationSeconds: 0, logs: lines.map((text, i) => ({ time: '21:01:2' + i, text })),
    dataflowDetails: [], semanticModelDetails: [{ id: MY, workspaceId: WS, name: 'Finance Dashboard', workspaceName: 'Contoso DEV', status: 'Completed', error: '' }]
  }, extra);
}

// --- fake timers: one recorded interval that the test fires by hand ------------------------
const intervals = new Map();
const cleared = [];
let nextTimer = 1;
async function fireTimer() {
  assert.equal(intervals.size, 1, 'exactly one polling timer runs');
  await [...intervals.values()][0]();
}

const storage = {};
const context = vm.createContext({
  window: { location: { origin: 'http://localhost' } },
  document: { getElementById: element, createElement: () => ({ innerHTML: '', className: '' }), activeElement: null, querySelectorAll: () => [], addEventListener() {}, body: { dataset: {} } },
  localStorage: { getItem: k => (k in storage ? storage[k] : null), setItem: (k, v) => { storage[k] = String(v); }, removeItem: k => { delete storage[k]; } },
  fetch: fakeFetch, alert: () => {}, confirm: () => true,
  setTimeout, clearTimeout,
  setInterval: (fn) => { const id = nextTimer++; intervals.set(id, fn); return id; },
  clearInterval: (id) => { if (intervals.delete(id)) cleared.push(id); },
  console, Date, Promise, JSON, Math, Object, Array, String, RegExp, isNaN, encodeURIComponent
});
vm.runInContext(script, context);
const run = code => vm.runInContext(code, context);
let checks = 0;

function cards() {
  return element('refreshRunList').innerHTML.split('<div role="listitem">').slice(1);
}

async function main() {
  // 1. Reload: two runs as cards, newest first, the remembered run selected, names escaped,
  //    and the model-only card with a neutral dataflow dot.
  runs = [
    { id: RUN_NEW, name: '<img src=x>', live: true, dataflowCount: 2, modelCount: 1, modelLabel: 'Sales Dashboard - Contoso DEV',
      status: listStatus({ running: true, result: 'Running', startTime: '2026-11-24T21:01:23.4100000+01:00', endTime: '', dataflowStatus: 'Running (1/2; 0 failed)', datasetStatus: 'Pending' }) },
    { id: RUN_OLD, name: 'Finance', live: false, dataflowCount: 0, modelCount: 1, modelLabel: 'Finance Dashboard - Contoso DEV', status: listStatus() },
    { id: '..\\x', name: 'not a run', live: false, dataflowCount: 0, modelCount: 1, modelLabel: '', status: listStatus() }
  ];
  statuses[RUN_NEW] = { body: fullStatus(['new line 1', 'new line 2'], { running: true, result: 'Running', dataflowStatus: 'Running (1/2; 0 failed)', datasetStatus: 'Pending' }) };
  statuses[RUN_OLD] = { body: fullStatus(['old line']) };
  storage['refresh-selected-run'] = RUN_OLD;
  await run('loadRefreshRuns({ resume: true })');
  const [newCard, oldCard] = cards();
  assert.equal(cards().length, 2, 'only entries with a valid run ID become cards');
  assert.ok(newCard.includes("selectRefreshRun('" + RUN_NEW + "')") && oldCard.includes("selectRefreshRun('" + RUN_OLD + "')"), 'newest first');
  assert.match(oldCard, /aria-pressed="true"/, 'the remembered run is selected');
  assert.match(newCard, /aria-pressed="false"/);
  assert.ok(newCard.includes('&lt;img src=x&gt;') && !newCard.includes('<img'), 'the run name is shown as text');
  assert.match(oldCard, /<span class="dot"[^>]* title="Dataflow \(skipped\)"><\/span><span class="dot done"[^>]* title="Semantic models">/, 'a model-only run keeps the dataflow dot neutral');
  assert.match(newCard, /<span class="dot active"[^>]* title="Dataflows">/);
  assert.match(oldCard, /class="run-card-status done">(?:<span[^>]*>)?Done</);
  assert.match(newCard, /class="run-card-status running">(?:<span[^>]*>)?Running</);
  assert.ok(oldCard.includes('Finance Dashboard - Contoso DEV'), 'the card shows which models run');
  assert.deepEqual(logLines().map(line => line.includes('old line')), [true], 'the remembered run is shown');
  assert.equal(element('statusBadge').textContent, 'Done');
  checks++;

  // 2. A live run starts polling; the status call names the selected run.
  assert.equal(intervals.size, 1, 'polling started because a run is live');
  assert.equal(statusCalls().at(-1), 'GET /api/refresh/status?id=' + RUN_OLD);
  checks++;

  // 3. Selecting another card clears the log and polls that run.
  await run("selectRefreshRun('" + RUN_NEW + "')");
  assert.deepEqual(logLines().map(line => line.replace(/<[^>]+>/g, '')), ['21:01:20new line 1', '21:01:21new line 2'], 'the log shows the new selection only');
  assert.equal(statusCalls().at(-1), 'GET /api/refresh/status?id=' + RUN_NEW);
  assert.equal(storage['refresh-selected-run'], RUN_NEW, 'the selection is remembered');
  assert.match(cards()[0], /aria-pressed="true"/);
  await fireTimer();
  assert.equal(statusCalls().at(-1), 'GET /api/refresh/status?id=' + RUN_NEW, 'the next poll uses the selected ID');
  assert.equal(element('statusBadge').textContent, 'Running');
  checks++;

  // 4. A successful start sends RunName, selects the new run and keeps Start enabled.
  run('refreshSignedIn = true');
  run("semanticModels = [{ id: 1, workspaceId: '" + WS + "', datasetId: '" + MY + "', name: 'Finance Dashboard', workspaceName: 'Contoso DEV' }]");
  element('profileName').value = 'Finance nightly';
  startReply = { code: 200, body: { ok: true, id: RUN_STARTED } };
  runs.unshift({ id: RUN_STARTED, name: 'Finance nightly', live: true, dataflowCount: 0, modelCount: 1, modelLabel: 'Finance Dashboard - Contoso DEV',
    status: listStatus({ running: true, result: 'Starting', endTime: '', dataflowStatus: 'Pending', datasetStatus: 'Pending' }) });
  statuses[RUN_STARTED] = { body: fullStatus(['started line'], { running: true, result: 'Running', dataflowStatus: 'Pending', datasetStatus: 'Pending' }) };
  await run('startRefresh()');
  assert.equal(startBody.RunName, 'Finance nightly', 'the card name is sent');
  assert.equal(run('selectedRunId'), RUN_STARTED, 'the new run is selected');
  assert.equal(storage['refresh-selected-run'], RUN_STARTED);
  assert.equal(element('btnStart').disabled, false, 'Start stays enabled after the start');
  assert.match(cards()[0], /aria-pressed="true"/);
  await fireTimer();
  assert.equal(element('btnStart').disabled, false, 'Start stays enabled while runs are live');
  assert.equal(element('statusBadge').textContent, 'Running');
  element('profileName').value = '';
  startReply = { code: 400, body: { ok: false, error: 'stopped by the test' } };
  await run('startRefresh()');
  assert.equal(startBody.RunName, 'Finance Dashboard', 'without a profile name the first model names the run');
  checks++;

  // 5. A refused start shows the server's message and leaves the selected run's view as it was.
  await run('pollStatus()');
  const linesBefore = logLines();
  assert.ok(linesBefore.length > 0 && linesBefore[0].includes('started line'), 'the selected run shows its log before the refused start');
  const conflict = "Not started. Semantic model 'Finance Dashboard' is already in the active run 'Finance nightly' (started 09:00:00). Wait for that run to finish, or remove the shared items from this run.";
  startReply = { code: 409, body: { ok: false, error: conflict } };
  await run('startRefresh()');
  assert.equal(element('refreshStartNote').textContent, conflict);
  assert.equal(element('refreshStartNote').hidden, false, 'the note is visible');
  assert.deepEqual(logLines(), linesBefore, 'the log is unchanged');
  assert.equal(run('selectedRunId'), RUN_STARTED, 'the selection is unchanged');
  assert.equal(element('btnStart').disabled, false);
  await run("selectRefreshRun('" + RUN_STARTED + "')");
  assert.equal(element('refreshStartNote').hidden, true, 'the note clears on the next selection');
  checks++;

  // 6. A status that is being written (503) changes nothing: no "Worker died".
  const badgeBefore = element('statusBadge').textContent;
  const linesBefore503 = logLines();
  statuses[RUN_STARTED] = { code: 503, body: { ok: false, error: 'The run status is being written. Try again.' } };
  await run('pollStatus()');
  assert.equal(element('statusBadge').textContent, badgeBefore, 'the badge is unchanged');
  assert.deepEqual(logLines(), linesBefore503, 'no line is added');
  assert.equal(run('selectedRunDone'), false, 'the run is still polled');
  checks++;

  // 7. A selected run that is gone (pruned) gives way to the newest run.
  delete statuses[RUN_STARTED];
  runs = runs.filter(entry => entry.id !== RUN_STARTED);
  await run('pollStatus()');
  assert.equal(run('selectedRunId'), RUN_NEW, 'the newest run is selected');
  assert.equal(storage['refresh-selected-run'], RUN_NEW);
  checks++;

  // 8. No live run and a final selected run: the timer stops.
  runs = runs.map(entry => Object.assign({}, entry, { live: false, status: listStatus() }));
  statuses[RUN_NEW] = { body: fullStatus(['new line 1', 'new line 2', 'done']) };
  const timersCleared = cleared.length;
  await fireTimer();
  assert.equal(element('statusBadge').textContent, 'Done');
  assert.equal(run('selectedRunDone'), true);
  assert.equal(intervals.size, 0, 'the timer is cleared');
  assert.equal(cleared.length, timersCleared + 1);
  checks++;

  // 10. Polling redraws the cards, but a card that has keyboard focus keeps it.
  const list = element('refreshRunList');
  let refocused = null;
  list.querySelector = selector => ({ focus() { refocused = selector; } });
  context.document.activeElement = { classList: { contains: name => name === 'run-card' }, getAttribute: name => (name === 'data-run-id' ? RUN_OLD : null) };
  runs = runs.map(entry => Object.assign({}, entry, { status: listStatus({ result: entry.id === RUN_OLD ? 'Failed' : 'Succeeded' }) }));
  await run('pollRefreshRuns()');
  assert.equal(refocused, '[data-run-id="' + RUN_OLD + '"]', 'the focused card is focused again after a redraw');
  context.document.activeElement = null;
  checks++;

  // 9. A server that answers 404 for every listed run does not make the page loop: the
  //    selection is dropped after one attempt at the newest run.
  for (const id of Object.keys(statuses)) delete statuses[id];
  run('selectedRunDone = false');
  let timer = null;
  const timeout = new Promise((resolve, reject) => { timer = setTimeout(() => reject(new Error('the page loops on 404 replies')), 3000); });
  await Promise.race([run('pollStatus()'), timeout]);
  clearTimeout(timer);
  assert.equal(run('selectedRunId'), null, 'the selection is dropped');
  assert.equal(storage['refresh-selected-run'], undefined);
  checks++;

  // 11. A start whose worker process fails leaves a failed run: its card appears at once.
  const RUN_FAILED = '20261125-100000-0f0f0f0f';
  startReply = { code: 200, body: { ok: false, error: 'Failed to start worker process' } };
  runs.unshift({ id: RUN_FAILED, name: 'Finance nightly', live: false, dataflowCount: 0, modelCount: 1, modelLabel: MY,
    status: listStatus({ result: 'Failed', error: 'Failed to start worker process' }) });
  await run('startRefresh()');
  assert.equal(element('refreshStartNote').textContent, 'Failed to start worker process');
  assert.ok(cards()[0].includes("selectRefreshRun('" + RUN_FAILED + "')"), 'the failed run is listed without a reload');
  checks++;

  // 12. Selecting another run resets the badge, model rows and email warning, also when the
  //     first status request for it is refused.
  statuses[RUN_OLD] = { body: fullStatus(['old line'], { emailWarning: 'The email was not sent.' }) };
  await run("selectRefreshRun('" + RUN_OLD + "')");
  assert.equal(element('emailWarning').textContent, 'The email was not sent.');
  assert.notEqual(element('semanticStatusList').innerHTML, '');
  assert.equal(element('statusBadge').textContent, 'Done - email warning');
  statuses[RUN_NEW] = { code: 503, body: { ok: false, error: 'The run status is being written. Try again.' } };
  await run("selectRefreshRun('" + RUN_NEW + "')");
  assert.equal(element('statusBadge').textContent, 'Loading...', 'the previous run\'s badge is cleared');
  assert.equal(element('emailWarning').textContent, '', 'the previous run\'s email warning is cleared');
  assert.equal(element('semanticStatusList').innerHTML, '', 'the previous run\'s model rows are cleared');
  assert.deepEqual(logLines(), []);
  checks++;

  // 13. A run whose model status could not be confirmed (Unknown) is shown as
  //     "Status unverified" in amber, not as Failed, even though it carries an error text.
  const RUN_UNVERIFIED = '20261126-111808-5e5e5e5e';
  const unverifiedError = 'Semantic model \'Finance Dashboard\': Status unreadable after 20 consecutive attempts';
  runs.unshift({ id: RUN_UNVERIFIED, name: 'Finance hourly', live: false, dataflowCount: 0, modelCount: 1, modelLabel: MY,
    status: listStatus({ result: 'Unverified', datasetStatus: 'Unverified', error: unverifiedError }) });
  await run('pollRefreshRuns()');
  const unverifiedCard = cards().find(card => card.includes("selectRefreshRun('" + RUN_UNVERIFIED + "')"));
  assert.match(unverifiedCard, /class="run-card-status unverified">(?:<span[^>]*>)?Status unverified</);
  assert.match(unverifiedCard, /class="dot unverified"[^>]* title="Semantic models"/);
  statuses[RUN_UNVERIFIED] = { body: fullStatus([], { result: 'Unverified', datasetStatus: 'Unverified', error: unverifiedError,
    semanticModelDetails: [{ id: MY, workspaceId: WS, name: 'Finance Dashboard', workspaceName: 'Contoso DEV', status: 'Unknown', error: 'Status unreadable' }] }) };
  await run("selectRefreshRun('" + RUN_UNVERIFIED + "')");
  assert.equal(element('statusBadge').textContent, 'Status unverified');
  assert.equal(element('statusBadge').className, 'status-badge unverified');
  assert.match(element('semanticStatusList').innerHTML, /dot unverified[\s\S]*Contoso DEV: Status unverified - Status unreadable/);
  checks++;

  console.log('Refresh runs UI tests OK (' + checks + ' checks)');
}

main().catch(error => { console.error(error); process.exit(1); });
