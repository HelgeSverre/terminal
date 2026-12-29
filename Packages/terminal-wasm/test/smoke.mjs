// Verify packaged `@helgesverre/terminal-wasm` size budgets and all exported Wasm APIs.
// Usage: node ./test/smoke.mjs [packageRoot] [wasmPath]

import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";
import { fileURLToPath, pathToFileURL } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const pkgRoot = path.resolve(process.argv[2] || path.join(__dirname, ".."));
const indexUrl = pathToFileURL(path.join(pkgRoot, "dist/index.js")).href;
const wasmPath = path.resolve(process.argv[3] || path.join(pkgRoot, "dist/TerminalWasm.wasm"));

const MAX_RAW_BYTES = 5_767_168;    // 5.50 MB
const MAX_BROTLI_BYTES = 1_887_437; // 1.80 MB (Q6)

const assert = (cond, msg) => {
  if (!cond) throw new Error(`Assertion failed: ${msg}`);
};

const raw = fs.readFileSync(wasmPath);
const gzip = zlib.gzipSync(raw, { level: 6 });
const br6 = zlib.brotliCompressSync(raw, {
  params: { [zlib.constants.BROTLI_PARAM_QUALITY]: 6 },
});
const fmtMB = (b) => `${(b / 1048576).toFixed(2)} MB`;
console.log(
  `Size check: raw=${fmtMB(raw.length)} (limit ${fmtMB(MAX_RAW_BYTES)}), ` +
  `gzip=${fmtMB(gzip.length)}, brotli(q6)=${fmtMB(br6.length)} (limit ${fmtMB(MAX_BROTLI_BYTES)})`
);
assert(raw.length <= MAX_RAW_BYTES, `raw size ${raw.length} exceeds ${MAX_RAW_BYTES}`);
assert(br6.length <= MAX_BROTLI_BYTES, `brotli-Q6 size ${br6.length} exceeds ${MAX_BROTLI_BYTES}`);

const { WasmTerminalModule, MAGIC_TWB1, TWB1_INLINE_SCALAR_BIT, readCellText } = await import(indexUrl);
const mod = await WasmTerminalModule.load(wasmPath);
const term = mod.createTerminal(80, 24);

// 1. Text, TrueColor SGR, Unicode ZWJ, OSC 8 hyperlink, OSC 66 scaled, OSC 52, OSC 99, BEL, Sixel
term.feed("\x1b[1;38;2;250;204;21mHello\x1b[0m 日本語 👨‍👩‍👧‍👦 \x1b]8;;https://helgesver.re\x1b\\link\x1b]8;;\x1b\\\r\n");
term.feed("\x1b]66;s=2;BIG\x1b\\\r\n\r\n");
term.feed("\x1b]52;c;aGVsbG8=\x1b\\\x1b]99;i=1:d=0:p=title;Alert\x1b\\\x1b]99;i=1:d=1:p=body;Body\x1b\\\x07");
term.feed("\x1bPq#0;2;100;80;8#0!8~\x1b\\");

const snap = term.snapshot();
assert(snap !== null, "snapshot returned null");
assert(snap.dv.getUint32(0, true) === MAGIC_TWB1, "TWB1 magic mismatch");
assert(snap.cols === 80 && snap.rows === 24, `grid mismatch ${snap.cols}x${snap.rows}`);
assert((snap.dv.getUint32(snap.cellsOffset + 12, true) & TWB1_INLINE_SCALAR_BIT) !== 0, "expected inline scalar bit");
assert(readCellText(snap, 0) === "H", `expected 'H', got ${JSON.stringify(readCellText(snap, 0))}`);
assert(snap.images.length >= 1, `expected >= 1 Sixel image, got ${snap.images.length}`);

const img = snap.images[0];
const rgba = term.imageRGBA(img.id, img.genLo, img.genHi);
assert(rgba && rgba.length === img.width * img.height * 4, "imageRGBA size mismatch");

// 2. Side-channel events JSON
const ev = term.takeEvents();
assert(ev && ev.bells === 1, `expected 1 bell, got ${ev?.bells}`);
assert(ev.clipboardWrites.length === 1 && ev.clipboardWrites[0].text === "hello", "OSC 52 mismatch");
assert(ev.notifications.length === 1 && ev.notifications[0].title === "Alert" && ev.notifications[0].body === "Body", "OSC 99 mismatch");

// 3. Selection & copy
assert(term.selectRange(0, 0, 0, 5, false), "selectRange failed");
assert(term.selectCommit(), "selectCommit failed");
assert(term.snapshot() !== null, "post-select snapshot failed");
assert(term.selectCopy() === "Hello", "selectCopy mismatch");

// 4. Search
const found = term.search("Hello", { caseSensitive: true });
assert(found.total >= 1 && found.position === 1, `unexpected search result ${JSON.stringify(found)}`);

// 5. 4x reflow across changing column widths with CJK + emoji
term.hardReset();
let text = "";
for (let i = 0; i < 400; i++) text += `Line ${i}: The quick brown fox jumps over the lazy dog (日本語 🚀)\r\n`;
term.feed(text);
assert(term.resize(40, 24, 9, 19), "resize 40 failed");
assert(term.resize(120, 24, 9, 19), "resize 120 failed");
assert(term.resize(60, 24, 9, 19), "resize 60 failed");
assert(term.resize(80, 24, 9, 19), "resize 80 failed");
assert(term.snapshot() !== null, "post-reflow snapshot failed");

// 6. Input encoding
const up = term.encodeKey("", 10, 0, 0);
assert(up.length === 3 && up[0] === 0x1b && up[1] === 0x5b && up[2] === 0x41, "ArrowUp encode mismatch");

term.destroy();
console.log(
  `Package smoke test passed (init ${mod.stats.initMs.toFixed(1)} ms, ` +
  `TWB1 inline scalars, Sixel RGBA, OSC 8/52/66/99, selection, search, 4x reflow, input).`
);
