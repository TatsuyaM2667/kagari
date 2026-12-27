"""Firefox アカウントのログインと同期を、本物のブラウザと手元の代役サーバーで確かめる。
画面 (Wayland か X11) と Python の cryptography が必要。本物の Mozilla のサーバーには接続しない。
使い方: python3 tests/sync_test.py build/kagari"""
import base64, hashlib, hmac, http.server, json, os, re, signal, subprocess, sys, tempfile, threading, time, urllib.parse
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

exe = os.path.abspath(sys.argv[1])
SCOPE = "https://identity.mozilla.com/apps/oldsync"
u64 = lambda b: base64.urlsafe_b64encode(b).rstrip(b"=").decode()
unu = lambda s: base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
s64 = lambda b: base64.b64encode(b).decode()
MASTER, DEFAULT, HAWK = os.urandom(64), os.urandom(64), "hawk-secret-key"
bad = []
def check(name, ok, extra=""):
    print("ok   " if ok else "NG   ", name, "" if ok else extra)
    if not ok: bad.append(name)

# --- 記録の暗号化 (kagari とは別に実装したもの)
def seal(o, k=DEFAULT):
    p = json.dumps(o, ensure_ascii=False).encode(); n = 16 - len(p) % 16; p += bytes([n]) * n
    iv = os.urandom(16); e = Cipher(algorithms.AES(k[:32]), modes.CBC(iv)).encryptor(); ct = s64(e.update(p) + e.finalize())
    return json.dumps({"ciphertext": ct, "IV": s64(iv), "hmac": hmac.new(k[32:], ct.encode(), hashlib.sha256).hexdigest()})
def unseal(payload, k=DEFAULT):
    p = json.loads(payload); assert hmac.new(k[32:], p["ciphertext"].encode(), hashlib.sha256).hexdigest() == p["hmac"]
    d = Cipher(algorithms.AES(k[:32]), modes.CBC(base64.b64decode(p["IV"]))).decryptor()
    b = d.update(base64.b64decode(p["ciphertext"])) + d.finalize(); return json.loads(b[:-b[-1]])

lock, store, clock = threading.RLock(), {}, [1_700_000_000.00]
def tick(): clock[0] = round(clock[0] + 1, 2); return clock[0]
def write(col, i, payload):
    store.setdefault(col, {})[i] = {"id": i, "modified": tick(), "payload": payload}
def modified(col): return max((r["modified"] for r in store.get(col, {}).values()), default=0)
def clear(col): return {i: unseal(r["payload"]) for i, r in store.get(col, {}).items()}
seen = {"hawk_bad": [], "auth": {}, "posts": [], "syncs": 0, "page": None}

