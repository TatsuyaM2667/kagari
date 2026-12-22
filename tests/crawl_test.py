"""saguri の実行ファイルを、手元に立てた HTTP サーバーに対して動かす通しのテスト。
使い方: python3 tests/crawl_test.py build/saguri"""
import http.client, http.server, json, os, socket, subprocess, sys, tempfile, threading, time, urllib.parse

exe = os.path.abspath(sys.argv[1])
hits = []

class Site(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        hits.append((time.monotonic(), self.path, self.headers.get("User-Agent")))
        html = "text/html; charset=utf-8"
        pages = {
            "/robots.txt": (200, "text/plain", "User-agent: *\nDisallow: /secret\n"),
            "/start": (302, html, ""),
            "/": (200, html, '<title>入口</title><a href="/sjis">s</a><a href="/euc">e</a><a href="/secret/x">x</a>'
                  '<a href="/dup1">1</a><a href="/dup2">2</a><a href="/noindex">n</a><a href="/loop">l</a>'
                  '<a href="/missing">m</a><a href="/big">b</a><a href="http://localhost:1/other">o</a><a href="/xss">x</a>'),
            "/sjis": (200, "text/html", '<meta charset="Shift_JIS"><title>シフトJISの頁</title>文字コードの試験'.encode("cp932")),
            "/euc": (200, "text/html; charset=EUC-JP", '<title>EUCの頁</title>別の文字コード'.encode("euc_jp")),
            "/dup1": (200, html, "<title>重複</title>同じ本文です"),
            "/dup2": (200, html, "<title>重複2</title>同じ本文です"),
            "/noindex": (200, html, '<meta name="robots" content="noindex"><title>非掲載</title>秘密の語 <a href="/deep">d</a>'),
            "/deep": (200, html, "<title>奥の頁</title>深層のページ"),
            "/loop": (302, html, ""),
            "/secret/x": (200, html, "<title>秘密</title>見えてはいけない"),
            "/big": (200, html, "<title>巨大</title>" + "大きい頁 " * 600000),
            "/xss": (200, html, "<title>&lt;script&gt;alert(1)&lt;/script&gt;</title>危険な題名 &lt;img src=x onerror=alert(2)&gt;"),
        }
        code, ctype, body = pages.get(self.path, (404, html, "ない"))
        body = body if isinstance(body, bytes) else body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        if code == 302:
            self.send_header("Location", "/" if self.path == "/start" else "/loop")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try: self.wfile.write(body)
        except OSError: pass
    def log_message(self, *a): pass

def check(cond, what):
    print(("ok    " if cond else "FAIL  ") + what)
    if not cond: check.failed = True
check.failed = False

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Site)
threading.Thread(target=srv.serve_forever, daemon=True).start()
root = f"http://127.0.0.1:{srv.server_port}"

