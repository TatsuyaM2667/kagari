# kagari (ブラウザ) と saguri (検索エンジン)
#
# Zig と Odin にはオブジェクトファイルだけを作らせ、リンクはディストリビューションの cc に任せる。
# そのため glibc の Arch でも musl の Chimera でも、同じ手順で作れる。
# GNU make と bmake のどちらでも動く書き方にしている。

PREFIX = /usr/local
DESTDIR =
CC = cc
CFLAGS = -O2
LDFLAGS =
PKG_CONFIG = pkg-config

# .toolchain/ に取得したものがあればそれを、なければ PATH のものを使う
ZIG != test -x .toolchain/zig.sh && echo ./.toolchain/zig.sh || echo zig
ODIN != test -x .toolchain/odin.sh && echo ./.toolchain/odin.sh || echo odin
ARCH != uname -m

# 配布用に古い CPU でも動くようにするときは ZIGFLAGS=-mcpu=baseline
ZIGFLAGS =
ODINFLAGS =

B = build
APP = io.github.kagari.Kagari
BROWSER = browser/src/main.zig browser/src/c.zig browser/src/address.zig browser/src/ext.zig browser/src/ext.js browser/src/filter.zig \
	browser/src/kernels.zig browser/src/pages.zig browser/src/store.zig browser/src/sync.zig browser/src/blocklist.txt
TEXT = search/text/text.odin
SEARCH = search/saguri/charset.odin search/saguri/crawl.odin search/saguri/fetch.odin search/saguri/html.odin \
	search/saguri/index.odin search/saguri/kernels.odin search/saguri/libc.odin search/saguri/local.odin \
	search/saguri/main.odin search/saguri/query.odin search/saguri/robots.odin search/saguri/segment.odin \
	search/saguri/serve.odin search/saguri/url.odin search/saguri/ui/ui.css search/saguri/ui/ui.js search/saguri/ui/icon.svg
SITE = site/wasm/site.odin site/wasm/markdown.odin site/docs/install.md site/docs/browser.md site/docs/search.md \
	site/docs/cli.md site/docs/internals.md site/docs/limits.md site/docs/develop.md

all: $(B)/kagari

# 自作の検索エンジン。ブラウザとは独立していて、作るには Odin と libcurl が必要
saguri: $(B)/saguri

toolchain:
	tools/toolchain.sh

$(B)/.dir:
	mkdir -p $(B)
	touch $@

# x86-64 以外では空のオブジェクトになり、Zig と Odin の移植版が使われる
$(B)/kernels.o: asm/kernels_x86_64.S $(B)/.dir
	if [ $(ARCH) = x86_64 ]; then $(CC) -c asm/kernels_x86_64.S -o $@; \
	else echo 'typedef int empty;' | $(CC) -xc -c - -o $@; fi

search/saguri/ui/ui.wasm: search/wasm/ui.odin $(TEXT) $(B)/.dir
	$(ODIN) build search/wasm -target:freestanding_wasm32 -build-mode:obj -no-entry-point -o:size -out:$(B)/ui.o
	$(ZIG) wasm-ld --no-entry --export-dynamic --strip-all $(B)/ui.o -o $@

$(B)/saguri.o: $(SEARCH) $(TEXT) search/saguri/ui/ui.wasm
	$(ODIN) build search/saguri -build-mode:obj -o:speed $(ODINFLAGS) -out:$@

$(B)/saguri: $(B)/saguri.o $(B)/kernels.o
	$(CC) $(CFLAGS) $(LDFLAGS) $(B)/saguri.o $(B)/kernels.o -o $@ `$(PKG_CONFIG) --libs libcurl` -lm -lpthread

$(B)/kagari.o: $(BROWSER) $(B)/.dir
	$(ZIG) build-obj browser/src/main.zig -O ReleaseSafe -fPIC -fstrip -fno-stack-check -lc $(ZIGFLAGS) \
		--cache-dir $(B)/zig-cache -femit-bin=$@

$(B)/kagari: $(B)/kagari.o $(B)/kernels.o
	$(CC) $(CFLAGS) $(LDFLAGS) $(B)/kagari.o $(B)/kernels.o -o $@ `$(PKG_CONFIG) --libs webkitgtk-6.0`

# ドキュメントサイト
site: $(SITE) $(TEXT) $(B)/.dir
	mkdir -p site/dist
	cp site/public/* site/dist/
	$(ODIN) build site/wasm -target:freestanding_wasm32 -build-mode:obj -no-entry-point -o:size -out:$(B)/site.o
	$(ZIG) wasm-ld --no-entry --export-dynamic --strip-all $(B)/site.o -o site/dist/site.wasm

site/node_modules/.package-lock.json: site/package.json site/package-lock.json
	cd site && npm ci

site-deploy: site site/node_modules/.package-lock.json
	cd site && npx wrangler pages deploy

test: test-browser test-search test-crawl test-site

# 画面が必要なので test には含めない
test-extension: $(B)/kagari
	python3 tests/extension_test.py $(B)/kagari

# 手元の代役サーバーとの同期を確かめる。画面と Python の cryptography が必要
test-sync: $(B)/kagari
	python3 tests/sync_test.py $(B)/kagari

test-browser: $(B)/kernels.o
	python3 tests/check_externs.py
	for f in address ext filter pages store sync; do \
		$(ZIG) test browser/src/$$f.zig $(B)/kernels.o -lc --cache-dir $(B)/zig-cache || exit 1; done

test-search: $(B)/kernels.o search/saguri/ui/ui.wasm
	$(ODIN) test tests/text -out:$(B)/test-text
	$(ODIN) test tests/saguri -out:$(B)/test-saguri -extra-linker-flags:"$(B)/kernels.o `$(PKG_CONFIG) --libs libcurl`"

test-site: $(B)/.dir
	$(ODIN) test tests/site -out:$(B)/test-site

test-crawl: $(B)/saguri
	python3 tests/crawl_test.py $(B)/saguri

install: all
	install -d $(DESTDIR)$(PREFIX)/bin $(DESTDIR)$(PREFIX)/share/applications \
		$(DESTDIR)$(PREFIX)/share/icons/hicolor/scalable/apps
	install -m755 $(B)/kagari $(DESTDIR)$(PREFIX)/bin/
	install -m644 data/$(APP).desktop $(DESTDIR)$(PREFIX)/share/applications/
	install -m644 search/saguri/ui/icon.svg $(DESTDIR)$(PREFIX)/share/icons/hicolor/scalable/apps/$(APP).svg
	touch $(DESTDIR)$(PREFIX)/share/icons/hicolor # 古いアイコンのキャッシュを使わせない

uninstall:
	rm -f $(DESTDIR)$(PREFIX)/bin/kagari \
		$(DESTDIR)$(PREFIX)/share/applications/$(APP).desktop \
		$(DESTDIR)$(PREFIX)/share/icons/hicolor/scalable/apps/$(APP).svg

clean:
	rm -rf $(B) search/saguri/ui/ui.wasm site/dist

.PHONY: all saguri toolchain site site-deploy test test-extension test-sync test-browser test-search test-crawl test-site install uninstall clean