class Fake(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, o, code=200, kind="application/json", **h):
        b = o.encode() if isinstance(o, str) else json.dumps(o).encode()
        self.send_response(code); self.send_header("Content-Type", kind); self.send_header("Content-Length", str(len(b)))
        for k, v in h.items(): self.send_header(k.replace("_", "-"), v)
        self.end_headers(); self.wfile.write(b)
    def handle_any(self):
        n = int(self.headers.get("Content-Length") or 0); body = self.rfile.read(n) if n else b""
        path, _, query = self.path.partition("?"); q = dict(urllib.parse.parse_qsl(query))
        with lock:
            if path == "/authorization":
                seen["auth"] = q
                return self.reply(LOGIN.replace("STATE", q.get("state", "")), kind="text/html; charset=utf-8")
            if path == "/result": seen["page"] = json.loads(body); return self.reply({})
            if path == "/v1/oauth/token": return self.token(json.loads(body))
            if path == "/v1/account/device":
                seen["device"] = (self.headers["Authorization"], json.loads(body)); return self.reply({"id": "dev1"})
            if path == "/1.0/sync/1.5":
                ok = self.headers["Authorization"] == "Bearer access" and self.headers["X-KeyID"] == "1700-kid"
                seen["syncs"] += 1
                return self.reply({"id": "hid", "key": HAWK, "api_endpoint": f"http://127.0.0.1:{port}/1.5/9", "uid": 9, "duration": 3600}, 200 if ok else 401, X_Timestamp=str(int(time.time()) + 500))
            if path.startswith("/1.5/9/"): return self.storage(path[7:], q, body)
            return self.reply(f"<!doctype html><title>題名 {path}</title>x", kind="text/html; charset=utf-8")
    do_GET = do_POST = do_PUT = handle_any
    def token(self, r):
        if r["grant_type"] == "refresh_token":
            return self.reply({"access_token": "access"}) if r["refresh_token"] == "refresh" else self.reply({}, 400)
        a = seen["auth"]
        ok = r["code"] == "the-code" and u64(hashlib.sha256(r["code_verifier"].encode()).digest()) == a["code_challenge"]
        jwk = json.loads(unu(a["keys_jwk"])); num = lambda s: int.from_bytes(unu(s), "big")
        peer = ec.EllipticCurvePublicNumbers(num(jwk["x"]), num(jwk["y"]), ec.SECP256R1()).public_key()
        mine = ec.generate_private_key(ec.SECP256R1()); pub = mine.public_key().public_numbers()
        z = mine.exchange(ec.ECDH(), peer)
        cek = hashlib.sha256(b"\0\0\0\1" + z + b"\0\0\0\7A256GCM" + b"\0" * 8 + b"\0\0\1\0").digest()
        head = u64(json.dumps({"alg": "ECDH-ES", "enc": "A256GCM", "epk": {"kty": "EC", "crv": "P-256", "x": u64(pub.x.to_bytes(32, "big")), "y": u64(pub.y.to_bytes(32, "big"))}}).encode())
        iv = os.urandom(12); ct = AESGCM(cek).encrypt(iv, json.dumps({SCOPE: {"kty": "oct", "k": u64(MASTER), "kid": "1700-kid", "scope": SCOPE}}).encode(), head.encode())
        self.reply({"access_token": "access", "refresh_token": "refresh", "scope": SCOPE, "keys_jwe": ".".join([head, "", u64(iv), u64(ct[:-16]), u64(ct[-16:])])}, 200 if ok else 400)
    def storage(self, path, q, body):
        h = dict(re.findall(r'(\w+)="([^"]*)"', self.headers.get("Authorization", "")))
        digest = s64(hashlib.sha256(b"hawk.1.payload\napplication/json\n" + body + b"\n").digest()) if body else ""
        norm = "\n".join(["hawk.1.header", h.get("ts", ""), h.get("nonce", ""), self.command, self.path, "127.0.0.1", str(port), digest, "", ""])
        mac = s64(hmac.new(HAWK.encode(), norm.encode(), hashlib.sha256).digest())
        if mac != h.get("mac") or abs(int(h["ts"]) - time.time() - 500) > 60: seen["hawk_bad"].append(self.path)
        if path == "info/collections": return self.reply({c: modified(c) for c in store})
        parts = path.split("/"); col = parts[1]
        since = self.headers.get("X-If-Unmodified-Since")
        if since and float(since) < modified(col): return self.reply("0", 412)
        if self.command == "GET":
            stamp = f"{modified(col):.2f}"
            if len(parts) == 3:
                r = store.get(col, {}).get(parts[2]); return self.reply(r, X_Last_Modified=stamp) if r else self.reply("0", 404)
            rows = [r for r in store.get(col, {}).values() if r["modified"] > float(q.get("newer", 0))]
            at, extra = int(q.get("offset", 0)), {}
            size = min(int(q.get("limit", 1000)), 3)  # 続きの読み込みも試すため、小さく区切る
            if col == "bookmarks" and at + size < len(rows): extra["X_Weave_Next_Offset"] = str(at + size)
            return self.reply(rows[at:at + size] if col == "bookmarks" else rows, X_Last_Modified=stamp, **extra)
        recs = json.loads(body); recs = recs if isinstance(recs, list) else [dict(recs, id=parts[2])]
        seen["posts"].append((col, [r["id"] for r in recs], since))
        t = tick()
        for r in recs: store.setdefault(col, {})[r["id"]] = {"id": r["id"], "modified": t, "payload": r["payload"], "ttl": r.get("ttl")}
        self.reply({"modified": t, "success": [r["id"] for r in recs], "failed": {}}, X_Last_Modified=f"{t:.2f}")

# accounts.firefox.com と同じ手順で、ブラウザと言葉を交わすページ
LOGIN = """<!doctype html><title>login</title><script>
const got={}, tell=(command,data,messageId)=>dispatchEvent(new CustomEvent('WebChannelMessageToChrome',{detail:JSON.stringify({id:'account_updates',message:{command,data,messageId}})}));
addEventListener('WebChannelMessageToContent',e=>{const d=typeof e.detail==='string'?JSON.parse(e.detail):e.detail,m=d.message; got[m.command]=[d.id,m.messageId,m.data];
  if(m.command==='fxaccounts:fxa_status'){ tell('fxaccounts:oauth_login',{code:'stolen',state:'wrong'},'0'); tell('fxaccounts:can_link_account',{email:'a@example.com'},'2'); }
  if(m.command==='fxaccounts:can_link_account'){ got.leak=String(window.webkit&&webkit.messageHandlers&&webkit.messageHandlers.account);
    tell('fxaccounts:login',{email:'a@example.com',uid:'u1',sessionToken:'s'},'3'); tell('fxaccounts:oauth_login',{code:'the-code',state:'STATE',redirect:'x'},'4');
    fetch('/result',{method:'POST',body:JSON.stringify(got)}); }});
addEventListener('load',()=>tell('fxaccounts:fxa_status',{service:'sync'},'1'));</script>"""

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fake); port = server.server_port
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{port}"
def bm(i, url, parent): write("bookmarks", i, seal({"id": i, "type": "bookmark", "bmkUri": url, "title": "遠 " + i, "parentid": parent, "dateAdded": 1690000000000}))
def folder(i, kids): write("bookmarks", i, seal({"id": i, "type": "folder", "parentid": "places", "title": i, "children": kids, "unknown": {"keep": 1.5}}))
def fill(sync_id):
    store.clear()
    write("meta", "global", json.dumps({"syncID": sync_id, "storageVersion": 5, "engines": {}, "declined": ["passwords"]}))
    write("crypto", "keys", seal({"id": "keys", "collection": "crypto", "default": [s64(DEFAULT[:32]), s64(DEFAULT[32:])], "collections": {}}, MASTER))
