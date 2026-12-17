// SpaceLaunch Bridge: MV3 service worker. Connects to the SpaceLaunch app through Native
// Messaging (host "online.davidlam.spacelaunch.bridge", which relays to the app's local socket)
// and runs the app's requests: tabs, navigation, and page commands (read / click / type /
// scroll / media) through content.js, with chrome.debugger (CDP) for trusted input when a page
// ignores synthetic events or blocks autoplay.
'use strict';

const HOST_NAME = 'online.davidlam.spacelaunch.bridge';
const EXT_VERSION = (typeof chrome !== 'undefined' && chrome.runtime && chrome.runtime.getManifest)
  ? chrome.runtime.getManifest().version : 'test';

let port = null;
let retryMs = 1000;
let retryTimer = null;
let appConnected = false;
let lastError = '';

// ---------- native port ----------
function connect() {
  if (port) return;
  clearTimeout(retryTimer);
  retryTimer = null;
  let p;
  try {
    p = chrome.runtime.connectNative(HOST_NAME);
  } catch (e) {
    lastError = String(e && e.message || e);
    scheduleReconnect();
    return;
  }
  port = p;
  p.onMessage.addListener(msg => { onHostMessage(msg).catch(e => console.warn('SpaceLaunch bridge', e)); });
  p.onDisconnect.addListener(() => {
    lastError = (chrome.runtime.lastError && chrome.runtime.lastError.message) || 'disconnected';
    if (port === p) port = null;
    appConnected = false;
    setBadge();
    scheduleReconnect();
  });
  retryMs = 1000;
  sendHello();
}

function scheduleReconnect() {
  if (retryTimer) return;
  retryTimer = setTimeout(() => { retryTimer = null; connect(); }, retryMs);
  retryMs = Math.min(retryMs * 2, 30000);
}

function post(msg) {
  if (!port) return false;
  try { port.postMessage(msg); return true; } catch (e) { lastError = String(e); return false; }
}

async function sendHello() {
  let focused = false;
  try {
    const w = await chrome.windows.getLastFocused();
    focused = !!(w && w.focused);
  } catch (_) {}
  post({ type: 'hello', ext_version: EXT_VERSION, user_agent: (typeof navigator !== 'undefined' ? navigator.userAgent : ''), focused });
}

function setBadge() {
  try {
    chrome.action.setBadgeText({ text: appConnected ? '' : '!' });
    chrome.action.setBadgeBackgroundColor({ color: '#d33' });
    chrome.action.setTitle({ title: appConnected ? 'SpaceLaunch Bridge: connected' : 'SpaceLaunch Bridge: SpaceLaunch app not connected (' + lastError + ')' });
  } catch (_) {}
}

async function onHostMessage(msg) {
  if (!msg || typeof msg !== 'object') return;
  if (msg.type === 'host_status') {
    appConnected = !!msg.app_connected;
    setBadge();
    if (appConnected) await sendHello();
    return;
  }
  if (msg.type === 'request') {
    const reply = await handleRequest(msg.cmd, msg.args || {});
    post(Object.assign({ type: 'response', id: msg.id }, reply));
  }
}

// ---------- request dispatch ----------
async function handleRequest(cmd, args) {
  try {
    switch (cmd) {
      case 'ping': return { ok: true, result: { text: 'pong', ext_version: EXT_VERSION } };
      case 'tabs': return { ok: true, result: await listTabs(args) };
      case 'activate': return { ok: true, result: await activateTab(args) };
      case 'navigate': return { ok: true, result: await navigate(args) };
      case 'read': case 'click': case 'type': case 'scroll': case 'media':
        return await pageCommand(cmd, args);
      default: return { ok: false, error: 'Unknown command ' + cmd };
    }
  } catch (e) {
    return { ok: false, error: friendlyError(e) };
  }
}