with tempfile.TemporaryDirectory() as tmp:
    env = {k: v for k, v in os.environ.items() if "proxy" not in k.lower()} | {"SAGURI_DIR": tmp + "/index"}
    def run(*a, **k):
        return subprocess.run([exe, *a], env=env, capture_output=True, text=True, timeout=60, **k)

    r = run("crawl", root + "/start")
    check(r.returncode == 1 and not hits, "既定ではローカルのアドレスに接続しない")

    r = run("crawl", "--allow-private", "--delay", "60", root + "/start")
    print(r.stdout)
    paths = [p for _, p, _ in hits]
    check(r.returncode == 0, "巡回が成功する")
    check(paths[0] == "/robots.txt" and paths.count("/robots.txt") == 1, "robots.txt を最初に 1 度だけ読む")
    check("/secret/x" not in paths, "robots.txt の禁止に従う")
    check(paths.count("/loop") == 1, "リダイレクトの循環で止まらない")
    check(len(paths) == len(set(paths)), "同じページを 2 度取らない")
    gaps = [b[0] - a[0] for a, b in zip(hits, hits[1:])]
    check(min(gaps) >= 0.055, f"接続の間隔を守る (最小 {min(gaps)*1000:.0f} ms)")

    def search(*q): return run("search", *q).stdout
    check("シフトJISの頁" in search("文字コードの試験"), "Shift_JIS の頁を検索できる")
    check("EUCの頁" in search("別の文字コード"), "EUC-JP の頁を検索できる")
    check("奥の頁" in search("深層"), "noindex の頁からもリンクはたどる")
    check(search("秘密の語").strip() == "0 件", "noindex の頁は載せない")
    check(search("同じ本文").strip().endswith("1 件"), "本文が同じ頁は 1 つだけ載せる")
    check("巨大" in search("大きい頁"), "上限を超える頁は先頭だけ使う")

    docs = tmp + "/文書 フォルダ"
    os.makedirs(docs + "/sub/.hidden")
    write = lambda p, s: open(f"{docs}/{p}", "w").write(s)
    write("メモ.md", "# 買い物の覚え書き\n\n牛乳と卵")
    write("sub/a.txt", "古い内容の文章")
    write("sub/.hidden/k.txt", "隠しファイル牛乳")
    write("prog.c", "牛乳")
    r = run("index", docs)
    check("追加・更新 2 件" in r.stdout, "フォルダの文書を索引に加える: " + r.stdout.strip())
    check("変更なし 2 件" in run("index", docs).stdout, "変更のないファイルは読み直さない")
    check("買い物の覚え書き" in search("牛乳") and "1 件" in search("牛乳"), "Markdown の見出しを題名にする")
    write("sub/a.txt", "新しい内容の文章"); os.utime(docs + "/sub/a.txt", (1, 1)); os.remove(docs + "/メモ.md")
    r = run("index", docs)
    check("追加・更新 1 件" in r.stdout and "削除 1 件" in r.stdout, "変更と削除を反映する: " + r.stdout.strip())
    check("0 件" in search('"古い内容"') and "1 件" in search('"新しい内容"'), "古い内容は検索に出ない")

    r = run("add", "--url", "https://example.com/added", input="<title>手動追加</title>閲覧中のページ")
    check(r.returncode == 0 and "手動追加" in search("閲覧中"), "閲覧中のページを加えられる")

    with socket.socket() as s:
        s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]
    p = subprocess.Popen([exe, "serve", "--port", str(port)], env=env, stdout=subprocess.DEVNULL)
    try:
        def get(path, host=None):
            for _ in range(50):
                try:
                    c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                    c.request("GET", path, headers={"Host": host or f"127.0.0.1:{port}"})
                    r = c.getresponse(); return r.status, r.read()
                except ConnectionRefusedError: time.sleep(0.05)
            raise SystemExit("サーバーが起動しない")
        q = urllib.parse.quote
        check("検索できます" in get("/")[1].decode(), "最初の画面に件数が出る")
        code, body = get("/search?q=" + q('危険な題名" onfocus="x'))
        text = body.decode()
        check("&lt;script&gt;alert(1)" in text and "<script>alert" not in text and "<img src=x" not in text and '" onfocus="' not in text, "題名・本文・検索語の HTML を無害化する")
        check(get("/", "evil.example")[0] == 403, "別のホスト名での要求を拒む")
        code, body = get("/doc?u=" + q("file:///etc/passwd"))
        check(code == 404 and b"root:" not in body, "索引にないファイルは見せない")
        code, body = get("/doc?u=" + q("file://" + q(docs + "/sub/a.txt")))
        check(code == 200 and "新しい内容" in body.decode(), "PC内の文書を表示できる")
        check([x["title"] for x in json.loads(get("/suggest?q=" + q("シフト"))[1])] == ["シフトJISの頁"], "入力候補を返す")
        run("add", "--url", "https://example.com/later", input="<title>あと</title>起動後に追加")
        check("あと" in get("/search?q=" + q("起動後"))[1].decode(), "起動中でも索引の更新が反映される")
        # 黙った接続がスレッド数だけあっても、時間切れのあと応答する
        idle = [socket.create_connection(("127.0.0.1", port)) for _ in range(8)]
        time.sleep(5.5)
        check(get("/")[0] == 200, "黙った接続に占有され続けない")
        errors = []
        def hammer():
            for i in range(40):
                if get("/search?q=" + q("文字コード"))[0] != 200: errors.append(i)
        ts = [threading.Thread(target=hammer) for _ in range(6)]
        [t.start() for t in ts]
        for i in range(10): run("add", "--url", f"https://example.com/{i}", input=f"<title>{i}</title>並行 {i}")
        [t.join() for t in ts]
        check(not errors and p.poll() is None, "検索と更新を同時に行っても壊れない")
        check(oct(os.stat(tmp + "/index").st_mode)[-3:] == "700", "索引は本人だけが読める")
    finally:
        p.terminate(); p.wait()
sys.exit(check.failed)