fill("one")
folder("toolbar", ["remoteone111", "remotetwo222", "queryquery11"]); folder("unfiled", ["samesame1111"])
bm("remoteone111", base + "/r1", "toolbar"); bm("remotetwo222", "https://two.example/", "toolbar"); bm("samesame1111", "https://same.example/", "unfiled")
write("bookmarks", "queryquery11", seal({"id": "queryquery11", "type": "query", "bmkUri": "place:sort=8", "parentid": "toolbar"}))
write("history", "histhist1111", seal({"id": "histhist1111", "histUri": "https://seen.example/", "title": "見た", "visits": [{"date": 1700000000000000, "type": 1}]}))
write("tabs", "otherother11", seal({"id": "otherother11", "clientName": "別の <端末>", "tabs": [{"title": "遠くのタブ", "urlHistory": ["https://far.example/"], "icon": None, "lastUsed": 1700000000}, {"title": "x", "urlHistory": ["javascript:alert(1)"], "lastUsed": 1}]}))

def until(f, limit=14):
    end = time.time() + limit
    while time.time() < end:
        with lock:
            try:
                if f(): return True
            except (OSError, KeyError, AssertionError): pass
        time.sleep(.15)
    return False

with tempfile.TemporaryDirectory() as t:
    data = f"{t}/data/kagari"; os.makedirs(data); run = f"{t}/run"; os.makedirs(run, 0o700); os.makedirs(f"{t}/config"); os.makedirs(f"{t}/cache")
    open(f"{data}/bookmarks.tsv", "w").write("1700000001\thttps://local.example/\t手元 \"だけ\"\n1700000002\thttps://same.example/\t同じ\n")
    open(f"{t}/bus.conf", "w").write('<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd"><busconfig><type>session</type><listen>unix:tmpdir=/tmp</listen><policy context="default"><allow send_destination="*" eavesdrop="true"/><allow eavesdrop="true"/><allow own="*"/></policy></busconfig>')
    env = dict(os.environ, KAGARI_FXA=base, XDG_DATA_HOME=f"{t}/data", XDG_CONFIG_HOME=f"{t}/config", XDG_CACHE_HOME=f"{t}/cache", XDG_RUNTIME_DIR=run, GTK_A11Y="none", GSETTINGS_BACKEND="memory", GIO_USE_VFS="local")
    if "/" not in env.get("WAYLAND_DISPLAY", "/"): env["WAYLAND_DISPLAY"] = os.environ["XDG_RUNTIME_DIR"] + "/" + env["WAYLAND_DISPLAY"]
    p = subprocess.Popen(["dbus-run-session", f"--config-file={t}/bus.conf", "--", "sh", "-c", f'echo "$DBUS_SESSION_BUS_ADDRESS" >{t}/bus; exec "$0" "$1"', exe, base + "/start"], env=env, start_new_session=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    def act(name): return subprocess.run(["gdbus", "call", "--session", "--dest", "io.github.kagari.Kagari", "--object-path", "/io/github/kagari/Kagari/window/1", "--method", "org.gtk.Actions.Activate", name, "[]", "{}"], env=dict(env, DBUS_SESSION_BUS_ADDRESS=open(f"{t}/bus").read().strip()), capture_output=True, text=True)
    def visit(url): subprocess.run([exe, url], env=dict(env, DBUS_SESSION_BUS_ADDRESS=open(f"{t}/bus").read().strip()), capture_output=True, timeout=10)
    lines = lambda name: open(f"{data}/{name}").read()
    try:
        until(lambda: "/start" in lines("history.tsv"))
        act("account")
        check("ログインして同期が最後まで進む", until(lambda: json.loads(lines("account.json"))["last"] != "0"), str(seen))
        a = seen["auth"]
        check("要求の内容", a.get("context") == "oauth_webchannel_v1" and a.get("scope") == SCOPE + " profile" and a.get("code_challenge_method") == "S256" and a.get("access_type") == "offline", str(a))
        page = seen["page"] or {}
        check("ページへの返事", page.get("fxaccounts:fxa_status", [0, 0, {}])[:2] == ["account_updates", "1"] and page["fxaccounts:can_link_account"][2] == {"ok": True}, str(page))
        check("ページから受け口は見えない", page.get("leak") == "undefined", str(page.get("leak")))
        check("端末の登録", seen.get("device", ("",))[0] == "Bearer refresh" and seen["device"][1]["type"] == "desktop")
        check("鍵のファイルは本人だけが読める", os.stat(f"{data}/account.json").st_mode & 0o777 == 0o600)
        with lock: b = clear("bookmarks")
        new = [i for i, r in b.items() if r.get("bmkUri") == "https://local.example/"]
        check("手元のブックマークが届く", len(new) == 1 and b[new[0]]["title"] == '手元 "だけ"' and b[new[0]]["dateAdded"] == 1700000001000, str(new))
        check("親フォルダの一覧もそろう", b["unfiled"]["children"] == ["samesame1111"] + new and b["unfiled"]["unknown"] == {"keep": 1.5} and b["unfiled"]["type"] == "folder", str(b["unfiled"]))
        check("ほかの記録は書き換えない", [x for c, x, _ in seen["posts"] if c == "bookmarks"] == [new + ["unfiled"]] and all(s for c, _, s in seen["posts"] if c == "bookmarks"), str(seen["posts"]))
        local = lines("bookmarks.tsv")
        check("遠くのブックマークが入る", base + "/r1" in local and "https://two.example/" in local and "place:" not in local and local.count("same.example") == 1, local)
        check("遠くの履歴が入る", "1700000000\thttps://seen.example/\t見た" in lines("history.tsv"))
        with lock: mine = [r for i, r in clear("tabs").items() if i != "otherother11"]
        check("自分のタブを送る", len(mine) == 1 and base + "/start" in [x["urlHistory"][0] for x in mine[0]["tabs"]] and mine[0]["clientName"].startswith("kagari"), str(mine))
        with lock: check("端末の記録", [r["fxaDeviceId"] for r in clear("clients").values()] == ["dev1"])

        # 別の端末で two を消し、kagari では r1 の星を外す
        with lock: write("bookmarks", "remotetwo222", seal({"id": "remotetwo222", "deleted": True})); folder("toolbar", ["remoteone111", "queryquery11"])
        visit(base + "/r1"); until(lambda: "/r1\t題名" in lines("sync-visits.tsv"))
        act("bookmark")
        check("外した星が伝わる", until(lambda: clear("bookmarks")["remoteone111"] == {"id": "remoteone111", "deleted": True}))
        until(lambda: "two.example" not in lines("bookmarks.tsv"))
        with lock: b = clear("bookmarks")
        check("親フォルダからも消える", b["toolbar"]["children"] == ["queryquery11"], str(b["toolbar"]))
        local = lines("bookmarks.tsv")
        check("ほかの端末での削除が伝わる", "two.example" not in local and "/r1" not in local and "local.example" in local and "same.example" in local, local)
        with lock: h = [r for i, r in clear("history").items() if r["histUri"] == base + "/r1"]
        check("訪問を送る", len(h) == 1 and h[0]["title"] == "題名 /r1" and h[0]["visits"][0]["type"] == 1 and abs(h[0]["visits"][0]["date"] / 1e6 - time.time()) < 60, str(h))
        check("送った訪問は控えから消える", until(lambda: "/r1" not in lines("sync-visits.tsv")))

        # サーバーの中身が作り直されても、手元のブックマークは消えない
        with lock: fill("two"); folder("unfiled", [])
        act("bookmark")  # r1 に星を付け直す
        check("作り直されたサーバーへ送り直す", until(lambda: {r.get("bmkUri") for r in clear("bookmarks").values() if r["type"] == "bookmark"} == {"https://local.example/", "https://same.example/", base + "/r1"}))
        time.sleep(.5); local = lines("bookmarks.tsv")
        check("手元のブックマークは残る", all(x in local for x in ("local.example", "same.example", "/r1")), local)
        check("署名がすべて正しい", not seen["hawk_bad"], str(seen["hawk_bad"]))
    finally:
        if p.poll() is None: os.killpg(p.pid, signal.SIGTERM)
        out = p.communicate(timeout=10)[0]; time.sleep(.3)
if bad: print(out[-3000:])
sys.exit(bool(bad))