function friendlyError(e) {
  const m = String(e && e.message || e);
  if (/Cannot access|cannot be scripted|chrome:\/\/|extensions gallery|Cannot attach/i.test(m)) {
    return 'Chrome does not let extensions into this page (' + m + '). Use screen control for it.';
  }
  if (/No tab with id/i.test(m)) return m + '. Call tab_list for current ids.';
  return m;
}

async function resolveTab(args) {
  if (args.tab_id != null) return await chrome.tabs.get(Number(args.tab_id));
  let tabs = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
  if (!tabs.length) tabs = await chrome.tabs.query({ active: true });
  if (!tabs.length) throw new Error('No open tab');
  return tabs[0];
}

function scriptable(url) {
  return /^(https?|file):/i.test(url || '');
}

// ---------- tabs ----------
async function listTabs(args) {
  const [tabs, wins] = await Promise.all([chrome.tabs.query({}), chrome.windows.getAll({})]);
  const focusedWin = wins.find(w => w.focused);
  const q = args.query ? String(args.query).toLowerCase() : '';
  const rows = [];
  const list = [];
  for (const t of tabs) {
    if (q && !((t.title || '').toLowerCase().includes(q) || (t.url || '').toLowerCase().includes(q))) continue;
    const flags = [];
    if (t.active) flags.push('active');
    if (focusedWin && t.windowId === focusedWin.id && t.active) flags.push('frontmost');
    if (t.audible) flags.push('playing audio');
    if (t.mutedInfo && t.mutedInfo.muted) flags.push('muted');
    if (t.pinned) flags.push('pinned');
    if (t.discarded) flags.push('asleep');
    rows.push(`tab ${t.id} (window ${t.windowId}${flags.length ? ', ' + flags.join(', ') : ''}): "${(t.title || '').slice(0, 120)}" ${(t.url || '').slice(0, 160)}`);
    list.push({ id: t.id, window_id: t.windowId, title: t.title, url: t.url, active: !!t.active, audible: !!t.audible });
  }
  const text = rows.length ? rows.join('\n') : (q ? 'No tab matches "' + args.query + '".' : 'No tabs.');
  return { text, tabs: list };
}

async function activateTab(args) {
  if (args.tab_id == null) throw new Error('tab_id is required');
  const tab = await chrome.tabs.update(Number(args.tab_id), { active: true });
  await chrome.windows.update(tab.windowId, { focused: true, drawAttention: false });
  const w = await chrome.windows.get(tab.windowId);
  return { text: `Tab ${tab.id} "${tab.title}" is now the active tab and its window is ${w.focused ? 'focused' : 'raised (Chrome may still be behind another app)'}.`, window_focused: !!w.focused, tab_id: tab.id, window_id: tab.windowId };
}

function waitForLoad(tabId, timeoutMs) {
  return new Promise(resolve => {
    let done = false;
    const finish = (why) => {
      if (done) return;
      done = true;
      chrome.tabs.onUpdated.removeListener(listener);
      clearTimeout(timer);
      resolve(why);
    };
    const listener = (id, info) => { if (id === tabId && info.status === 'complete') finish('complete'); };
    chrome.tabs.onUpdated.addListener(listener);
    const timer = setTimeout(() => finish('timeout'), timeoutMs);
    chrome.tabs.get(tabId).then(t => {
      // Already loaded and not navigating (e.g. same-document navigation).
      if (t && t.status === 'complete' && !t.pendingUrl) setTimeout(() => finish('complete'), 400);
    }).catch(() => finish('gone'));
  });
}

function normalizeUrl(u) {
  u = String(u || '').trim();
  if (!u) throw new Error('url is required');
  if (/^[a-z][a-z0-9+.-]*:/i.test(u)) return u;
  if (/^[^\s/]+\.[^\s]+/.test(u) || /^localhost(:\d+)?/.test(u)) return 'https://' + u;
  return 'https://www.google.com/search?q=' + encodeURIComponent(u);
}

