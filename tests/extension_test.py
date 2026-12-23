"""拡張機能の動作を、本物のブラウザで確かめる。画面 (Wayland か X11) が必要。
使い方: python3 tests/extension_test.py build/kagari
普段のデータと D-Bus には触れず、確認が済むとブラウザを閉じる。"""
import http.server, json, os, subprocess, sys, tempfile, threading, time

exe = os.path.abspath(sys.argv[1])
got, done, leaked = {}, threading.Event(), []

class Site(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, body, kind="text/html; charset=utf-8"):
        self.send_response(200)
        if self.path == "/page": self.send_header("Content-Security-Policy", "script-src 'unsafe-inline'")
        self.send_header("Content-Type", kind); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        if self.path == "/plain": return self.reply(b"no cors header", "text/plain")
        if self.path == "/page": return self.reply(PAGE.encode())
        if self.path == "/frame": return self.reply(b"<!doctype html><title>frame</title>inner")
        self.reply(b"<!doctype html><title>other</title>")
    def do_POST(self):
        got.update(json.loads(self.rfile.read(int(self.headers["Content-Length"])))); self.reply(b"ok")
        if "end" in got: done.set()

PAGE = """<!doctype html><title>page</title><p id=p>hello</p><iframe src=/frame></iframe>
<script>addEventListener('load',()=>setTimeout(()=>{document.documentElement.dataset.leak=typeof browser+','+typeof chrome},300))</script>"""

