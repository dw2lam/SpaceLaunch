// Unit tests for extension/background.js with mocked chrome.* APIs.
// Run: node ChromeBridge/test/background.test.js   (prints PASS/FAIL lines, exit 1 on failure)
'use strict';
const path = require('path');

const calls = [];
function rec(name, ...a) { calls.push([name, ...a]); }

let tabs = [
  { id: 11, windowId: 1, active: true, title: 'YouTube - Song', url: 'https://www.youtube.com/watch?v=x', audible: true, status: 'complete' },
  { id: 12, windowId: 1, active: false, title: 'Inbox', url: 'https://mail.google.com/', status: 'complete' },
  { id: 13, windowId: 2, active: true, title: 'Settings', url: 'chrome://settings/', status: 'complete' },
];
let pageResult = { ok: true, text: 'Title: T\nURL: u\n\n- button "Play" [ref=e1]' };
const updatedListeners = [];
const posted = [];

global.chrome = {
  runtime: {
    getManifest: () => ({ version: '9.9.9' }),
    connectNative: (name) => {
      rec('connectNative', name);
      return {
        onMessage: { addListener: () => {} },
        onDisconnect: { addListener: () => {} },
        postMessage: (m) => posted.push(m),
      };
    },
    lastError: null,
    onStartup: { addListener: () => {} },
    onInstalled: { addListener: () => {} },
  },
  tabs: {
    query: async (q) => {
      if (q.active) return tabs.filter(t => t.active && t.windowId === 1);
      return tabs;
    },
    get: async (id) => { const t = tabs.find(t => t.id === id); if (!t) throw new Error('No tab with id: ' + id); return t; },
    update: async (id, props) => { rec('tabs.update', id, props); const t = tabs.find(t => t.id === id); Object.assign(t, props.url ? { url: props.url } : {}, props.active ? { active: true } : {}); setTimeout(() => updatedListeners.forEach(l => l(id, { status: 'complete' })), 20); return t; },
    create: async (props) => { rec('tabs.create', props); const t = { id: 99, windowId: 1, active: true, title: 'New', url: props.url, status: 'loading' }; tabs.push(t); setTimeout(() => { t.status = 'complete'; updatedListeners.forEach(l => l(99, { status: 'complete' })); }, 20); return t; },
    goBack: async (id) => rec('goBack', id),
    goForward: async (id) => rec('goForward', id),
    reload: async (id) => rec('reload', id),
    onUpdated: { addListener: (l) => updatedListeners.push(l), removeListener: (l) => { const i = updatedListeners.indexOf(l); if (i >= 0) updatedListeners.splice(i, 1); } },
  },
  windows: {
    getAll: async () => [{ id: 1, focused: true }, { id: 2, focused: false }],
    get: async (id) => ({ id, focused: id === 1 }),
    getLastFocused: async () => ({ id: 1, focused: true }),
    update: async (id, p) => rec('windows.update', id, p),
    WINDOW_ID_NONE: -1,
  },
  scripting: {
    executeScript: async (opts) => {
      if (opts.files) { rec('inject', opts.target.tabId); return [{ result: undefined }]; }
      rec('exec', opts.target.tabId, opts.args[0], opts.args[1]);
      const cmd = opts.args[0];
      if (cmd === 'media_state' || cmd === 'after_trusted') return [{ result: { ok: true, text: cmd + ' ok' } }];
      return [{ result: typeof pageResult === 'function' ? pageResult(cmd, opts.args[1]) : pageResult }];
    },
  },
  debugger: {
    attach: async (t, v) => rec('dbg.attach', t.tabId, v),
    detach: async (t) => rec('dbg.detach', t.tabId),
    sendCommand: async (t, method, params) => { rec('dbg.send', method, params); return {}; },
  },
  action: { setBadgeText() {}, setBadgeBackgroundColor() {}, setTitle() {}, onClicked: { addListener() {} } },
  alarms: { create() {}, onAlarm: { addListener() {} } },
};

const bg = require(path.join(__dirname, '..', 'extension', 'background.js'));

let failed = 0;
function check(name, cond, detail) {
  console.log((cond ? 'PASS ' : 'FAIL ') + name + (cond ? '' : ' :: ' + JSON.stringify(detail)));
  if (!cond) failed++;
}