async function navigate(args) {
  const raw = String(args.url || '').trim().toLowerCase();
  let tab;
  if (args.new_tab) {
    tab = await chrome.tabs.create({ url: normalizeUrl(args.url), active: true });
  } else {
    tab = await resolveTab(args);
    if (raw === 'back') await chrome.tabs.goBack(tab.id);
    else if (raw === 'forward') await chrome.tabs.goForward(tab.id);
    else if (raw === 'reload') await chrome.tabs.reload(tab.id);
    else tab = await chrome.tabs.update(tab.id, { url: normalizeUrl(args.url), active: true });
  }
  // Give the navigation a moment to start before waiting for "complete".
  await new Promise(r => setTimeout(r, 150));
  const why = await waitForLoad(tab.id, Number(args.timeout_ms) || 15000);
  const t = await chrome.tabs.get(tab.id).catch(() => tab);
  return { text: `Tab ${t.id} ${why === 'complete' ? 'loaded' : 'is still loading'}: "${t.title || ''}" ${t.url || t.pendingUrl || ''}`, tab_id: t.id, url: t.url, title: t.title };
}

// ---------- page commands via content.js ----------
async function inject(tabId) {
  await chrome.scripting.executeScript({ target: { tabId }, files: ['content.js'] });
}

async function runInPage(tabId, cmd, args) {
  const res = await chrome.scripting.executeScript({
    target: { tabId },
    func: (c, a) => globalThis.__spacelaunch.handle(c, a),
    args: [cmd, args],
  });
  const r = res && res[0];
  if (!r) throw new Error('The page did not answer');
  if (r.error) throw new Error(r.error.message || String(r.error));
  return r.result;
}

async function pageCommand(cmd, args) {
  const tab = await resolveTab(args);
  if (!scriptable(tab.url || tab.pendingUrl)) {
    return { ok: false, error: `Tab ${tab.id} shows ${tab.url || 'a special page'}, which extensions can't read or control. Use screen control there.` };
  }
  await inject(tab.id);
  const urlBefore = tab.url;
  let r;
  try {
    r = await runInPage(tab.id, cmd, args);
  } catch (e) {
    // A click that navigates destroys the page context mid-call.
    if (cmd === 'click') {
      await waitForLoad(tab.id, 8000);
      const t = await chrome.tabs.get(tab.id);
      if (t.url !== urlBefore) return { ok: true, result: { text: `Clicked; the tab navigated to "${t.title}" ${t.url}.` } };
    }
    throw e;
  }
  if (!r) return { ok: false, error: 'No result from the page' };
  if (r.ok && r.needTrusted) return await trustedInput(tab, cmd, args, r);
  if (r.ok && r.needGesture) return await gesturePlay(tab, r);
  if (!r.ok) return { ok: false, error: r.error || 'failed' };
  const result = { text: r.text, tab_id: tab.id, url: tab.url, title: tab.title };
  if (cmd === 'read') { result.truncated = !!r.truncated; }
  return { ok: true, result };
}

// ---------- CDP (chrome.debugger) for trusted input ----------
async function withDebugger(tabId, fn) {
  const target = { tabId };
  let attached = false;
  try {
    await chrome.debugger.attach(target, '1.3');
    attached = true;
  } catch (e) {
    if (!/already attached/i.test(String(e && e.message || e))) throw e;
  }
  try {
    return await fn((method, params) => chrome.debugger.sendCommand(target, method, params || {}));
  } finally {
    if (attached) { try { await chrome.debugger.detach(target); } catch (_) {} }
  }
}

