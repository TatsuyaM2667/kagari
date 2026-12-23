// 拡張機能に browser.* / chrome.* を提供する。
// 拡張機能の画面 (moz-extension://) と、サイトに差し込むスクリプトの分離された実行環境の両方で動く。
// 出来事は poll で受け取る。kagari は次の出来事まで返事を保留するので、iframe の中にも届く。
void function (K) {
  'use strict';
  if (globalThis.browser?.runtime?.id) return;
  const page = location.protocol === 'moz-extension:';
  if (page && location.host !== K.uuid) return;
  const pipe = window.webkit?.messageHandlers?.[K.pipe];
  if (!pipe) return;
  const J = JSON.stringify, M = K.manifest;
  const rnd = () => crypto.getRandomValues(new Uint32Array(3)).join('-');
  const ctx = rnd();
  const top = window === window.top;
  const frame = top ? 0 : 1 + crypto.getRandomValues(new Uint32Array(1))[0] % 0x7ffffff0;
  const base = 'moz-extension://' + K.uuid + '/';
  const host = async (op, a = {}, raw) => {
    let r;
    try { r = await pipe.postMessage(J({ op, ctx, frame, page, a, raw })); }
    catch (e) { throw new Error(typeof e === 'string' ? e : e?.message ?? String(e)); }
    return r ? JSON.parse(r) : undefined;
  };
  const post = (to, m) => host('post', to, J(m) ?? 'null');

  class Channel {
    #f = new Set();
    addListener(f) { this.#f.add(f); }
    removeListener(f) { this.#f.delete(f); }
    hasListener(f) { return this.#f.has(f); }
    hasListeners() { return this.#f.size > 0; }
    static all(e) { return [...e.#f]; }
    static fire(e, ...a) { for (const f of e.#f) try { f(...a); } catch (x) { console.error(x); } }
  }
  const events = {};
  const ev = n => events[n] ??= new Channel();
  const fire = (n, ...a) => Channel.fire(ev(n), ...a);

  // Promise でもコールバックでも呼べるようにする
  const runtime = { id: K.id, lastError: null };
  const both = f => (...a) => {
    while (a.length && a[a.length - 1] === undefined) a.pop();
    const cb = typeof a[a.length - 1] === 'function' ? a.pop() : null;
    const p = (async () => f(...a))();
    if (!cb) return p;
    p.then(v => cb(v), e => { runtime.lastError = { message: e.message }; try { cb(); } finally { runtime.lastError = null; } });
  };
  const wrap = o => { for (const k in o) if (typeof o[k] === 'function') o[k] = both(o[k]); return o; };
  const none = () => undefined;

  // Firefox にあって WebKitGTK にないもの
  globalThis.requestIdleCallback ??= (f, o) => setTimeout(() => { const end = performance.now() + 15; f({ didTimeout: false, timeRemaining: () => Math.max(0, end - performance.now()) }); }, 1);
  globalThis.cancelIdleCallback ??= id => clearTimeout(id);

  // ---- 伝言と接続
  const waiting = new Map(), ports = new Map();
  const ask = (to, msg) => new Promise((ok, no) => {
    const id = rnd(), w = { ok, no, left: null, seen: 0 };
    waiting.set(id, w);
    w.check = () => {
      if (w.left === null || w.seen < w.left) return;
      waiting.delete(id);
      w.left ? ok(undefined) : no(new Error('Could not establish connection. Receiving end does not exist.'));
    };
    post(to, { t: 'msg', id, msg, url: location.href, frame }).then(n => { w.left = n; w.check(); }, no);
  });
  const answer = (msg, sender, name) => new Promise(done => {
    let open = true, wait = false;
    const end = x => { if (open) { open = false; done(x); } };
    const ok = v => end({ h: 1, v });
    const bad = e => end({ h: 1, e: String(e?.message ?? e) });
    for (const f of Channel.all(ev(name))) try {
      const r = f(msg, sender, ok);
      if (r === true) wait = true;
      else if (typeof r?.then === 'function') { wait = true; r.then(ok, bad); }
    } catch (e) { console.error(e); bad(e); }
    if (!wait) end({ h: 0 });
  });
  const makePort = (pid, name, sender) => {
    const out = [], peers = new Set(), onMessage = new Channel(), onDisconnect = new Channel();
    const p = { name, sender, onMessage, onDisconnect, error: null,
      postMessage(m) {
        if (!ports.has(pid)) throw new Error('Attempt to postMessage on disconnected port');
        const e = { t: 'port', pid, m };
        peers.size ? peers.forEach(c => post({ ctx: c }, e)) : out.push(e);
      },
      disconnect() { ports.delete(pid); peers.forEach(c => post({ ctx: c }, { t: 'close', pid })); } };
    ports.set(pid, { p, peers, left: null, seen: 0,
      join(c) { peers.add(c); for (const e of out.splice(0)) post({ ctx: c }, e); },
      drop(c) { peers.delete(c); if (!peers.size) { ports.delete(pid); Channel.fire(onDisconnect, p); } },
      check() { if (this.left !== null && this.seen >= this.left && !peers.size && ports.delete(pid)) Channel.fire(onDisconnect, p); } });
    return p;
  };
  const connect = (to, name = '') => {
    const pid = rnd(), p = makePort(pid, name), q = ports.get(pid);
    post(to, { t: 'open', pid, name, url: location.href, frame }).then(n => { q.left = n; q.check(); }, () => { q.left = 0; q.check(); });
    return p;
  };
  const senderOf = (f, m) => {
    const s = { id: K.id, url: m.url, frameId: m.frame };
    try { s.origin = new URL(m.url).origin; } catch {}
    if (f.tab) s.tab = f.tab;
    return s;
  };
  const handle = {
    async msg(m, f) { const r = await answer(m.msg, senderOf(f, m), 'runtime.onMessage'); post({ ctx: f.ctx }, { t: 'res', id: m.id, ...r }); },
    res(m) {
      const w = waiting.get(m.id);
      if (!w) return;
      if (m.h) { waiting.delete(m.id); 'e' in m ? w.no(new Error(m.e)) : w.ok(m.v); } else { w.seen++; w.check(); }
    },
    open(m, f) {
      const yes = ev('runtime.onConnect').hasListeners();
      if (yes) {
        const p = makePort(m.pid, m.name, senderOf(f, m));
        ports.get(m.pid).join(f.ctx);
        post({ ctx: f.ctx }, { t: 'opened', pid: m.pid, yes });
        fire('runtime.onConnect', p);
      } else post({ ctx: f.ctx }, { t: 'opened', pid: m.pid, yes });
    },
    opened(m, f) { const q = ports.get(m.pid); if (!q) return m.yes && post({ ctx: f.ctx }, { t: 'close', pid: m.pid }); q.seen++; if (m.yes) q.join(f.ctx); q.check(); },
    port(m) { const q = ports.get(m.pid); if (q) Channel.fire(q.p.onMessage, m.m, q.p); },
    close(m, f) { ports.get(m.pid)?.drop(f.ctx); },
    gone(m) { for (const q of [...ports.values()]) if (q.peers.has(m.ctx)) q.drop(m.ctx); },
    store(m) { changed(m.area, m.changes); },
    ev(m) { fire(m.n, ...m.a); },
    nav(m) {
      const d = { tabId: m.tab.id, url: m.tab.url, frameId: 0, parentFrameId: -1, timeStamp: Date.now() };
      if (m.step === 0) { fire('webNavigation.onBeforeNavigate', d); fire('tabs.onUpdated', m.tab.id, { status: 'loading' }, m.tab); }
      if (m.step === 2) { fire('webNavigation.onCommitted', { ...d, transitionType: 'link', transitionQualifiers: [] }); fire('tabs.onUpdated', m.tab.id, { status: 'loading', url: m.tab.url }, m.tab); }
      if (m.step === 3) { fire('webNavigation.onDOMContentLoaded', d); fire('webNavigation.onCompleted', d); fire('tabs.onUpdated', m.tab.id, { status: 'complete' }, m.tab); }
      if (m.step === 9) fire('tabs.onUpdated', m.tab.id, { title: m.tab.title }, m.tab);
    },
    menu(m) { const i = menus.get(m.info.menuItemId); i?.onclick?.(m.info, m.tab); fire('menus.onClicked', m.info, m.tab); },
  };
  let alive = true;
  const poll = async () => {
    while (alive) {
      let list;
      try { list = await host('poll'); } catch { return; }
      for (const x of list ?? []) try { handle[x.m.t]?.(x.m, x.f); } catch (e) { console.error(e); }
    }
  };
  addEventListener('pagehide', () => { alive = false; host('bye').catch(none); });
  addEventListener('pageshow', e => { if (e.persisted) { alive = true; poll(); } });

  // ---- 保存
  const areaEvents = {};
  const changed = (area, changes) => {
    fire('storage.onChanged', changes, area);
    Channel.fire(areaEvents[area], changes);
  };
  const area = name => {
    areaEvents[name] = new Channel();
    const announce = (old, now) => {
      const c = {};
      for (const k of new Set([...Object.keys(old), ...Object.keys(now)])) {
        if (J(old[k]) === J(now[k])) continue;
        c[k] = {};
        if (k in old) c[k].oldValue = old[k];
        if (k in now) c[k].newValue = now[k];
      }
      if (!Object.keys(c).length) return;
      changed(name, c);
      post({ group: 'all' }, { t: 'store', area: name, changes: c });
    };
    const o = wrap({
      async get(q) {
        if (typeof q === 'string') return host('storage.get', { area: name, keys: [q] });
        if (Array.isArray(q)) return host('storage.get', { area: name, keys: q });
        if (q == null) return host('storage.get', { area: name });
        return { ...q, ...await host('storage.get', { area: name, keys: Object.keys(q) }) };
      },
      async set(o) {
        const list = Object.entries(o).map(([k, v]) => [k, J(v)]).filter(x => x[1] !== undefined);
        const old = await host('storage.set', { area: name, list });
        announce(old, Object.fromEntries(list.map(([k, v]) => [k, JSON.parse(v)])));
      },
      async remove(k) { announce(await host('storage.remove', { area: name, keys: [].concat(k) }), {}); },
      async clear() { announce(await host('storage.remove', { area: name }), {}); },
      async getKeys() { return Object.keys(await host('storage.get', { area: name })); },
      async getBytesInUse() { return 0; },
      async setAccessLevel() {},
    });
    o.onChanged = areaEvents[name];
    return o;
  };

  // ---- 翻訳
  const lower = {};
  for (const m of K.messages) for (const k in m) lower[k.toLowerCase()] ??= m[k];
  const getMessage = (key, subs) => {
    const s = String(key).toLowerCase();
    if (s === '@@extension_id') return K.uuid;
    if (s === '@@ui_locale') return K.lang;
    if (s === '@@bidi_dir') return 'ltr';
    if (s === '@@bidi_reversed_dir') return 'rtl';
    if (s === '@@bidi_start_edge') return 'left';
    if (s === '@@bidi_end_edge') return 'right';
    const m = lower[s];
    if (!m) return '';
    const v = subs == null ? [] : [].concat(subs), hold = {};
    for (const k in m.placeholders ?? {}) hold[k.toLowerCase()] = m.placeholders[k].content;
    const nums = t => t.replace(/\$(\d)/g, (_, i) => v[i - 1] ?? '');
    return m.message.replace(/\$([\w@]+)\$|\$(\d)|\$\$/g, (x, n, d) => n ? (n.toLowerCase() in hold ? nums(hold[n.toLowerCase()]) : x) : d ? v[d - 1] ?? '' : '$');
  };
  const localize = x => typeof x === 'string' ? x.replace(/__MSG_([\w@]+)__/g, (_, k) => getMessage(k))
    : Array.isArray(x) ? x.map(localize)
    : x && typeof x === 'object' ? Object.fromEntries(Object.entries(x).map(([k, v]) => [k, localize(v)])) : x;
  const manifest = localize(M);

  // ---- API
  const getURL = p => base + String(p ?? '').replace(/^\//, '');
  const full = u => u == null ? u : new URL(u, location.protocol === 'moz-extension:' ? location.href : base).href;
  const matcher = p => {
    if (p === '<all_urls>') return /^(https?|file|ftp):/;
    const m = /^(\*|[\w-]+):\/\/(\*|(?:\*\.)?[^/*]*)(\/.*)$/.exec(p);
    if (!m) return /^(?!)/;
    const q = s => s.replace(/[.+?^${}()|[\]\\]/g, '\\$&');
    const h = m[2] === '*' ? '[^/]*' : m[2].startsWith('*.') ? '(?:[^/]+\\.)?' + q(m[2].slice(2)) : q(m[2]);
    return new RegExp('^' + (m[1] === '*' ? 'https?' : m[1]) + '://' + h + (m[2] === '*' ? '' : '(?::\\d+)?') + q(m[3]).replace(/\*/g, '.*') + '$');
  };
  const list = () => host('tabs.list');
  const query = async (q = {}) => {
    const url = q.url && [].concat(q.url).map(matcher);
    return (await list()).filter(t => {
      if ((q.currentWindow || q.lastFocusedWindow || q.windowId === -2) && !t.focused) return false;
      if (q.windowId > 0 && t.windowId !== q.windowId) return false;
      for (const k of ['active', 'highlighted', 'status', 'index', 'title', 'pinned', 'incognito']) if (q[k] !== undefined && t[k] !== q[k]) return false;
      return !url || url.some(r => r.test(t.url ?? ''));
    });
  };
  const tabOf = async id => {
    const l = await list(), t = id == null ? l.find(t => t.active && t.focused) : l.find(t => t.id === id);
    if (!t) throw new Error('Invalid tab ID: ' + id);
    return t;
  };
  const run = async (tab, code, call, main) => host('exec', { tab: (await tabOf(tab)).id, code, call, main });
  const files = l => Promise.all([].concat(l).map(async f => { const r = await fetch(getURL(f)); if (!r.ok) throw new Error('Could not load ' + f); return r.text(); }));
  const addCss = css => `(m=>{const s=new CSSStyleSheet();s.replaceSync(${J(css)});m.set(${J(css)},s);document.adoptedStyleSheets=[...document.adoptedStyleSheets,s]})(globalThis.__kagariCss??=new Map())`;
  const cutCss = css => `(s=>{document.adoptedStyleSheets=[...document.adoptedStyleSheets].filter(x=>x!==s)})(globalThis.__kagariCss?.get(${J(css)}))`;
  const split = (a, b) => typeof a === 'object' && a !== null ? [null, a] : [a, b ?? {}];
  const cssOf = async d => d.css ?? d.code ?? (await files(d.files ?? d.file)).join('\n');

  Object.assign(runtime, wrap({
    sendMessage: (a, b) => ask({ group: 'page' }, b !== undefined && typeof a === 'string' ? b : a),
    openOptionsPage: () => host('options'),
    getPlatformInfo: () => ({ os: 'linux', arch: 'x86-64', nacl_arch: 'x86-64' }),
    getBrowserInfo: () => ({ name: 'Firefox', vendor: 'Mozilla', version: '140.0', buildID: '20250101000000' }),
    getBackgroundPage: () => null, getContexts: () => [], setUninstallURL: none, requestUpdateCheck: () => ({ status: 'no_update' }),
    sendNativeMessage: () => { throw new Error('kagari does not support native messaging'); },
  }), {
    getManifest: () => manifest, getURL,
    reload: () => { host('reload'); },
    connect: (a, b) => connect({ group: 'page' }, (typeof a === 'object' ? a : b)?.name),
    connectNative: () => { throw new Error('kagari does not support native messaging'); },
    onMessage: ev('runtime.onMessage'), onConnect: ev('runtime.onConnect'), onInstalled: ev('runtime.onInstalled'), onStartup: ev('runtime.onStartup'),
    onSuspend: new Channel(), onUpdateAvailable: new Channel(), onMessageExternal: new Channel(), onConnectExternal: new Channel(),
    PlatformOs: { LINUX: 'linux', MAC: 'mac', WIN: 'win', ANDROID: 'android' }, OnInstalledReason: { INSTALL: 'install', UPDATE: 'update' }, ContextType: {},
  });
  const api = {
    runtime,
    i18n: { getMessage, getUILanguage: () => K.lang, ...wrap({ getAcceptLanguages: () => [...navigator.languages], detectLanguage: () => ({ isReliable: false, languages: [] }) }) },
    storage: { local: area('local'), sync: area('sync'), session: area('session'), managed: { get: both(() => ({})), onChanged: new Channel() }, onChanged: ev('storage.onChanged') },
    extension: { getURL, inIncognitoContext: false, getBackgroundPage: () => K.background && location.pathname === K.background ? window : null, getViews: () => page ? [window] : [], ...wrap({ isAllowedIncognitoAccess: () => false, isAllowedFileSchemeAccess: () => false }) },
  };
  if (page) {
    const names = (n, l) => Object.fromEntries(l.map(e => [e, ev(n + '.' + e)]));
    const deaf = l => Object.fromEntries(l.map(e => [e, new Channel()]));
    const winOf = (l, id) => ({ id, focused: l.some(t => t.windowId === id && t.focused), type: 'normal', state: 'normal', incognito: false, alwaysOnTop: false, tabs: l.filter(t => t.windowId === id) });
    const wins = async () => { const l = await list(); return [...new Set(l.map(t => t.windowId))].map(id => winOf(l, id)); };
    const front = async () => { const w = await wins(); return w.find(w => w.focused) ?? w[0]; };
    api.tabs = { ...wrap({
      query, get: tabOf, getCurrent: () => K.self === undefined ? list().then(l => l.find(t => t.url === location.href)) : undefined,
      create: o => host('tabs.create', { url: full(o?.url), active: o?.active !== false }),
      async update(a, b) { const [id, o] = split(a, b), t = await tabOf(id); await host('tabs.update', { tab: t.id, url: full(o.url), active: !!(o.active || o.highlighted) }); return tabOf(t.id); },
      async remove(ids) { for (const tab of [].concat(ids)) await host('tabs.remove', { tab }); },
      async reload(id) { await host('tabs.reload', { tab: (await tabOf(typeof id === 'number' ? id : null)).id }); },
      async sendMessage(tab, msg, o) { return ask({ tab, frame: o?.frameId }, msg); },
      async executeScript(a, b) { const [id, d] = split(a, b); return [await run(id, d.code ?? (await files(d.file)).join('\n;'))]; },
      async insertCSS(a, b) { const [id, d] = split(a, b); await run(id, addCss(await cssOf(d))); },
      async removeCSS(a, b) { const [id, d] = split(a, b); await run(id, cutCss(await cssOf(d))); },
      captureVisibleTab: () => host('capture'), captureTab: () => host('capture'),
      async detectLanguage(id) { return (await run(typeof id === 'number' ? id : null, 'document.documentElement.lang')) || 'und'; },
      async getZoom() { return 1; }, setZoom: none, move: none, highlight: none,
    }), connect: (tab, o) => connect({ tab, frame: o?.frameId }, o?.name), TAB_ID_NONE: -1,
      ...names('tabs', ['onCreated', 'onUpdated', 'onActivated', 'onRemoved']), ...deaf(['onReplaced', 'onMoved', 'onAttached', 'onDetached', 'onHighlighted', 'onZoomChange']) };
    api.windows = { ...wrap({ getAll: wins, getCurrent: front, getLastFocused: front,
      async get(id) { const w = (await wins()).find(w => w.id === id); if (!w) throw new Error('Invalid window ID: ' + id); return w; },
      async create(o) { const t = await host('tabs.create', { url: full([].concat(o?.url ?? [])[0]), active: true, window: true }); return { id: t.windowId, focused: true, type: 'normal', tabs: [t] }; },
      update: front, remove: none }), WINDOW_ID_NONE: -1, WINDOW_ID_CURRENT: -2, ...names('windows', ['onFocusChanged']), ...deaf(['onCreated', 'onRemoved']) };
    const target = d => d.target?.tabId;
    const reg = [];
    const register = l => host('scripts', { list: reg.splice(0, reg.length, ...reg.filter(r => !l.some(x => x.id && x.id === r.id)), ...l) && reg });
    api.scripting = wrap({
      async executeScript(d) {
        const main = d.world === 'MAIN';
        const result = d.func ? await run(target(d), `return await (${d.func})(...${J(d.args ?? [])})`, true, main) : await run(target(d), (await files(d.files)).join('\n;'), false, main);
        return [{ frameId: 0, result }];
      },
      async insertCSS(d) { await run(target(d), addCss(await cssOf(d))); },
      async removeCSS(d) { await run(target(d), cutCss(await cssOf(d))); },
      registerContentScripts: l => register(l), updateContentScripts: l => register(l), getRegisteredContentScripts: () => [...reg],
      unregisterContentScripts: f => { const keep = f?.ids ? reg.filter(r => !f.ids.includes(r.id)) : []; reg.splice(0, reg.length, ...keep); return host('scripts', { list: reg }); },
    });
    api.contentScripts = { async register(o) {
      const id = rnd();
      await register([{ id, matches: o.matches, excludeMatches: o.excludeMatches, allFrames: o.allFrames, runAt: o.runAt,
        js: (o.js ?? []).map(x => x.file).filter(Boolean), css: (o.css ?? []).map(x => x.file).filter(Boolean),
        code: (o.js ?? []).map(x => x.code).filter(Boolean).join('\n;'), style: (o.css ?? []).map(x => x.code).filter(Boolean).join('\n') }]);
      return { unregister: () => api.scripting.unregisterContentScripts({ ids: [id] }) };
    } };
    const act = { title: manifest.action?.default_title ?? manifest.browser_action?.default_title ?? manifest.name, text: '', popup: '' };
    const set = (k, f) => both(d => { const v = f(d); if (d?.tabId == null) act[k] = v; return host('action', { tab: d?.tabId, [k]: v }); });
    api.action = api.browserAction = api.pageAction = { ...wrap({
      getTitle: () => act.title, getBadgeText: () => act.text, getPopup: () => act.popup, setIcon: none, setBadgeBackgroundColor: none, setBadgeTextColor: none,
      getBadgeBackgroundColor: () => [0, 0, 0, 255], getBadgeTextColor: () => [255, 255, 255, 255], enable: none, disable: none, isEnabled: () => true, show: none, hide: none, isShown: () => true,
      getUserSettings: () => ({ isOnToolbar: false }), openPopup: () => host('popup'),
    }), setTitle: set('title', d => d?.title ?? ''), setBadgeText: set('text', d => String(d?.text ?? '')), setPopup: set('popup', d => d?.popup ? full(d.popup) : ''), onClicked: ev('action.onClicked') };
    // shortcut: 予定は kagari の終了で消える。毎回起動時に作り直さない拡張機能が出たら保存する
    const clocks = new Map();
    const arm = c => { c.timer = setTimeout(() => { const { timer, ...x } = c; if (c.periodInMinutes) { c.scheduledTime = Date.now() + c.periodInMinutes * 6e4; arm(c); } else clocks.delete(c.name); fire('alarms.onAlarm', x); }, Math.min(2 ** 31 - 1, Math.max(0, c.scheduledTime - Date.now()))); };
    const bare = c => { if (!c) return; const { timer, ...x } = c; return x; };
    const cut = n => { clearTimeout(clocks.get(n)?.timer); return clocks.delete(n); };
    api.alarms = { ...wrap({
      create(n, o) { if (typeof n === 'object') { o = n; n = ''; } cut(n); const c = { name: n, scheduledTime: o.when ?? Date.now() + (o.delayInMinutes ?? o.periodInMinutes ?? 0) * 6e4, periodInMinutes: o.periodInMinutes }; clocks.set(n, c); arm(c); },
      get: (n = '') => bare(clocks.get(n)), getAll: () => [...clocks.values()].map(bare), clear: (n = '') => cut(n), clearAll: () => { [...clocks.keys()].forEach(cut); return true; } }), onAlarm: ev('alarms.onAlarm') };
    var menus = new Map();
    const push = () => host('menus', { list: [...menus.values()].filter(m => m.type !== 'separator' && m.visible !== false && ![...menus.values()].some(x => x.parentId === m.id)).map(m => ({ id: String(m.id), title: m.title ?? '', contexts: m.contexts ?? ['page'] })) });
    api.menus = api.contextMenus = { ...wrap({ update(id, o) { Object.assign(menus.get(id) ?? {}, o); return push(); }, remove(id) { menus.delete(id); return push(); }, removeAll() { menus.clear(); return push(); }, refresh: none }),
      create(o, cb) { const id = o.id ?? rnd(); menus.set(id, { ...o, id }); push().then(() => cb?.()); return id; }, onClicked: ev('menus.onClicked'), ContextType: {}, ItemType: {}, ACTION_MENU_TOP_LEVEL_LIMIT: 6, ...deaf(['onShown', 'onHidden']) };
    const save = async o => {
      if (/^(blob|data):/.test(o.url)) { // 作った内容はこのページからしか読めないので、ここで保存を始める
        const e = document.createElement('a'); e.href = o.url; e.download = (o.filename ?? 'download').split('/').pop(); e.click();
      } else await host('download', { url: full(o.url), name: (o.filename ?? '').split('/').pop() });
      return 1;
    };
    api.downloads = { ...wrap({ download: save, search: () => [], cancel: none, erase: () => [], open: none, show: none, showDefaultFolder: none, removeFile: none, pause: none, resume: none }), ...deaf(['onCreated', 'onChanged', 'onErased']), State: {}, InterruptReason: {} };
    api.notifications = { ...wrap({ async create(id, o) { if (typeof id === 'object') { o = id; id = rnd(); } await host('notify', { id, title: o.title ?? manifest.name, body: o.message ?? '' }); return id; }, clear: () => true, getAll: () => ({}), update: () => true }), ...deaf(['onClicked', 'onClosed', 'onButtonClicked', 'onShown']) };
    const declared = [...(M.permissions ?? []), ...(M.host_permissions ?? [])];
    const isHost = p => p.includes(':') || p === '<all_urls>';
    const has = o => (o?.permissions ?? []).every(p => declared.includes(p)) && (o?.origins ?? []).every(p => declared.includes(p) || declared.includes('<all_urls>') || declared.includes('*://*/*'));
    api.permissions = { ...wrap({ contains: has, request: has, remove: () => false, getAll: () => ({ permissions: declared.filter(p => !isHost(p)), origins: declared.filter(isHost) }) }), ...deaf(['onAdded', 'onRemoved']) };
    api.commands = { ...wrap({ getAll: () => Object.entries(manifest.commands ?? {}).map(([name, c]) => ({ name, description: c.description, shortcut: '' })), update: none, reset: none }), ...deaf(['onCommand', 'onChanged']) };
    api.webNavigation = { ...wrap({ getFrame: async d => ({ frameId: 0, parentFrameId: -1, url: (await tabOf(d.tabId)).url }), getAllFrames: async d => [{ frameId: 0, parentFrameId: -1, tabId: d.tabId, url: (await tabOf(d.tabId)).url }] }),
      ...names('webNavigation', ['onBeforeNavigate', 'onCommitted', 'onDOMContentLoaded', 'onCompleted']), ...deaf(['onErrorOccurred', 'onCreatedNavigationTarget', 'onHistoryStateUpdated', 'onReferenceFragmentUpdated', 'onTabReplaced']) };
    // WebKit には通信に割り込む手段がない。登録はできるが、呼ばれることはない
    api.webRequest = { ...deaf(['onBeforeRequest', 'onBeforeSendHeaders', 'onSendHeaders', 'onHeadersReceived', 'onAuthRequired', 'onResponseStarted', 'onBeforeRedirect', 'onCompleted', 'onErrorOccurred']), handlerBehaviorChanged: both(none), MAX_HANDLER_BEHAVIOR_CHANGED_CALLS_PER_10_MINUTES: 20,
      ResourceType: Object.fromEntries(['main_frame', 'sub_frame', 'stylesheet', 'script', 'image', 'font', 'object', 'xmlhttprequest', 'ping', 'csp_report', 'media', 'websocket', 'other'].map(t => [t.toUpperCase(), t])),
      OnBeforeRequestOptions: { BLOCKING: 'blocking', REQUEST_BODY: 'requestBody' }, OnBeforeSendHeadersOptions: { REQUEST_HEADERS: 'requestHeaders', BLOCKING: 'blocking' }, OnHeadersReceivedOptions: { BLOCKING: 'blocking', RESPONSE_HEADERS: 'responseHeaders' } };
    api.declarativeNetRequest = { ...wrap({ updateDynamicRules: none, updateSessionRules: none, updateEnabledRulesets: none, getDynamicRules: () => [], getSessionRules: () => [], getEnabledRulesets: () => [], getAvailableStaticRuleCount: () => 0, isRegexSupported: () => ({ isSupported: false }) }),
      MAX_NUMBER_OF_DYNAMIC_RULES: 5000, MAX_NUMBER_OF_SESSION_RULES: 5000, ResourceType: {}, RuleActionType: {}, HeaderOperation: {}, RequestMethod: {}, DomainType: {} };
    if (M.sidebar_action) api.sidebarAction = wrap({ open: none, close: none, toggle: none, isOpen: () => false, getPanel: () => '', setPanel: none, getTitle: () => '', setTitle: none, setIcon: none });
    api.cookies = { ...wrap({ get: () => null, getAll: () => [], set: () => { throw new Error('kagari does not support cookies.set'); }, remove: () => null, getAllCookieStores: () => [{ id: 'firefox-default', tabIds: [], incognito: false }] }), ...deaf(['onChanged']) };
    const setting = () => ({ ...wrap({ get: () => ({ value: undefined, levelOfControl: 'not_controllable' }), set: () => false, clear: () => false }), onChange: new Channel() });
    api.privacy = { network: { networkPredictionEnabled: setting(), peerConnectionEnabled: setting(), webRTCIPHandlingPolicy: setting() }, websites: { hyperlinkAuditingEnabled: setting(), cookieConfig: setting(), trackingProtectionMode: setting() }, services: {} };
    const self = { id: K.id, name: manifest.name, shortName: manifest.short_name, version: manifest.version, description: manifest.description, enabled: true, type: 'extension', installType: 'normal', mayDisable: true, permissions: declared, hostPermissions: declared.filter(isHost), optionsUrl: '' };
    api.management = { ...wrap({ getSelf: () => self }), ...deaf(['onInstalled', 'onUninstalled', 'onEnabled', 'onDisabled']) };
    api.theme = { ...wrap({ getCurrent: () => ({ colors: null, images: null, properties: null }) }), ...deaf(['onUpdated']) };
    api.dns = wrap({ resolve: () => { throw new Error('kagari does not support dns.resolve'); } });
    api.idle = { ...wrap({ queryState: () => 'active' }), setDetectionInterval: none, onStateChanged: new Channel() };
    globalThis.importScripts ??= (...l) => { for (const f of l) { const x = new XMLHttpRequest(); x.open('GET', new URL(f, location.href), false); x.send(); (0, eval)(x.responseText); } };
  } else {
    // サイトの CSP は拡張機能のスクリプトも止める。Firefox は止めないので、止められたら代わりに実行する
    if (top) document.addEventListener('error', e => {
      const s = e.target;
      if (!e.isTrusted || s?.localName !== 'script' || !s.src?.startsWith(base) || s.type === 'module') return;
      e.stopImmediatePropagation();
      host('inject', { path: new URL(s.src).pathname }).then(() => s.dispatchEvent(new Event('load')), x => console.error(x));
    }, true);
    globalThis.cloneInto ??= x => x;
    globalThis.exportFunction ??= (f, o, d) => { if (d?.defineAs) o[d.defineAs] = f; return f; };
  }
  for (const n of ['browser', 'chrome']) Object.defineProperty(globalThis, n, { value: api, writable: true, configurable: true, enumerable: true });
  poll();

  if (page && K.background && location.pathname === K.background) {
    addEventListener('load', () => setTimeout(() => {
      host('ready').then(reason => reason ? fire('runtime.onInstalled', { reason, temporary: false }) : fire('runtime.onStartup'));
    }));
  } else if (page && top) {
    const size = () => { const b = document.body; if (!b) return; const r = b.getBoundingClientRect(), s = getComputedStyle(b); host('size', { w: Math.ceil(Math.max(r.width, b.scrollWidth) + parseFloat(s.marginLeft) + parseFloat(s.marginRight)), h: Math.ceil(Math.max(r.height, b.scrollHeight) + parseFloat(s.marginTop) + parseFloat(s.marginBottom)) }).catch(none); };
    addEventListener('load', () => { size(); new ResizeObserver(size).observe(document.body); });
  }
}
