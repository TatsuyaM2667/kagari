// 表示する HTML はすべて site.wasm (site/wasm の Odin) が作る。ここは入出力だけを受け持つ。

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const home = document.querySelector("#home");
const doc = document.querySelector("#doc");
const box = document.querySelector("#q");
const hits = document.querySelector("#hits");
const homeTitle = document.title;
let wasm;

function call(name, text) {
  const room = new Uint8Array(wasm.memory.buffer, wasm.input_ptr(), wasm.input_cap());
  const size = wasm[name](encoder.encodeInto(text, room).written);
  return size ? decoder.decode(new Uint8Array(wasm.memory.buffer, wasm.out_ptr(), size)) : "";
}

function toHash() {
  const id = decodeURIComponent(location.hash.slice(1));
  const target = id && document.getElementById(id);
  if (target) target.scrollIntoView();
  return Boolean(target);
}

let shown = "/";
function show() {
  const slug = location.pathname.replace(/^\/|\/$/g, "");
  if (slug !== shown) {
    shown = slug;
    if (slug) {
      doc.innerHTML = call("page", slug) ||
        '<article><h1>ページが見つかりません</h1><p>アドレスが変わったのかもしれません。上の欄で検索するか、<a href="/">トップページ</a>から探してください。</p></article>';
      wire();
    }
    home.hidden = Boolean(slug);
    doc.hidden = !slug;
    document.documentElement.className = slug ? "doc" : "";
    document.title = slug ? doc.querySelector("h1").textContent + " — kagari" : homeTitle;
  }
}

function go(url) {
  close();
  if (url.href !== location.href) history.pushState(null, "", url);
  show();
  if (!toHash()) scrollTo(0, 0);
}

function wire() {
  for (const code of doc.querySelectorAll(".code")) {
    const button = document.createElement("button");
    button.type = "button";
    button.textContent = "コピー";
    button.addEventListener("click", async () => {
      try {
        await navigator.clipboard.writeText(code.querySelector("code").textContent.trimEnd());
        button.textContent = "コピーしました";
      } catch {
        button.textContent = "コピーできません";
      }
      setTimeout(() => { button.textContent = "コピー"; }, 1600);
    });
    code.append(button);
  }
  const form = doc.querySelector(".demo");
  if (!form) return;
  const [query, text] = [form.querySelector("input"), form.querySelector("textarea")];
  const draw = () => {
    call("set_query", query.value);
    form.querySelector("#demo-out").innerHTML = call("demo", text.value);
  };
  form.addEventListener("input", draw);
  form.addEventListener("submit", (e) => e.preventDefault());
  draw();
}

// 検索欄
let current = -1;

function close() {
  hits.hidden = true;
  current = -1;
}

function find() {
  current = -1;
  const text = box.value.trim();
  if (!text) return close();
  hits.innerHTML = call("search", text) || "<li><p>見つかりません。語を短くするか、別の言い方を試してください。</p></li>";
  hits.hidden = false;
}

box.addEventListener("input", find);
box.addEventListener("focus", find);
box.addEventListener("keydown", (e) => {
  if (e.isComposing) return; // 変換中のキーは IME のもの
  const links = [...hits.querySelectorAll("a")];
  if (e.key === "Escape") close();
  if (hits.hidden || !links.length) return;
  if (e.key === "ArrowDown" || e.key === "ArrowUp") {
    e.preventDefault();
    current = (current + (e.key === "ArrowDown" ? 1 : current < 0 ? links.length : links.length - 1)) % links.length;
    links.forEach((a, i) => a.classList.toggle("on", i === current));
    links[current].scrollIntoView({ block: "nearest" });
  }
});
box.form.addEventListener("submit", (e) => {
  e.preventDefault();
  const links = hits.querySelectorAll("a");
  if (!hits.hidden && links.length) {
    go(new URL(links[Math.max(current, 0)].href));
    box.blur();
  }
});

function start() {
  document.addEventListener("click", (e) => {
    const a = e.target.closest("a");
    if (!box.form.contains(e.target)) close();
    if (!a || e.button || e.ctrlKey || e.metaKey || e.shiftKey || e.altKey) return;
    const url = new URL(a.href);
    if (url.origin !== location.origin || a.classList.contains("skip")) return;
    e.preventDefault();
    go(url);
  });
  document.addEventListener("keydown", (e) => {
    if (e.key === "/" && !e.ctrlKey && !e.metaKey && !e.target.closest("input, textarea")) {
      e.preventDefault();
      box.focus();
    }
  });
  addEventListener("popstate", show);
  shown = "";
  show();
  toHash();
  if (document.activeElement === box) find();
}

try {
  const bytes = await (await fetch("/site.wasm")).arrayBuffer();
  wasm = (await WebAssembly.instantiate(bytes, {})).instance.exports;
  start();
} catch (error) {
  console.error(error);
  box.disabled = true;
  box.placeholder = "検索は使えません";
  if (location.pathname !== "/") {
    doc.hidden = false;
    doc.innerHTML = '<article><h1>文書を表示できません</h1><p>WebAssembly を読み込めませんでした。<a href="https://github.com/TatsuyaM2667/kagari/tree/main/site/docs">GitHub</a> でも読めます。</p></article>';
  }
}
