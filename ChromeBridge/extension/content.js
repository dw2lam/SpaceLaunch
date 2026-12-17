// SpaceLaunch page agent. Injected into the page's isolated world by background.js
// (chrome.scripting.executeScript, files: ['content.js']) and then driven through
// globalThis.__spacelaunch.handle(cmd, args). Injection is idempotent: globals persist in the
// isolated world for the life of the document, so element refs (e1, e2, …) stay stable across
// page_read calls until the page navigates.
(() => {
  'use strict';
  const VERSION = 3;
  if (globalThis.__spacelaunch && globalThis.__spacelaunch.version === VERSION) return;

  const S = {
    version: VERSION,
    refs: new Map(),      // "e12" -> WeakRef<Element>
    ids: new WeakMap(),   // Element -> "e12"
    next: 1,
    auto: null,           // continuous scroll state
  };

  // ---------- refs ----------
  function refFor(el) {
    let r = S.ids.get(el);
    if (!r) {
      r = 'e' + S.next++;
      S.ids.set(el, r);
      S.refs.set(r, new WeakRef(el));
    }
    return r;
  }
  function byRef(ref) {
    if (!ref) return null;
    const w = S.refs.get(String(ref).replace(/^\[?ref=|\]$/g, ''));
    const el = w && w.deref();
    return el && el.isConnected ? el : null;
  }
  function pruneRefs() {
    for (const [k, w] of S.refs) { const el = w.deref(); if (!el || !el.isConnected) S.refs.delete(k); }
  }
  function goneError(ref) {
    return { ok: false, error: `ref ${ref} no longer exists on the page (it changed or navigated). Call page_read again.` };
  }

  // ---------- roles and names ----------
  const SKIP_TAGS = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'HEAD', 'META', 'LINK', 'BASE']);
  const BLOCK_TAGS = new Set(['P', 'DIV', 'SECTION', 'ARTICLE', 'LI', 'TR', 'TD', 'TH', 'BR', 'UL', 'OL',
    'TABLE', 'HEADER', 'FOOTER', 'NAV', 'MAIN', 'ASIDE', 'FORM', 'FIGURE', 'FIGCAPTION', 'BLOCKQUOTE',
    'PRE', 'DD', 'DT', 'DL', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6', 'HR', 'FIELDSET', 'LEGEND', 'DETAILS', 'SUMMARY']);
  const INTERACTIVE = new Set(['link', 'button', 'textbox', 'searchbox', 'checkbox', 'radio', 'combobox',
    'listbox', 'slider', 'spinbutton', 'switch', 'tab', 'menuitem', 'menuitemcheckbox', 'menuitemradio',
    'option', 'treeitem', 'video', 'audio']);
  const STRUCTURAL = new Set(['heading', 'img', 'navigation', 'main', 'banner', 'contentinfo',
    'complementary', 'form', 'dialog', 'alertdialog', 'list', 'listitem', 'table', 'row', 'cell',
    'columnheader', 'rowheader', 'region', 'article', 'search', 'tablist', 'tabpanel', 'menu', 'menubar',
    'toolbar', 'group', 'radiogroup', 'tree', 'grid', 'gridcell', 'alert', 'status', 'figure', 'iframe']);
  // Roles whose accessible name is their content: no need to descend for text.
  const NAME_FROM_CONTENT = new Set(['link', 'button', 'heading', 'tab', 'menuitem', 'menuitemcheckbox',
    'menuitemradio', 'option', 'treeitem', 'switch', 'checkbox', 'radio', 'cell', 'columnheader', 'rowheader', 'gridcell']);
  const TEXT_INPUT_TYPES = new Set(['text', 'email', 'url', 'tel', 'password', 'number', 'search', 'date',
    'datetime-local', 'month', 'time', 'week', '']);

  function roleOf(el) {
    const explicit = (el.getAttribute('role') || '').trim().split(/\s+/)[0];
    if (explicit && explicit !== 'presentation' && explicit !== 'none' && explicit !== 'generic') return explicit;
    const tag = el.tagName;
    switch (tag) {
      case 'A': case 'AREA': return el.hasAttribute('href') ? 'link' : null;
      case 'BUTTON': case 'SUMMARY': return 'button';
      case 'INPUT': {
        const t = (el.getAttribute('type') || 'text').toLowerCase();
        if (t === 'hidden') return null;
        if (['button', 'submit', 'reset', 'image'].includes(t)) return 'button';
        if (t === 'checkbox') return 'checkbox';
        if (t === 'radio') return 'radio';
        if (t === 'range') return 'slider';
        if (t === 'search') return 'searchbox';
        if (t === 'number') return 'spinbutton';
        if (t === 'file' || t === 'color') return 'button';
        return 'textbox';
      }
      case 'TEXTAREA': return 'textbox';
      case 'SELECT': return (el.multiple || el.size > 1) ? 'listbox' : 'combobox';
      case 'OPTION': return 'option';
      case 'IMG': return (el.getAttribute('alt') || el.getAttribute('aria-label') || el.title) ? 'img' : null;
      case 'svg': case 'SVG': return (el.getAttribute('aria-label') || el.querySelector?.(':scope > title')) ? 'img' : null;
      case 'H1': case 'H2': case 'H3': case 'H4': case 'H5': case 'H6': return 'heading';
      case 'NAV': return 'navigation';
      case 'MAIN': return 'main';
      case 'HEADER': return el.closest('article,section,aside,main,nav') ? null : 'banner';
      case 'FOOTER': return el.closest('article,section,aside,main,nav') ? null : 'contentinfo';
      case 'ASIDE': return 'complementary';
      case 'FORM': return 'form';
      case 'SEARCH': return 'search';
      case 'DIALOG': return el.open ? 'dialog' : null;
      case 'UL': case 'OL': case 'MENU': return 'list';
      case 'LI': return 'listitem';
      case 'TABLE': return 'table';
      case 'TR': return 'row';
      case 'TD': return 'cell';
      case 'TH': return 'columnheader';
      case 'VIDEO': return 'video';
      case 'AUDIO': return 'audio';
      case 'IFRAME': return 'iframe';
      case 'ARTICLE': return 'article';
      case 'FIGURE': return 'figure';
      case 'SECTION': return (el.getAttribute('aria-label') || el.getAttribute('aria-labelledby')) ? 'region' : null;
    }
    if (el.isContentEditable && (el.parentElement == null || !el.parentElement.isContentEditable)) return 'textbox';
    if (el.hasAttribute('onclick') || (el.tabIndex >= 0 && el.hasAttribute('tabindex') && el.getAttribute('tabindex') !== '-1'
        && getComputedStyle(el).cursor === 'pointer')) return 'button';
    return null;
  }

  function collapse(s) { return (s || '').replace(/\s+/g, ' ').trim(); }
  function clip(s, n) { s = collapse(s); return s.length > n ? s.slice(0, n - 1) + '…' : s; }

  function textOf(el) {
    // innerText respects CSS visibility and line breaks; fall back to textContent.
    let t = '';
    try { t = el.innerText; } catch (_) {}
    if (!t) t = el.textContent || '';
    return collapse(t);
  }

  function nameOf(el, role) {
    const lb = el.getAttribute('aria-labelledby');
    if (lb) {
      const root = el.getRootNode();
      const parts = lb.split(/\s+/).map(id => (root.getElementById ? root.getElementById(id) : document.getElementById(id)))
        .filter(Boolean).map(textOf);
      const n = collapse(parts.join(' '));
      if (n) return n;
    }
    const al = el.getAttribute('aria-label');
    if (al && al.trim()) return collapse(al);
    const tag = el.tagName;
    if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') {
      const t = (el.getAttribute('type') || '').toLowerCase();
      if (['button', 'submit', 'reset'].includes(t)) return collapse(el.value || (t === 'submit' ? 'Submit' : t));
      if (t === 'image') return collapse(el.alt || el.value || 'Submit');
      if (el.labels && el.labels.length) {
        const n = collapse([...el.labels].map(textOf).join(' '));
        if (n) return n;
      }
      return collapse(el.getAttribute('placeholder') || el.title || el.getAttribute('name') || '');
    }
    if (tag === 'IMG' || tag === 'AREA') return collapse(el.getAttribute('alt') || el.title || '');
    if (tag === 'svg' || tag === 'SVG') {
      const t = el.querySelector(':scope > title');
      return collapse(t ? t.textContent : '');
    }
    if (tag === 'VIDEO' || tag === 'AUDIO') return collapse(el.title || document.title || '');
    if (tag === 'IFRAME') return collapse(el.title || el.name || '');
    if (NAME_FROM_CONTENT.has(role) || role === 'link' || role === 'button') {
      let n = textOf(el);
      if (!n) {
        // Icon buttons: use a labelled descendant image or the title / tooltip.
        const img = el.querySelector('img[alt],svg[aria-label],[aria-label]');
        if (img) n = collapse(img.getAttribute('alt') || img.getAttribute('aria-label') || '');
      }
      if (!n) n = collapse(el.title || el.getAttribute('data-tooltip') || el.getAttribute('data-title') || '');
      return n;
    }
    return collapse(el.title || '');
  }

  function isHidden(el) {
    if (el.hidden || el.getAttribute('aria-hidden') === 'true') return true;
    if (el.checkVisibility) {
      if (el.checkVisibility({ checkVisibilityCSS: true })) return false;
      // display: contents has no box, so checkVisibility says false, but its children render.
      return getComputedStyle(el).display !== 'contents';
    }
    const cs = getComputedStyle(el);
    return cs.display === 'none' || cs.visibility === 'hidden';
  }

  function inViewport(el) {
    const r = el.getBoundingClientRect();
    return r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth && r.width > 0 && r.height > 0;
  }

  function fmtTime(s) {
    if (!isFinite(s)) return 'live';
    s = Math.max(0, Math.floor(s));
    const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), sec = s % 60;
    return (h ? h + ':' + String(m).padStart(2, '0') : String(m)) + ':' + String(sec).padStart(2, '0');
  }

  function shortHref(el) {
    const raw = el.getAttribute('href') || '';
    if (!raw || raw.startsWith('javascript:')) return '';
    try {
      const u = new URL(raw, location.href);
      const s = u.origin === location.origin ? u.pathname + u.search + u.hash : u.href;
      return s.length > 120 ? s.slice(0, 119) + '…' : s;
    } catch (_) { return raw.slice(0, 120); }
  }

  function attrsOf(el, role) {
    const a = [];
    if (role === 'heading') a.push('level=' + (el.tagName.match(/^H(\d)$/)?.[1] || el.getAttribute('aria-level') || '2'));
    if (role === 'link') { const h = shortHref(el); if (h) a.push('href=' + h); }
    if (role === 'textbox' || role === 'searchbox' || role === 'spinbutton' || role === 'combobox') {
      let v = '';
      if (el.tagName === 'SELECT') v = el.selectedOptions && el.selectedOptions[0] ? el.selectedOptions[0].text : '';
      else if ('value' in el && el.tagName !== 'BUTTON') v = el.type === 'password' ? (el.value ? '••••' : '') : el.value;
      else if (el.isContentEditable) v = textOf(el);
      if (v) a.push('value="' + clip(v, 200) + '"');
      const ph = el.getAttribute('placeholder');
      if (ph && !v) a.push('placeholder="' + clip(ph, 80) + '"');
    }
    if (role === 'slider') a.push('value=' + (el.value ?? el.getAttribute('aria-valuenow') ?? ''));
    if (role === 'checkbox' || role === 'radio' || role === 'switch' || role === 'menuitemcheckbox') {
      const c = el.tagName === 'INPUT' ? el.checked : el.getAttribute('aria-checked') === 'true';
      a.push(c ? 'checked' : 'unchecked');
    }
    if (el.getAttribute('aria-pressed') === 'true') a.push('pressed');
    if (el.getAttribute('aria-selected') === 'true' || (el.tagName === 'OPTION' && el.selected)) a.push('selected');
    const ex = el.getAttribute('aria-expanded');
    if (ex === 'true') a.push('expanded'); else if (ex === 'false') a.push('collapsed');
    if (el.disabled || el.getAttribute('aria-disabled') === 'true') a.push('disabled');
    if (el === document.activeElement && el !== document.body) a.push('focused');
    if (role === 'video' || role === 'audio') {
      a.push(el.paused ? 'paused' : 'playing');
      a.push(fmtTime(el.currentTime) + '/' + fmtTime(el.duration));
      if (el.muted) a.push('muted');
    }
    return a;
  }

  // ---------- page_read ----------
  function read(args) {
    pruneRefs();
    const filter = args.filter === 'interactive' ? 'interactive' : 'all';
    const viewportOnly = !!args.viewport_only;
    const maxChars = Math.max(2000, Math.min(Number(args.max_chars) || 20000, 50000));
    const find = args.find ? String(args.find).toLowerCase() : '';
    let root = document.body || document.documentElement;
    if (args.ref) {
      root = byRef(args.ref);
      if (!root) return goneError(args.ref);
    }
    const lines = [];
    let textBuf = [];
    let textIndent = 0;
    let chars = 0;
    let truncated = false;
    let lastRefLine = '';

    function push(line) {
      if (truncated) return;
      if (chars + line.length + 1 > maxChars) { truncated = true; return; }
      lines.push(line);
      chars += line.length + 1;
    }
    function flushText() {
      if (!textBuf.length) return;
      const t = collapse(textBuf.join(' '));
      textBuf = [];
      if (t && filter === 'all') push('  '.repeat(textIndent) + '- text: ' + clip(t, 2000));
    }

    function walk(node, depth) {
      if (truncated) return;
      if (node.nodeType === Node.TEXT_NODE) {
        if (filter === 'all') {
          const t = node.nodeValue;
          if (t && t.trim()) {
            if (viewportOnly) {
              const p = node.parentElement;
              if (p && !inViewport(p)) return;
            }
            if (!textBuf.length) textIndent = depth;
            textBuf.push(t);
          }
        }
        return;
      }
      if (node.nodeType !== Node.ELEMENT_NODE) {
        if (node.nodeType === Node.DOCUMENT_FRAGMENT_NODE) for (const c of node.childNodes) walk(c, depth);
        return;
      }
      const el = node;
      if (SKIP_TAGS.has(el.tagName)) return;
      if (isHidden(el)) return;
      const role = roleOf(el);
      const isBlock = BLOCK_TAGS.has(el.tagName);
      if (isBlock) flushText();
      let childDepth = depth;
      let descend = true;
      if (role && (INTERACTIVE.has(role) || (filter === 'all' && STRUCTURAL.has(role)))) {
        const visible = !viewportOnly || inViewport(el);
        if (visible) {
          flushText();
          const name = nameOf(el, role);
          const attrs = attrsOf(el, role);
          const ref = refFor(el);
          let line = '  '.repeat(depth) + '- ' + role;
          if (name) line += ' "' + clip(name, role === 'heading' ? 300 : 160).replace(/"/g, '\u201d') + '"';
          if (attrs.length) line += ' [' + attrs.join('] [') + ']';
          line += ' [ref=' + ref + ']';
          push(line);
          lastRefLine = line;
          childDepth = depth + 1;
          // Name already carries the content for these roles; skip the duplicate text.
          if (NAME_FROM_CONTENT.has(role) && !el.querySelector('a[href],button,input,select,textarea,[role=button],[role=link],[contenteditable=true]')) descend = false;
          if (role === 'textbox' || role === 'searchbox' || role === 'combobox' || role === 'img' || role === 'video' || role === 'audio' || role === 'slider') descend = false;
        }
      }
      if (descend) {
        if (el.tagName === 'IFRAME') {
          try { const d = el.contentDocument; if (d && d.body) walk(d.body, childDepth); } catch (_) {}
        }
        if (el.shadowRoot) for (const c of el.shadowRoot.childNodes) walk(c, childDepth);
        if (el.tagName === 'SLOT') {
          for (const c of el.assignedNodes({ flatten: true })) walk(c, childDepth);
        } else {
          for (const c of el.childNodes) walk(c, childDepth);
        }
      }
      if (isBlock || childDepth !== depth) flushText();
    }

    walk(root, 0);
    flushText();

    let body = lines;
    if (find) {
      body = lines.filter(l => l.toLowerCase().includes(find)).map(l => l.trim());
    }
    const se = document.scrollingElement || document.documentElement;
    const maxY = Math.max(0, se.scrollHeight - innerHeight);
    const header = [
      'Title: ' + document.title,
      'URL: ' + location.href,
      'Scroll: y=' + Math.round(se.scrollTop) + ' of ' + maxY + ' (' + (maxY ? Math.round(se.scrollTop / maxY * 100) : 100) + '%), viewport ' + innerWidth + 'x' + innerHeight,
    ];
    let note = '';
    if (truncated) note = `\n[truncated at ${maxChars} chars after: ${clip(lastRefLine.trim(), 120)}. For more: page_read with ref=<a section ref>, filter="interactive", find="<text>", or a larger max_chars (≤50000).]`;
    if (find && !body.length) note += `\n[nothing matched "${args.find}"]`;
    return { ok: true, text: header.join('\n') + '\n\n' + body.join('\n') + note, refs: S.refs.size, truncated };
  }

  // ---------- helpers for actions ----------
  function describe(el) {
    const role = roleOf(el) || el.tagName.toLowerCase();
    const name = nameOf(el, role) || clip(textOf(el), 60);
    return role + (name ? ' "' + clip(name, 80) + '"' : '') + ' [' + refFor(el) + ']';
  }

  function snapshotState(el) {
    return {
      url: location.href,
      title: document.title,
      active: document.activeElement,
      expanded: el && el.getAttribute('aria-expanded'),
      checked: el && ('checked' in el ? el.checked : el.getAttribute('aria-checked')),
      pressed: el && el.getAttribute('aria-pressed'),
      value: el && 'value' in el ? el.value : undefined,
      dialogs: document.querySelectorAll('dialog[open],[role=dialog],[role=menu],[role=listbox]').length,
    };
  }

  function watchMutations(ms) {
    return new Promise(resolve => {
      let n = 0;
      const mo = new MutationObserver(recs => { n += recs.length; });
      mo.observe(document.documentElement, { subtree: true, childList: true, attributes: true, characterData: true });
      setTimeout(() => { mo.disconnect(); resolve(n); }, ms);
    });
  }

  function diffState(before, after, el, mutations) {
    const notes = [];
    if (before.url !== after.url) notes.push('URL changed to ' + after.url);
    if (before.title !== after.title) notes.push('title is now "' + clip(after.title, 100) + '"');
    if (before.expanded !== after.expanded && after.expanded != null) notes.push(after.expanded === 'true' ? 'it expanded' : 'it collapsed');
    if (before.checked !== after.checked) notes.push('checked: ' + after.checked);
    if (before.pressed !== after.pressed) notes.push('pressed: ' + after.pressed);
    if (before.value !== after.value && after.value !== undefined) notes.push('value is now "' + clip(after.value, 80) + '"');
    if (after.dialogs > before.dialogs) notes.push('a dialog/menu opened');
    if (before.active !== after.active && after.active && after.active !== document.body) notes.push('focus moved to ' + describe(after.active));
    if (!notes.length) notes.push(mutations > 0 ? `page updated (${mutations} DOM changes)` : 'no visible change (if nothing happened, retry with trusted: true)');
    return notes.join('; ');
  }

  function centerOf(el) {
    const r = el.getBoundingClientRect();
    return { x: Math.round(r.left + r.width / 2), y: Math.round(r.top + r.height / 2), w: Math.round(r.width), h: Math.round(r.height) };
  }

  function scrollIntoViewIfNeeded(el) {
    const r = el.getBoundingClientRect();
    if (r.top < 0 || r.bottom > innerHeight || r.left < 0 || r.right > innerWidth) {
      el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
    }
  }

  function occluder(el, c) {
    const top = document.elementFromPoint(c.x, c.y);
    if (!top || top === el || el.contains(top) || top.contains(el)) return null;
    // Shadow DOM hosts: elementFromPoint returns the host.
    let n = top;
    while (n) { if (n === el) return null; n = n.parentNode || n.host; }
    return top;
  }

  // ---------- page_click ----------
  async function click(args) {
    const el = byRef(args.ref);
    if (!el) return goneError(args.ref);
    scrollIntoViewIfNeeded(el);
    const c = centerOf(el);
    if (c.w === 0 && c.h === 0) return { ok: false, error: describe(el) + ' has no size (hidden). Pick another ref.' };
    const blocker = occluder(el, c);
    if (args.trusted) return { ok: true, needTrusted: true, x: c.x, y: c.y, label: describe(el), blocked: blocker ? describe(blocker) : null };
    const before = snapshotState(el);
    const opts = { bubbles: true, cancelable: true, composed: true, view: window, clientX: c.x, clientY: c.y, button: 0 };
    const pOpts = Object.assign({ pointerId: 1, pointerType: 'mouse', isPrimary: true }, opts);
    el.dispatchEvent(new PointerEvent('pointerover', pOpts));
    el.dispatchEvent(new MouseEvent('mouseover', opts));
    el.dispatchEvent(new PointerEvent('pointerdown', Object.assign({ buttons: 1 }, pOpts)));
    el.dispatchEvent(new MouseEvent('mousedown', Object.assign({ buttons: 1 }, opts)));
    if (typeof el.focus === 'function') { try { el.focus({ preventScroll: true }); } catch (_) {} }
    el.dispatchEvent(new PointerEvent('pointerup', pOpts));
    el.dispatchEvent(new MouseEvent('mouseup', opts));
    el.click();
    const muts = await watchMutations(350);
    const after = snapshotState(el);
    let text = 'Clicked ' + describe(el) + '. ' + diffState(before, after, el, muts) + '.';
    if (blocker) text += ' Note: ' + describe(blocker) + ' covers it; if nothing happened, close that first or use trusted: true.';
    return { ok: true, text };
  }

  // ---------- page_type ----------
  function setNativeValue(el, value) {
    const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
    const setter = Object.getOwnPropertyDescriptor(proto, 'value').set;
    setter.call(el, value);
    el.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
  }

  function pressEnter(el) {
    const o = { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true, composed: true };
    const notCancelled = el.dispatchEvent(new KeyboardEvent('keydown', o));
    el.dispatchEvent(new KeyboardEvent('keypress', o));
    el.dispatchEvent(new KeyboardEvent('keyup', o));
    if (notCancelled && el.form) {
      if (typeof el.form.requestSubmit === 'function') el.form.requestSubmit(); else el.form.submit();
      return 'submitted the form';
    }
    return 'pressed Enter';
  }

  async function type(args) {
    let el = args.ref ? byRef(args.ref) : document.activeElement;
    if (args.ref && !el) return goneError(args.ref);
    if (!el || el === document.body) return { ok: false, error: 'No ref given and nothing is focused. Pass the ref of the field (from page_read).' };
    const text = String(args.text ?? '');
    scrollIntoViewIfNeeded(el);
    if (el.tagName === 'SELECT') {
      const want = text.toLowerCase();
      const opt = [...el.options].find(o => o.text.toLowerCase() === want) || [...el.options].find(o => o.text.toLowerCase().includes(want) || o.value.toLowerCase() === want);
      if (!opt) return { ok: false, error: 'No option like "' + text + '". Options: ' + [...el.options].map(o => o.text).slice(0, 30).join(' | ') };
      el.value = opt.value;
      el.dispatchEvent(new Event('input', { bubbles: true }));
      el.dispatchEvent(new Event('change', { bubbles: true }));
      return { ok: true, text: 'Selected "' + opt.text + '" in ' + describe(el) + '.' };
    }
    // Contenteditable descendants: aim at the editable root.
    const editable = el.isContentEditable ? el : (el.querySelector && el.querySelector('[contenteditable=""],[contenteditable=true]'));
    const isField = el.tagName === 'TEXTAREA' || (el.tagName === 'INPUT' && TEXT_INPUT_TYPES.has((el.getAttribute('type') || '').toLowerCase()));
    const target = isField ? el : (editable || el);
    if (!isField && !target.isContentEditable) return { ok: false, error: describe(el) + ' is not a text field. Pick a textbox ref.' };
    if (args.trusted) return { ok: true, needTrusted: true, ...centerOf(target), label: describe(target), clear: !!args.clear };
    try { target.focus({ preventScroll: true }); } catch (_) {}
    if (isField) {
      if (args.clear) { target.select(); }
      else { try { const n = target.value.length; target.setSelectionRange(n, n); } catch (_) {} }
      const before = target.value;
      let ok = false;
      try { ok = document.execCommand('insertText', false, text); } catch (_) {}
      const expected = args.clear ? text : before + text;
      if (!ok || target.value !== expected) setNativeValue(target, expected);
    } else {
      const sel = getSelection();
      const range = document.createRange();
      range.selectNodeContents(target);
      if (!args.clear) range.collapse(false);
      sel.removeAllRanges(); sel.addRange(range);
      let ok = false;
      try { ok = document.execCommand('insertText', false, text); } catch (_) {}
      if (!ok) {
        if (args.clear) target.textContent = '';
        target.append(document.createTextNode(text));
        target.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data: text }));
      }
    }
    let result = 'Typed ' + text.length + ' chars into ' + describe(target);
    const v = isField ? target.value : textOf(target);
    result += ' (now "' + clip(target.type === 'password' ? '••••' : v, 120) + '")';
    if (args.submit) result += '; ' + pressEnter(target);
    return { ok: true, text: result + '.' };
  }

  // ---------- page_scroll ----------
  function scrollable(el) {
    if (!el || el === document.body) return false;
    if (el === document.scrollingElement) return el.scrollHeight > innerHeight + 40;
    if (el.scrollHeight <= el.clientHeight + 40 || el.clientHeight < 80) return false;
    const oy = getComputedStyle(el).overflowY;
    return oy === 'auto' || oy === 'scroll' || oy === 'overlay';
  }

  function pickScroller(args) {
    if (args.ref) {
      let el = byRef(args.ref);
      while (el && !scrollable(el)) el = el.parentElement;
      if (el) return el;
    }
    const se = document.scrollingElement || document.documentElement;
    const docStyle = getComputedStyle(document.body || se);
    if (scrollable(se) && docStyle.overflowY !== 'hidden' && getComputedStyle(se).overflowY !== 'hidden') return se;
    // Apps like Gmail scroll an inner pane: pick the biggest visible scrollable element.
    let best = null, bestArea = 0;
    const all = document.querySelectorAll('body *');
    const limit = Math.min(all.length, 8000);
    for (let i = 0; i < limit; i++) {
      const el = all[i];
      if (el.scrollHeight <= el.clientHeight + 40 || el.clientHeight < 80) continue;
      if (!scrollable(el)) continue;
      const r = el.getBoundingClientRect();
      const vis = Math.max(0, Math.min(r.right, innerWidth) - Math.max(r.left, 0)) * Math.max(0, Math.min(r.bottom, innerHeight) - Math.max(r.top, 0));
      if (vis > bestArea) { bestArea = vis; best = el; }
    }
    return best || se;
  }

  function viewH(sc) { return sc === document.scrollingElement ? innerHeight : sc.clientHeight; }
  function maxTop(sc) { return Math.max(0, sc.scrollHeight - viewH(sc)); }
  function posText(sc) {
    const m = maxTop(sc), y = Math.round(sc.scrollTop);
    return 'y=' + y + ' of ' + m + ' (' + (m ? Math.round(y / m * 100) : 100) + '%)';
  }
  function scrollerName(sc) {
    return sc === document.scrollingElement ? 'the page' : describe(sc);
  }

  const raf = (typeof requestAnimationFrame === 'function') ? requestAnimationFrame : (f => setTimeout(() => f(performance.now()), 16));

  function animateTo(sc, target, durationMs) {
    return new Promise(resolve => {
      const start = sc.scrollTop, dist = target - start;
      if (Math.abs(dist) < 1 || durationMs <= 0) { sc.scrollTo({ top: target, behavior: 'instant' }); resolve(); return; }
      const t0 = performance.now();
      // Hidden tabs throttle rAF; don't hang forever.
      const guard = setTimeout(() => { sc.scrollTo({ top: target, behavior: 'instant' }); resolve(); }, durationMs + 1500);
      const ease = t => t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2;
      function step(now) {
        const t = Math.min(1, (now - t0) / durationMs);
        sc.scrollTo({ top: start + dist * ease(t), behavior: 'instant' });
        if (t < 1) raf(step); else { clearTimeout(guard); resolve(); }
      }
      raf(step);
    });
  }

  function stopAuto(why) {
    const a = S.auto;
    if (!a) return null;
    S.auto = null;
    a.stopped = why;
    for (const [t, f] of a.listeners) removeEventListener(t, f, true);
    return a;
  }

  function startAuto(sc, pxPerSec, maxSeconds) {
    stopAuto('replaced');
    const a = { sc, speed: pxPerSec, t0: performance.now(), last: performance.now(), carry: 0, listeners: [], stopped: null };
    const dpr = window.devicePixelRatio || 1;
    const onUser = e => { if (e.isTrusted) stopAuto('user input'); };
    for (const t of ['wheel', 'keydown', 'mousedown', 'touchstart']) { addEventListener(t, onUser, true); a.listeners.push([t, onUser]); }
    S.auto = a;
    function tick(now) {
      if (S.auto !== a) return;
      const dt = Math.min(0.1, (now - a.last) / 1000);
      a.last = now;
      const elapsed = (now - a.t0) / 1000;
      if (elapsed > maxSeconds) { stopAuto('time limit'); return; }
      const ramp = Math.min(1, elapsed / 0.8);   // ease in
      a.carry += a.speed * ramp * dt;
      // Move in whole device pixels so the motion is smooth on Retina without drift.
      const step = Math.trunc(a.carry * dpr) / dpr;
      if (step !== 0) {
        a.carry -= step;
        const before = sc.scrollTop;
        sc.scrollTo({ top: before + step, behavior: 'instant' });
        const m = maxTop(sc);
        if ((a.speed > 0 && sc.scrollTop >= m - 0.5) || (a.speed < 0 && sc.scrollTop <= 0.5)) { stopAuto('end of page'); return; }
      }
      raf(tick);
    }
    raf(tick);
  }

  async function scroll(args) {
    if (args.stop) {
      const a = stopAuto('stopped');
      return { ok: true, text: a ? 'Stopped auto-scrolling at ' + posText(a.sc) + '.' : 'Nothing was auto-scrolling.' };
    }
    if (args.status) {
      const a = S.auto;
      return { ok: true, text: a ? 'Auto-scrolling ' + scrollerName(a.sc) + ' at ' + a.speed + ' px/s, ' + posText(a.sc) : 'Not auto-scrolling.' };
    }
    const sc = pickScroller(args);
    const name = scrollerName(sc);
    if (args.speed != null && Number(args.speed) !== 0) {
      const sp = Math.max(-3000, Math.min(3000, Number(args.speed)));
      const maxSeconds = Math.max(1, Math.min(Number(args.max_seconds) || 900, 3600));
      startAuto(sc, sp, maxSeconds);
      return { ok: true, text: `Auto-scrolling ${name} ${sp > 0 ? 'down' : 'up'} at ${Math.abs(sp)} px/s from ${posText(sc)}. It keeps going on its own until the end of the page, the user scrolls/clicks/types, or page_scroll stop: true.` };
    }
    if (args.ref && !args.pixels && !args.to) {
      const el = byRef(args.ref);
      if (!el) return goneError(args.ref);
      el.scrollIntoView({ block: 'center', behavior: args.smooth === false ? 'instant' : 'smooth' });
      await new Promise(r => setTimeout(r, args.smooth === false ? 50 : 500));
      return { ok: true, text: 'Scrolled ' + describe(el) + ' into view; ' + name + ' at ' + posText(sc) + '.' };
    }
    stopAuto('replaced');
    const from = sc.scrollTop;
    let target;
    if (args.to === 'top') target = 0;
    else if (args.to === 'bottom') target = maxTop(sc);
    else {
      const px = args.pixels != null ? Number(args.pixels) : Math.round(viewH(sc) * 0.85);
      target = from + px;
    }
    target = Math.max(0, Math.min(maxTop(sc), target));
    const dist = Math.abs(target - from);
    const smooth = args.smooth !== false;
    let dur = args.duration_ms != null ? Number(args.duration_ms) : Math.max(250, Math.min(2500, dist / 1.6));
    dur = Math.max(0, Math.min(dur, 20000));
    await animateTo(sc, target, smooth ? dur : 0);
    const moved = Math.round(sc.scrollTop - from);
    let text = moved === 0 ? `Didn't move: ${name} is already at ${posText(sc)}.` : `Scrolled ${name} ${moved > 0 ? 'down' : 'up'} ${Math.abs(moved)} px: now ${posText(sc)}.`;
    if (moved !== 0 && sc.scrollTop >= maxTop(sc) - 1) text += ' Reached the bottom.';
    if (moved !== 0 && sc.scrollTop <= 0) text += ' At the top.';
    return { ok: true, text };
  }

  // ---------- page_media ----------
  function allMedia() {
    const out = [...document.querySelectorAll('video,audio')];
    // Open shadow roots (some players hide their <video> there).
    const walker = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_ELEMENT);
    let n, count = 0;
    while ((n = walker.nextNode()) && count++ < 20000) {
      if (n.shadowRoot) out.push(...n.shadowRoot.querySelectorAll('video,audio'));
    }
    return out;
  }

  function pickMedia(args) {
    if (args.ref) return byRef(args.ref);
    const list = allMedia().filter(m => m.isConnected);
    if (!list.length) return null;
    const playing = list.filter(m => !m.paused && !m.ended);
    if (playing.length) return playing[0];
    const area = m => { const r = m.getBoundingClientRect(); return r.width * r.height; };
    const videos = list.filter(m => m.tagName === 'VIDEO' && area(m) > 0).sort((a, b) => area(b) - area(a));
    if (videos.length) return videos[0];
    return list.find(m => m.currentSrc || m.src) || list[0];
  }

  function mediaState(m) {
    const kind = m.tagName === 'VIDEO' ? 'Video' : 'Audio';
    return `${kind} [${refFor(m)}] is ${m.paused ? 'paused' : 'playing'} at ${fmtTime(m.currentTime)} / ${fmtTime(m.duration)}` +
      `${m.muted ? ', muted' : ''}${m.playbackRate !== 1 ? ', speed ' + m.playbackRate + 'x' : ''} on "${clip(document.title, 80)}"`;
  }

  async function media(args) {
    const m = pickMedia(args);
    if (!m) return { ok: false, error: 'No <video> or <audio> on this page' + (args.ref ? ' with that ref' : '') + '. If it is in a player widget, use page_read to find its play button.' };
    const action = String(args.action || 'status');
    switch (action) {
      case 'status': break;
      case 'play': case 'toggle': {
        if (action === 'toggle' && !m.paused) { m.pause(); break; }
        try {
          await m.play();
        } catch (e) {
          if (e && e.name === 'NotAllowedError') {
            // Autoplay policy wants a user gesture: let background.js retry through CDP with userGesture.
            m.setAttribute('data-spacelaunch-media', String(Date.now()));
            return { ok: true, needGesture: true, label: mediaState(m) };
          }
          return { ok: false, error: 'play() failed: ' + (e && e.message || e) };
        }
        break;
      }
      case 'pause': m.pause(); break;
      case 'seek': {
        if (args.seconds != null) m.currentTime = Math.max(0, Number(args.seconds));
        else if (args.delta != null) m.currentTime = Math.max(0, m.currentTime + Number(args.delta));
        else return { ok: false, error: 'seek needs seconds (absolute) or delta (relative).' };
        break;
      }
      case 'mute': m.muted = true; break;
      case 'unmute': m.muted = false; if (m.volume === 0) m.volume = 0.5; break;
      case 'rate': m.playbackRate = Math.max(0.25, Math.min(4, Number(args.rate) || 1)); break;
      default: return { ok: false, error: 'Unknown media action ' + action };
    }
    await new Promise(r => setTimeout(r, 250));
    return { ok: true, text: mediaState(m) + '.' };
  }

  function gestureTarget() {
    const m = document.querySelector('[data-spacelaunch-media]');
    return m;
  }

  async function handle(cmd, args) {
    args = args || {};
    try {
      switch (cmd) {
        case 'ping': return { ok: true, text: 'pong', version: VERSION, url: location.href };
        case 'read': return read(args);
        case 'click': return await click(args);
        case 'type': return await type(args);
        case 'scroll': return await scroll(args);
        case 'media': return await media(args);
        case 'media_state': { const m = gestureTarget() || pickMedia(args); return m ? { ok: true, text: mediaState(m) + '.' } : { ok: false, error: 'media element is gone' }; }
        case 'describe': { const el = byRef(args.ref); return el ? { ok: true, text: describe(el) } : goneError(args.ref); }
        case 'after_trusted': {
          await new Promise(r => setTimeout(r, Number(args.wait_ms) || 300));
          return { ok: true, text: 'URL ' + location.href + ', title "' + clip(document.title, 100) + '"' +
            (document.activeElement && document.activeElement !== document.body ? ', focus on ' + describe(document.activeElement) : '') };
        }
        default: return { ok: false, error: 'Unknown page command ' + cmd };
      }
    } catch (e) {
      return { ok: false, error: cmd + ' failed: ' + (e && e.message || String(e)) };
    }
  }

  S.handle = handle;
  S._test = { roleOf, nameOf, fmtTime, clip, collapse };
  globalThis.__spacelaunch = S;
})();
