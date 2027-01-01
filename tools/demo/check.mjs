// Runs every R block of site/demo.Rmd on the built disk, in order, under Node.
// Fails if one errors. Records which disk pieces starting R reads, so the page
// can fetch them ahead. Usage: node check.mjs UNKERNEL_NODE_ENTRY OUT
import { readFileSync, statSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
import { gunzipSync } from "node:zlib";

const [entry, out] = process.argv.slice(2);
const { createKernel } = await import(pathToFileURL(entry));
const src = readFileSync(new URL("../../site/demo/session.js", import.meta.url));
const { pieceDisk, startSession } = await import(`data:text/javascript;base64,${src.toString("base64")}`);
const page = readFileSync(new URL("../../site/demo.Rmd", import.meta.url), "utf8");
const blocks = [...page.matchAll(/^```r\n([\s\S]*?)^```$/gm)].map((m) => m[1]);
if (!blocks.length) throw new Error("no R blocks found in site/demo.Rmd");

const file = `${out}/disk/manifest.json`;
const manifest = JSON.parse(readFileSync(file, "utf8"));
const disk = pieceDisk(manifest, async (n) => new Uint8Array(gunzipSync(readFileSync(`${out}/disk/${n}.bin`))));
let text = "";
const t0 = Date.now();
const s = await startSession({ createKernel, disk, onOutput: (x) => { text += x; } });
console.log(`R ready after ${((Date.now() - t0) / 1000).toFixed(1)} s`);
let failed = false;
for (const b of blocks) {
  text = "";
  const t = Date.now(), status = await s.run(b);
  console.log(`--- ${status}, ${((Date.now() - t) / 1000).toFixed(1)} s\n${b}>>>\n${text.trimEnd()}`);
  failed ||= status !== "ok";
}
// An error must be reported and must not end the session; text must be UTF-8.
text = ""; const bad = await s.run("stop('on purpose')"); const badText = text;
text = ""; const good = await s.run("cat(nchar('D\u00fan Laoghaire'))");
if (bad !== "error" || !badText.includes("on purpose") || good !== "ok" || text.trim() !== "13") {
  console.log("session check failed:", bad, badText, good, text); failed = true;
}
manifest.preload = disk.touched;
const bytes = disk.touched.reduce((n, i) => n + statSync(`${out}/disk/${manifest.chunks[i]}.bin`).size, 0)
  + statSync(`${out}/unkernel/unkernel.wasm`).size;
manifest.downloadMB = Math.ceil(bytes / 5e6) * 5;
writeFileSync(file, JSON.stringify(manifest));
console.log(`${disk.touched.length} pieces used, about ${manifest.downloadMB} MB with the kernel`);
process.exit(failed ? 1 : 0);
