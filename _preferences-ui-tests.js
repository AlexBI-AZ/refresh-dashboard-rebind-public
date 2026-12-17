// Run with node _preferences-ui-tests.js.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const page = fs.readFileSync('index.html', 'utf8');
const script = page.match(/<script>([\s\S]*?)<\/script>/)[1].replace(/\binit\(\);\s*$/, '');

function node(textContent = '', attributes = {}) {
  return {
    textContent, value: '', isConnected: true, childElementCount: 0,
    hasAttribute: key => Object.hasOwn(attributes, key),
    getAttribute: key => attributes[key] ?? null,
    setAttribute: (key, value) => { attributes[key] = value; }
  };
}

function openPage(storage) {
  const label = node('Profile name', { 'data-ru': 'Имя профиля' });
  const input = node('', { placeholder: 'Search workspaces', 'data-ru-placeholder': 'Поиск рабочих областей' });
  const activeTitle = node('Select or create a profile', { 'data-ru': 'Выберите или создайте профиль' });
  const nodes = { themePreference: node(), languagePreference: node(), pageTitle: activeTitle, statusBadge: node('Idle') };
  const document = {
    documentElement: { dataset: {}, lang: 'en' },
    getElementById: id => nodes[id],
    querySelectorAll: selector => {
      if (selector === '[data-ru], [data-ru-html]') return [label, activeTitle];
      if (selector === '[data-ru-placeholder]') return [input];
      return [];
    }
  };
  const context = vm.createContext({ window: { location: { origin: 'http://localhost' } }, document, localStorage: storage });
  const run = code => vm.runInContext(code, context);
  run(script);
  run('initializePreferences()');
  return { run, document, nodes, label, input };
}

const saved = new Map([
  ['dashboard-theme', 'invalid-theme'],
  ['dashboard-language', 'invalid-language']
]);
const storage = { getItem: key => saved.get(key), setItem: (key, value) => saved.set(key, value) };
const first = openPage(storage);
assert.equal(first.document.documentElement.dataset.theme, 'light');
assert.equal(first.document.documentElement.lang, 'en');
first.input.value = 'Unsaved workspace';
first.run("setUiText(document.getElementById('pageTitle'), '{0}', 'Running')");
first.run("setStatus('Running', 'running'); setTheme('dark'); setLanguage('ru')");
assert.equal(first.document.documentElement.dataset.theme, 'dark');
assert.equal(first.document.documentElement.lang, 'ru');
assert.equal(first.label.textContent, 'Имя профиля');
assert.equal(first.input.getAttribute('placeholder'), 'Поиск рабочих областей');
assert.equal(first.input.value, 'Unsaved workspace');
assert.equal(first.nodes.pageTitle.textContent, 'Running');
assert.equal(first.nodes.statusBadge.textContent, 'Выполняется');
assert.equal(first.nodes.statusBadge.className, 'status-badge running');

const reopened = openPage(storage);
assert.equal(reopened.nodes.themePreference.value, 'dark');
assert.equal(reopened.nodes.languagePreference.value, 'ru');
assert.equal(reopened.nodes.pageTitle.textContent, 'Выберите или создайте профиль');
reopened.run("setLanguage('en')");
assert.equal(reopened.nodes.pageTitle.textContent, 'Select or create a profile');
assert.equal(reopened.nodes.themePreference.value, 'dark');
assert.match(reopened.run("uiMessage('Show {0} in A and B', '<img src=x>')"), /Show &lt;img src=x&gt; in A and B/);

const unavailable = () => { throw new Error('Storage disabled'); };
const blocked = openPage({ getItem: unavailable, setItem: unavailable });
blocked.run("setTheme('dark'); setLanguage('ru')");
assert.equal(blocked.document.documentElement.dataset.theme, 'dark');
assert.equal(blocked.document.documentElement.lang, 'ru');

console.log('Preferences UI tests OK');
