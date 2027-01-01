// Turns the page's R code blocks into editable cells that share one R session.
// litedown copies this file into the page as a classic script, so it finds the
// other files from the page's address and keeps its names to itself.
(() => {
const base = new URL("demo/", document.baseURI);
const bar = document.getElementById("demo-bar");
const supported = typeof WebAssembly?.Suspending === "function" && typeof DecompressionStream === "function";
const el = (tag, props = {}, ...kids) => {
  const n = Object.assign(document.createElement(tag), props);
  n.append(...kids);
  return n;
};

let worker, state = "off", current = null, queue = [];
const status = el("span", { className: "demo-status", role: "status" });
const startBtn = el("button", { type: "button", className: "demo-primary", textContent: "Start R" });
const allBtn = el("button", { type: "button", textContent: "Run all", hidden: true });
const meter = el("progress", { max: 1, value: 0, hidden: true, ariaLabel: "Download" });

const cells = [...document.querySelectorAll("pre > code.language-r")].map((code, i) => {
  const text = code.textContent.replace(/\n$/, "");
  const edit = el("textarea", { value: text, spellcheck: false, autocapitalize: "off", autocomplete: "off", ariaLabel: `R code, block ${i + 1}` });
  const fit = () => { edit.rows = edit.value.split("\n").length; };
  const run = el("button", { type: "button", textContent: "Run" });
  const out = el("pre", { className: "demo-out", hidden: true, tabIndex: 0, ariaLabel: `Output, block ${i + 1}` });
  const cell = { edit, run, out, box: el("div", { className: "demo-cell" }, edit, el("div", { className: "demo-row" }, run), out) };
  edit.setAttribute("autocorrect", "off");
  fit();
  edit.addEventListener("input", fit);
  edit.addEventListener("keydown", (e) => {
    if (e.key === "Enter" && (e.ctrlKey || e.metaKey)) { e.preventDefault(); enqueue([cell]); }
  });
  run.addEventListener("click", () => enqueue([cell]));
  return { code, cell };
});

function paint() {
  const busy = state === "starting" || state === "busy";
  startBtn.textContent = { off: "Start R", failed: "Try again" }[state] ?? "Restart";
  startBtn.className = state === "off" || state === "failed" ? "demo-primary" : "";
  allBtn.hidden = state === "off" || state === "failed";
  allBtn.disabled = busy;
  for (const { cell } of cells) {
    cell.run.disabled = cell === current || queue.includes(cell);
    cell.run.textContent = cell === current ? "Running…" : queue.includes(cell) ? "Waiting…" : "Run";
  }
}

function enqueue(list) {
  for (const c of list) if (c !== current && !queue.includes(c)) queue.push(c);
  if (state === "off" || state === "failed") start(); else next();
  paint();
}

function next() {
  if (state !== "ready" || !queue.length) return;
  current = queue.shift();
  state = "busy";
  current.out.textContent = "";
  current.out.hidden = false;
  current.out.classList.remove("demo-error");
  worker.postMessage({ type: "run", code: current.edit.value });
  paint();
}

function stop() {
  worker?.terminate();
  worker = null;
  current = null;
}

function fail(message) {
  if (current && !current.out.textContent.trim()) current.out.hidden = true;
  stop();
  queue = [];
  state = "failed";
  meter.hidden = true;
  status.textContent = `R stopped: ${message}`;
  paint();
}

function start() {
  stop();
  state = "starting";
  meter.hidden = false;
  meter.value = 0;
  status.textContent = "Downloading R…";
  worker = new Worker(new URL("worker.js", base), { type: "module" });
  worker.onerror = (e) => fail(e.message || "the demo's files could not be loaded");
  worker.onmessage = ({ data }) => {
    if (data.type === "progress") {
      meter.max = data.total;
      meter.value = data.got;
      if (state === "starting" && data.got === data.total) status.textContent = "Starting R…";
    } else if (data.type === "output" && current) {
      current.out.textContent = (current.out.textContent + data.text).slice(-100000);
    } else if (data.type === "ready") {
      state = "ready";
      meter.hidden = true;
      status.textContent = "R is ready.";
      next();
    } else if (data.type === "done") {
      const c = current;
      c.out.textContent = c.out.textContent.trimEnd() || "Done. No output.";
      if (data.status === "error") { c.out.classList.add("demo-error"); queue = []; }
      current = null;
      state = "ready";
      next();
    } else if (data.type === "fatal") {
      if (current) current.out.classList.add("demo-error");
      fail(data.message);
      return;
    }
    paint();
  };
  worker.postMessage({ type: "start" });
  paint();
}

if (!supported) {
  bar.append(el("p", { className: "demo-note", textContent:
    "This browser can't run the live demo. It needs Chrome or Edge 137, Firefox 153 or Safari 27, or newer. You can still read the example below." }));
} else {
  for (const { code, cell } of cells) code.parentElement.replaceWith(cell.box);
  startBtn.addEventListener("click", () => {
    queue = [];
    for (const { cell } of cells) { cell.out.hidden = true; cell.out.textContent = ""; }
    start();
  });
  allBtn.addEventListener("click", () => enqueue(cells.map((c) => c.cell)));
  bar.append(startBtn, allBtn, meter, status);
  fetch(new URL("disk/manifest.json", base)).then((r) => r.json()).then((m) => {
    if (state === "off" && m.downloadMB) status.textContent = `Downloads about ${m.downloadMB} MB, only when you press Start or Run.`;
  }).catch(() => {});
  paint();
}
})();