(async () => {
  // tabs
  let r = await bg.handleRequest('tabs', {});
  check('tabs lists all tabs with ids and flags', r.ok && r.result.tabs.length === 3 && /tab 11 \(window 1, active, frontmost, playing audio\)/.test(r.result.text), r);
  r = await bg.handleRequest('tabs', { query: 'inbox' });
  check('tabs query filters', r.ok && r.result.tabs.length === 1 && r.result.tabs[0].id === 12, r);

  // activate
  calls.length = 0;
  r = await bg.handleRequest('activate', { tab_id: 12 });
  check('activate updates tab + focuses window', r.ok && calls.some(c => c[0] === 'tabs.update' && c[1] === 12 && c[2].active) && calls.some(c => c[0] === 'windows.update' && c[2].focused), calls);
  r = await bg.handleRequest('activate', {});
  check('activate without tab_id errors', !r.ok && /tab_id/.test(r.error), r);

  // read via content script
  calls.length = 0;
  tabs[1].active = false;
  r = await bg.handleRequest('read', { filter: 'all' });
  check('read injects content.js then runs read in the active tab', r.ok && calls[0][0] === 'inject' && calls[0][1] === 11 && calls[1][0] === 'exec' && calls[1][2] === 'read', calls);
  check('read returns page text + tab id', r.ok && /button "Play"/.test(r.result.text) && r.result.tab_id === 11, r);

  // chrome:// pages are refused with a fallback hint
  r = await bg.handleRequest('read', { tab_id: 13 });
  check('chrome:// page refused with screen-control hint', !r.ok && /screen control/i.test(r.error), r);

  // unknown tab id
  r = await bg.handleRequest('read', { tab_id: 777 });
  check('unknown tab id error mentions tab_list', !r.ok && /tab_list/.test(r.error), r);

  // page error passes through
  pageResult = { ok: false, error: 'ref e9 no longer exists' };
  r = await bg.handleRequest('click', { ref: 'e9' });
  check('page error is returned as error', !r.ok && /e9/.test(r.error), r);

  // trusted click through CDP
  calls.length = 0;
  pageResult = { ok: true, needTrusted: true, x: 100, y: 200, label: 'button "Play" [e1]' };
  r = await bg.handleRequest('click', { ref: 'e1', trusted: true });
  const sends = calls.filter(c => c[0] === 'dbg.send').map(c => c[2].type);
  check('trusted click attaches debugger and sends move/press/release', r.ok && calls.some(c => c[0] === 'dbg.attach') && sends.join(',') === 'mouseMoved,mousePressed,mouseReleased' && calls.some(c => c[0] === 'dbg.detach'), calls);
  check('trusted click result names the element', r.ok && /Clicked \(trusted input\) button "Play"/.test(r.result.text), r);

  // trusted type uses insertText
  calls.length = 0;
  pageResult = { ok: true, needTrusted: true, x: 5, y: 6, label: 'textbox "Search" [e2]', clear: true };
  r = await bg.handleRequest('type', { ref: 'e2', text: 'hello', trusted: true, submit: true });
  const methods = calls.filter(c => c[0] === 'dbg.send').map(c => c[1]);
  check('trusted type sends insertText + Enter', r.ok && methods.includes('Input.insertText') && calls.some(c => c[0] === 'dbg.send' && c[2].key === 'Enter'), methods);

  // autoplay-blocked play retries with a user gesture
  calls.length = 0;
  pageResult = { ok: true, needGesture: true, label: 'Video [e3] is paused' };
  r = await bg.handleRequest('media', { action: 'play' });
  const ev = calls.find(c => c[0] === 'dbg.send' && c[1] === 'Runtime.evaluate');
  check('blocked play retried via Runtime.evaluate userGesture', r.ok && ev && ev[2].userGesture === true && ev[2].awaitPromise === true, calls);

  // navigate
  calls.length = 0;
  r = await bg.handleRequest('navigate', { url: 'example.com' });
  check('navigate normalizes and loads in the active tab', r.ok && calls.some(c => c[0] === 'tabs.update' && c[2].url === 'https://example.com') && /loaded/.test(r.result.text), r);
  r = await bg.handleRequest('navigate', { url: 'back' });
  check('navigate back', r.ok && calls.some(c => c[0] === 'goBack'), calls);
  r = await bg.handleRequest('navigate', { url: 'https://a.b/', new_tab: true });
  check('navigate new_tab creates a tab', r.ok && r.result.tab_id === 99, r);
  check('normalizeUrl: words become a search', bg.normalizeUrl('cheap flights') === 'https://www.google.com/search?q=cheap%20flights');
  check('normalizeUrl: scheme kept', bg.normalizeUrl('http://x.y/z') === 'http://x.y/z');

  // unknown command
  r = await bg.handleRequest('bogus', {});
  check('unknown command errors', !r.ok && /Unknown command/.test(r.error), r);

  // host messages: request → response with same id; host_status → hello
  bg.connect();
  await new Promise(r => setTimeout(r, 20));
  posted.length = 0;
  pageResult = { ok: true, text: 'scrolled' };
  await bg.onHostMessage({ type: 'request', id: 'abc', cmd: 'scroll', args: { pixels: 300 } });
  check('request from host is answered with matching id', posted.length === 1 && posted[0].type === 'response' && posted[0].id === 'abc' && posted[0].ok === true && posted[0].result.text === 'scrolled', posted);
  posted.length = 0;
  await bg.onHostMessage({ type: 'host_status', app_connected: true });
  check('host_status connected → hello sent', posted.some(m => m.type === 'hello' && m.ext_version === '9.9.9' && m.focused === true), posted);
  check('state reports app connected', bg._state().appConnected === true);
  check('connectNative uses the host name', calls.some(c => c[0] === 'connectNative' && c[1] === 'online.davidlam.spacelaunch.bridge'));

  console.log(failed ? `${failed} FAILED` : 'ALL PASS');
  process.exit(failed ? 1 : 0);
})().catch(e => { console.log('FAIL harness crashed: ' + (e && e.stack || e)); process.exit(1); });
