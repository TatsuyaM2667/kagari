// 強調表示の判定は search/wasm (Odin → WebAssembly) が行う。索引と同じ分割規則を使うので、
// 全角・半角やカタカナ・ひらがなの違いを越えて、検索に一致した部分がそのまま光る。

const encoder = new TextEncoder();
const decoder = new TextDecoder();

async function loadWasm() {
  const bytes = await (await fetch("/ui.wasm")).arrayBuffer();
  const { instance } = await WebAssembly.instantiate(bytes, {});
  return instance.exports;
}

function writeInto(wasm, text) {
  const room = new Uint8Array(wasm.memory.buffer, wasm.input_ptr(), wasm.input_cap());
  return encoder.encodeInto(text, room);
}

function highlight(wasm, node) {
  const text = node.data;
  let done = 0;
  const out = document.createDocumentFragment();
  let marked = false;
  while (done < text.length) {
    const { read, written } = writeInto(wasm, done ? text.slice(done) : text);
    if (!read) break;
    const count = wasm.highlight(written);
    const bytes = new Uint8Array(wasm.memory.buffer, wasm.input_ptr(), written);
    const spans = new Uint32Array(wasm.memory.buffer, wasm.spans_ptr(), count * 2);
    let at = 0;
    for (let i = 0; i < count; i++) {
      const [from, to] = [spans[i * 2], spans[i * 2 + 1]];
      out.append(decoder.decode(bytes.subarray(at, from)));
      const m = document.createElement("mark");
      m.textContent = decoder.decode(bytes.subarray(from, to));
      out.append(m);
      at = to;
      marked = true;
    }
    out.append(decoder.decode(bytes.subarray(at)));
    done += read;
  }
  if (marked) node.replaceWith(out);
}

const query = document.body.dataset.q;
if (query) {
  const wasm = await loadWasm();
  wasm.set_query(writeInto(wasm, query).written);
  for (const el of document.querySelectorAll(".hl")) {
    for (const node of [...el.childNodes]) {
      if (node.nodeType === Node.TEXT_NODE) highlight(wasm, node);
    }
  }
}

// 題名の入力候補
const form = document.querySelector(".find");
const input = form.elements.q;
const list = form.querySelector(".suggest");
let turn = 0;
let timer;
let current = -1;

function hide() {
  turn++;
  clearTimeout(timer);
  list.hidden = true;
  current = -1;
}

async function show() {
  const mine = ++turn;
  const items = await (await fetch("/suggest?q=" + encodeURIComponent(input.value))).json();
  if (mine !== turn) return;
  current = -1;
  list.replaceChildren(...items.map((item) => {
    const a = document.createElement("a");
    a.href = item.url;
    a.append(item.title);
    const at = document.createElement("span");
    at.textContent = item.at;
    a.append(at);
    const li = document.createElement("li");
    li.append(a);
    return li;
  }));
  list.hidden = items.length === 0;
}

input.addEventListener("input", () => {
  clearTimeout(timer);
  if (input.value.trim()) timer = setTimeout(show, 90);
  else hide();
});
input.addEventListener("keydown", (e) => {
  if (e.isComposing) return; // 変換中の上下・確定キーは IME のもの
  const links = [...list.querySelectorAll("a")];
  if (e.key === "Escape") hide();
  if (list.hidden || !links.length) return;
  if (e.key === "ArrowDown" || e.key === "ArrowUp") {
    e.preventDefault();
    const n = links.length + 1;
    current = (current + 1 + (e.key === "ArrowDown" ? 1 : n - 1)) % n - 1;
    links.forEach((a, i) => a.classList.toggle("on", i === current));
  } else if (e.key === "Enter" && current >= 0) {
    e.preventDefault();
    location.href = links[current].href;
  }
});
form.addEventListener("submit", hide);
document.addEventListener("click", (e) => { if (!form.contains(e.target)) hide(); });