MANIFEST = {
    "manifest_version": 2, "name": "__MSG_name__", "version": "1.2", "default_locale": "en",
    "browser_specific_settings": {"gecko": {"id": "test@kagari"}},
    "permissions": ["tabs", "storage", "alarms", "http://127.0.0.1/*"],
    "background": {"scripts": ["bg.js"]},
    "content_scripts": [{"matches": ["http://127.0.0.1/*"], "js": ["cs.js"], "css": ["cs.css"], "all_frames": True, "run_at": "document_end"}],
}
BG = r"""
const report = o => fetch('http://127.0.0.1:PORT/report', {method: 'POST', body: JSON.stringify(o)});
const seen = [], frames = [];
browser.storage.onChanged.addListener((c, area) => seen.push([area, c]));
browser.tabs.onUpdated.addListener((id, c, tab) => { if (c.status === 'complete') globalThis.updated = tab.url; });
browser.runtime.onInstalled.addListener(d => { globalThis.installed = d.reason; });
browser.runtime.onStartup.addListener(() => { globalThis.installed = 'startup'; });
browser.runtime.onMessage.addListener((m, sender, respond) => {
  if (m.q === 'promise') return Promise.resolve({a: m.n + 1, tab: sender.tab.id > 0, frame: sender.frameId});
  if (m.q === 'callback') { setTimeout(() => respond('late'), 50); return true; }
  if (m.q === 'throw') return Promise.reject(new Error('boom'));
  if (m.q === 'frame') frames.push(sender.frameId);
  if (m.q === 'go') main(sender.tab.id, m.r).catch(e => report({error: String(e) + e.stack, end: 1}));
});
browser.runtime.onConnect.addListener(p => p.onMessage.addListener(m => { p.postMessage({echo: m, name: p.name}); if (m === 'bye') p.disconnect(); }));
const no = async p => { try { await p; return 'allowed'; } catch (e) { return e.message; } };
async function main(tab, r) {
  await browser.storage.local.set({a: 1, 'キー/..': {b: [1, '"\u2028\n']}});
  await browser.storage.local.set({a: 2});
  r.stored = await browser.storage.local.get({a: 0, zzz: 'default'});
  r.weird = (await browser.storage.local.get('キー/..'))['キー/..'];
  await browser.storage.local.remove('a');
  r.left = Object.keys(await browser.storage.local.get());
  r.changes = seen.map(x => JSON.stringify(x[1].a));
  r.query = (await browser.tabs.query({active: true, url: 'http://127.0.0.1/*'})).map(t => t.title);
  r.exec = await browser.tabs.executeScript(tab, {code: 'document.title + "!" + typeof browser.runtime.id'});
  r.func = (await browser.scripting.executeScript({target: {tabId: tab}, func: async (x) => { await 0; return x * 2; }, args: [21]}))[0].result;
  await browser.tabs.insertCSS(tab, {code: '#p{letter-spacing:7px}'});
  r.css = await browser.tabs.executeScript(tab, {code: 'getComputedStyle(p).letterSpacing + getComputedStyle(p).color'});
  r.leak = await browser.tabs.executeScript(tab, {code: 'document.documentElement.dataset.leak'});
  r.toTab = await browser.tabs.sendMessage(tab, 'ping', {frameId: 0});
  r.cors = await (await fetch('http://127.0.0.1:PORT/plain')).text();
  r.name = browser.runtime.getManifest().name + browser.i18n.getMessage('hi', ['x']);
  r.legacy = await new Promise(ok => chrome.storage.local.get('nothing', ok));
  r.frames = frames.map(f => f === 0 ? 'top' : 'sub').sort();
  r.installed = globalThis.installed; r.updated = globalThis.updated?.split('/').pop();
  r.alarm = await new Promise(ok => { browser.alarms.onAlarm.addListener(a => ok(a.name)); browser.alarms.create('x', {when: Date.now() + 50}); });
  const t = await browser.tabs.create({url: 'http://localhost:PORT/other', active: false});
  await new Promise(ok => setTimeout(ok, 1500));
  r.outside = await no(browser.tabs.executeScript(t.id, {code: '1'}));
  r.file = await no(browser.tabs.create({url: 'file:///etc/passwd'}));
  r.eval = await no((async () => (0, eval)('1'))()) === 'allowed' ? 'allowed' : 'blocked';
  r.traversal = await no(fetch(browser.runtime.getURL('%2e%2e/%2e%2e/%2e%2e/secret')).then(x => x.text()));
  r.link = await no(fetch(browser.runtime.getURL('link.txt')).then(x => x.text()));
  await browser.tabs.remove(t.id);
  r.end = 1; report(r);
}
"""
CS = r"""
browser.runtime.sendMessage({q: 'frame'}).catch(() => {});
browser.runtime.onMessage.addListener(m => Promise.resolve(m + ' pong'));
if (window === top) (async () => {
  const r = {};
  r.promise = await browser.runtime.sendMessage({q: 'promise', n: 1});
  r.callback = await new Promise(ok => chrome.runtime.sendMessage({q: 'callback'}, ok));
  try { await browser.runtime.sendMessage({q: 'throw'}); } catch (e) { r.thrown = e.message; }
  const p = browser.runtime.connect({name: 'line'}); const back = [];
  p.onMessage.addListener(m => back.push(m));
  const closed = new Promise(ok => p.onDisconnect.addListener(() => ok(true)));
  p.postMessage(1); p.postMessage('bye'); r.closed = await closed; r.port = back;
  r.noTabs = typeof browser.tabs;
  const s = document.createElement('script'); s.src = browser.runtime.getURL('in.js');
  await new Promise(ok => { s.onload = ok; document.head.append(s); }); r.injected = document.documentElement.dataset.injected;
  await new Promise(ok => setTimeout(ok, 800));
  browser.runtime.sendMessage({q: 'go', r});
})();
"""
WANT = {
    "promise": {"a": 2, "tab": True, "frame": 0}, "callback": "late", "thrown": "boom", "closed": True,
    "port": [{"echo": 1, "name": "line"}, {"echo": "bye", "name": "line"}], "noTabs": "undefined", "injected": "undefined",
    "stored": {"a": 2, "zzz": "default"}, "weird": {"b": [1, '"\u2028\n']}, "left": ["キー/.."],
    "changes": ['{"newValue":1}', '{"oldValue":1,"newValue":2}', '{"oldValue":2}'],
    "query": ["page"], "exec": ["page!string"], "func": 42, "css": ["7pxrgb(1, 2, 3)"], "leak": ["undefined,undefined"], "toTab": "ping pong",
    "cors": "no cors header", "name": "試験こんにちは x", "legacy": {}, "frames": ["sub", "top"], "installed": "startup", "updated": "page", "alarm": "x",
    "outside": "Missing host permission for the tab", "file": "Illegal URL", "eval": "blocked",
}

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Site)
port = str(server.server_port)
threading.Thread(target=server.serve_forever, daemon=True).start()
with tempfile.TemporaryDirectory() as t:
    pkg = f"{t}/data/kagari/extensions/0f0e0d0c-0b0a-4908-8706-050403020100/pkg"
    for lang, name, hi in (("en", "test", "hello $1"), ("ja", "試験", "こんにちは $WHO$")):
        os.makedirs(f"{pkg}/_locales/{lang}")
        json.dump({"name": {"message": name}, "Hi": {"message": hi, "placeholders": {"who": {"content": "$1"}}}}, open(f"{pkg}/_locales/{lang}/messages.json", "w"))
    open(f"{pkg}/manifest.json", "w").write("// 注釈\n" + json.dumps(MANIFEST))
    open(f"{pkg}/bg.js", "w").write(BG.replace("PORT", port))
    open(f"{pkg}/cs.js", "w").write(CS)
    open(f"{pkg}/in.js", "w").write("document.documentElement.dataset.injected = typeof browser")
    open(f"{pkg}/cs.css", "w").write("#p{color:rgb(1,2,3)}")
    open(f"{t}/data/kagari/secret", "w").write("SECRET"); os.symlink(f"{t}/data/kagari/secret", f"{pkg}/link.txt")
    run = f"{t}/run"; os.makedirs(run, 0o700); os.makedirs(f"{t}/config"); os.makedirs(f"{t}/cache")
    open(f"{t}/bus.conf", "w").write('<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd"><busconfig><type>session</type><listen>unix:tmpdir=/tmp</listen><policy context="default"><allow send_destination="*" eavesdrop="true"/><allow eavesdrop="true"/><allow own="*"/></policy></busconfig>')
    env = dict(os.environ, XDG_DATA_HOME=f"{t}/data", XDG_CONFIG_HOME=f"{t}/config", XDG_CACHE_HOME=f"{t}/cache", XDG_RUNTIME_DIR=run, GTK_A11Y="none", GSETTINGS_BACKEND="memory", GIO_USE_VFS="local")
    if "/" not in env.get("WAYLAND_DISPLAY", "/"): env["WAYLAND_DISPLAY"] = os.environ["XDG_RUNTIME_DIR"] + "/" + env["WAYLAND_DISPLAY"]
    p = subprocess.Popen(["dbus-run-session", f"--config-file={t}/bus.conf", "--", exe, f"http://127.0.0.1:{port}/page"], env=env, start_new_session=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    done.wait(25)
    os.killpg(p.pid, 15)
    out = p.communicate(timeout=10)[0]
    time.sleep(.3)

bad = 0
for k, v in WANT.items():
    if got.get(k) != v: bad += 1; print(f"NG    {k}\n  期待 {v}\n  実際 {got.get(k)}")
    else: print("ok   ", k)
for k in ("traversal", "link"):
    if k not in got or "SECRET" in str(got[k]) or got[k] == "allowed": bad += 1; print("NG    外のファイルを読めてしまう:", k, got.get(k))
    else: print("ok   ", k)
if "error" in got: print(got["error"])
if bad: print(out[-3000:])
sys.exit(bad > 0)