async function trustedInput(tab, cmd, args, r) {
  await withDebugger(tab.id, async send => {
    const x = r.x, y = r.y;
    await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y });
    await send('Input.dispatchMouseEvent', { type: 'mousePressed', x, y, button: 'left', buttons: 1, clickCount: 1 });
    await send('Input.dispatchMouseEvent', { type: 'mouseReleased', x, y, button: 'left', buttons: 0, clickCount: 1 });
    if (cmd === 'type') {
      if (r.clear) {
        await send('Input.dispatchKeyEvent', { type: 'rawKeyDown', key: 'a', code: 'KeyA', windowsVirtualKeyCode: 65, modifiers: 4, commands: ['selectAll'] });
        await send('Input.dispatchKeyEvent', { type: 'keyUp', key: 'a', code: 'KeyA', windowsVirtualKeyCode: 65, modifiers: 4 });
      }
      await send('Input.insertText', { text: String(args.text || '') });
      if (args.submit) {
        await send('Input.dispatchKeyEvent', { type: 'rawKeyDown', key: 'Enter', code: 'Enter', windowsVirtualKeyCode: 13, text: '\r' });
        await send('Input.dispatchKeyEvent', { type: 'char', key: 'Enter', text: '\r' });
        await send('Input.dispatchKeyEvent', { type: 'keyUp', key: 'Enter', code: 'Enter', windowsVirtualKeyCode: 13 });
      }
    }
  });
  let after = '';
  try {
    await inject(tab.id);
    const s = await runInPage(tab.id, 'after_trusted', { wait_ms: 350 });
    after = s && s.text ? ' Now: ' + s.text + '.' : '';
  } catch (_) {
    const t = await chrome.tabs.get(tab.id).catch(() => null);
    if (t) after = ` Now: "${t.title}" ${t.url}.`;
  }
  const verb = cmd === 'type' ? `Typed ${String(args.text || '').length} chars (trusted input) into` : 'Clicked (trusted input)';
  const blocked = r.blocked ? ` Warning: ${r.blocked} was on top of it, so the click may have hit that instead.` : '';
  return { ok: true, result: { text: `${verb} ${r.label}.${after}${blocked}`, tab_id: tab.id } };
}

async function gesturePlay(tab, r) {
  await withDebugger(tab.id, async send => {
    const res = await send('Runtime.evaluate', {
      expression: "(async () => { const m = document.querySelector('[data-spacelaunch-media]'); if (!m) return 'gone'; m.removeAttribute('data-spacelaunch-media'); await m.play(); return 'ok'; })()",
      userGesture: true,
      awaitPromise: true,
      returnByValue: true,
    });
    if (res && res.exceptionDetails) throw new Error('play() was refused: ' + (res.exceptionDetails.exception && res.exceptionDetails.exception.description || res.exceptionDetails.text));
  });
  await new Promise(res => setTimeout(res, 250));
  const s = await runInPage(tab.id, 'media_state', {}).catch(() => null);
  return { ok: true, result: { text: (s && s.text) || ('Started playback: ' + r.label), tab_id: tab.id } };
}

// ---------- focus events so the app knows which Chrome profile is in front ----------
function wireEvents() {
  chrome.windows.onFocusChanged.addListener(winId => {
    post({ type: 'event', event: 'focus', focused: winId !== chrome.windows.WINDOW_ID_NONE });
  });
  chrome.runtime.onStartup.addListener(connect);
  chrome.runtime.onInstalled.addListener(connect);
  // Alarms wake a suspended service worker; reconnect if the host went away.
  chrome.alarms.create('spacelaunch-keepalive', { periodInMinutes: 1 });
  chrome.alarms.onAlarm.addListener(a => { if (a.name === 'spacelaunch-keepalive' && !port) connect(); });
  chrome.action.onClicked.addListener(() => { if (!port) connect(); else post({ type: 'event', event: 'ping' }); setBadge(); });
}

if (typeof module !== 'undefined' && module.exports) {
  // Node test harness (ChromeBridge/test): expose internals, don't auto-start.
  module.exports = { handleRequest, onHostMessage, connect, normalizeUrl, friendlyError, _state: () => ({ port, appConnected, lastError }) };
} else {
  wireEvents();
  connect();
}
