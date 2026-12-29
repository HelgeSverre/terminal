# WebAssembly (`@helgesverre/terminal-wasm`)

`TerminalEngine` compiles to WebAssembly (`wasm32-unknown-wasip1`) as a
single-threaded WASI reactor (`TerminalWasm.wasm`). The npm package
[`@helgesverre/terminal-wasm`](../Packages/terminal-wasm) wraps that binary with
a zero-dependency WASI preview1 host, TypeScript declarations, and an optional
HiDPI Canvas 2D renderer.

WebAssembly runs only the terminal emulator. Browsers cannot spawn local OS
shells directly, so connecting to a real PTY requires a transport such as a
WebSocket bridge (included in [`just wasm-demo`](#build-verify-and-package-from-source)
for local development). Because the module ships the Swift 6.4.4 standard
library and Unicode 18 tables, the optimized binary is larger than Zig or JS
emulators (`4.48 MB` raw, `1.44 MB` Brotli Q6, `1.23 MB` Brotli Q11).

## Quick start

### Install from npm

Requires Node.js 20+, Bun, Deno, or any browser / Web Worker with WebAssembly
bulk memory and SIMD support.

```shell
npm install @helgesverre/terminal-wasm
```

Use the headless engine in Node, a Web Worker, or a custom renderer:

```js
import { WasmTerminalModule, readCellText } from "@helgesverre/terminal-wasm";

const mod = await WasmTerminalModule.load();
const term = mod.createTerminal(80, 24);

term.feed("\x1b[1;33mHello from Swift Wasm!\x1b[0m\r\n");
const snap = term.snapshot();
console.log(readCellText(snap, 0)); // "H"

term.destroy();
```

For browser rendering, mount the optional Canvas 2D view from
`@helgesverre/terminal-wasm/canvas`:

```js
import { WasmTerminalModule } from "@helgesverre/terminal-wasm";
import { TerminalCanvasView } from "@helgesverre/terminal-wasm/canvas";

const mod = await WasmTerminalModule.load();
const term = mod.createTerminal(80, 24);
const view = new TerminalCanvasView({
  stage: document.querySelector("#stage"),
  canvas: document.querySelector("#canvas"),
  input: document.querySelector("#input"),
  terminal: term,
  onInputBytes: (bytes) => socket.send(bytes),
  onResize: (cols, rows) => socket.send(JSON.stringify({ type: "resize", cols, rows })),
});
```

### Try the interactive browser demo locally

```shell
just wasm-demo
```

`just wasm-demo` builds and optimizes `dist/wasm/TerminalWasm.wasm`, serves
[`Examples/WasmDemo`](../Examples/WasmDemo) at `http://127.0.0.1:8787/`, and
exposes an optional loopback-only WebSocket PTY bridge at
`ws://127.0.0.1:8787/pty` for testing a real local shell in the browser. Pass
`--no-open` to skip opening a browser tab or `--port N` to choose another port.

## Using from a CDN (zero build step)

Every published npm version is mirrored automatically by
[jsDelivr](https://www.jsdelivr.com/) and [esm.sh](https://esm.sh/) with edge
Brotli compression (`~1.44 MB` over the wire), `Content-Type: application/wasm`,
CORS (`Access-Control-Allow-Origin: *`), and immutable 1-year caching. There is
no separate first-party CDN.

### jsDelivr (recommended for standalone pages)

Because `dist/index.js` and `dist/TerminalWasm.wasm` sit side by side in the
package, `WasmTerminalModule.load()` resolves `./TerminalWasm.wasm` directly
with no redirect and streams compilation via `WebAssembly.instantiateStreaming`.
jsDelivr also sends `Cross-Origin-Resource-Policy: cross-origin`, so it works on
cross-origin-isolated (`COOP`/`COEP`) pages.

Drop this into a single `.html` file and serve it over HTTP(S):

```html
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>Helge Terminal (Wasm)</title>
  <link
    rel="preload"
    href="https://cdn.jsdelivr.net/npm/@helgesverre/terminal-wasm@0.8.3/dist/TerminalWasm.wasm"
    as="fetch"
    crossorigin
  >
  <style>
    html, body { margin: 0; height: 100%; background: #0a0a0b; }
    #stage { position: relative; width: 100%; height: 100%; overflow: hidden; }
    #canvas { display: block; width: 100%; height: 100%; touch-action: none; }
    #input { position: absolute; opacity: 0; width: 1px; height: 1px; pointer-events: none; }
  </style>
</head>
<body>
  <div id="stage" tabindex="-1">
    <canvas id="canvas"></canvas>
    <textarea id="input" autocapitalize="off" autocomplete="off" autocorrect="off" spellcheck="false"></textarea>
  </div>

  <script type="module">
    import { WasmTerminalModule } from "https://cdn.jsdelivr.net/npm/@helgesverre/terminal-wasm@0.8.3/dist/index.js";
    import { TerminalCanvasView } from "https://cdn.jsdelivr.net/npm/@helgesverre/terminal-wasm@0.8.3/dist/canvas.js";

    const mod = await WasmTerminalModule.load();
    const term = mod.createTerminal(80, 24);
    const view = new TerminalCanvasView({
      stage: document.querySelector("#stage"),
      canvas: document.querySelector("#canvas"),
      input: document.querySelector("#input"),
      terminal: term,
      onInputBytes: (bytes) => {
        // Send to your WebSocket PTY backend, or echo locally for a quick check:
        term.feed(bytes);
        view.requestRender();
      },
      onResize: (cols, rows) => {
        // Forward { cols, rows } to your PTY backend when connected.
      },
    });

    term.feed("\x1b[1;33mHelge Terminal\x1b[0m running in WebAssembly.\r\n");
    view.renderNow();
    view.focus();
  </script>
</body>
</html>
```

### esm.sh

If you prefer package-export URLs without `/dist/...` paths, import from esm.sh:

```html
<script type="module">
  import { WasmTerminalModule } from "https://esm.sh/@helgesverre/terminal-wasm@0.8.3";
  import { TerminalCanvasView } from "https://esm.sh/@helgesverre/terminal-wasm@0.8.3/canvas";

  // Zero-arg load() works via esm.sh's automatic redirect to /dist/TerminalWasm.wasm.
  // Pass the direct URL below to skip that single 301 redirect:
  const mod = await WasmTerminalModule.load(
    "https://esm.sh/@helgesverre/terminal-wasm@0.8.3/dist/TerminalWasm.wasm"
  );
  const term = mod.createTerminal(80, 24);
  term.feed("Hello from esm.sh\r\n");
</script>
```

### Import maps (no bundler, standard bare specifiers)

Add an import map so your scripts can keep standard `@helgesverre/terminal-wasm`
imports without a build step:

```html
<script type="importmap">
  {
    "imports": {
      "@helgesverre/terminal-wasm": "https://cdn.jsdelivr.net/npm/@helgesverre/terminal-wasm@0.8.3/dist/index.js",
      "@helgesverre/terminal-wasm/canvas": "https://cdn.jsdelivr.net/npm/@helgesverre/terminal-wasm@0.8.3/dist/canvas.js"
    }
  }
</script>
<script type="module">
  import { WasmTerminalModule } from "@helgesverre/terminal-wasm";
  import { TerminalCanvasView } from "@helgesverre/terminal-wasm/canvas";
  // ...
</script>
```

### Headless in a Web Worker

`WasmTerminalModule` has no DOM dependencies and can run inside a module Web
Worker (`new Worker("./worker.js", { type: "module" })`) to keep heavy VT stream
parsing off the main thread:

```js
import { WasmTerminalModule } from "https://cdn.jsdelivr.net/npm/@helgesverre/terminal-wasm@0.8.3/dist/index.js";

const mod = await WasmTerminalModule.load();
const term = mod.createTerminal(120, 40);

self.onmessage = ({ data }) => {
  term.feed(data);
  const snap = term.snapshot();
  if (snap) self.postMessage({ revision: snap.revision, buffer: snap.buffer }, [snap.buffer]);
};
```

### Pinning, preloading, and self-hosting

- **Pin an exact version** (`@0.8.3`) in production URLs so browsers cache the
  binary immutably (`max-age=31536000, immutable`) and never break across
  releases. Avoid unpinned `@latest` URLs in production.
- **Preload the binary** with `<link rel="preload" href=".../TerminalWasm.wasm" as="fetch" crossorigin>`
  so the browser downloads the `.wasm` payload in parallel with JS parsing.
- **Self-host from GitHub Releases** if you want zero third-party requests:
  download `HelgeTerminal-Wasm-0.8.3.tar.gz` (and verify `wasm-SHA256SUMS`),
  serve `dist/` with `Content-Type: application/wasm` and Brotli compression,
  and either import `./dist/index.js` directly or pass
  `WasmTerminalModule.load("/assets/TerminalWasm.wasm")`.

## Package exports and API

| Export | Contents |
| --- | --- |
| `@helgesverre/terminal-wasm` | `WasmTerminalModule`, `WasmTerminal`, `readCellText`, `MAGIC_TWB1`, `TWB1_INLINE_SCALAR_BIT`, and TypeScript types (`dist/index.d.ts`) |
| `@helgesverre/terminal-wasm/canvas` | `TerminalCanvasView` HiDPI Canvas 2D renderer with keyboard/IME, mouse, selection, OSC 8 links, touch scrollback, and graphics compositing (`dist/canvas.d.ts`) |
| `@helgesverre/terminal-wasm/wasm` | Direct path to `dist/TerminalWasm.wasm` for custom bundlers or `WebAssembly.compileStreaming` |

`WasmTerminalModule.load(source?, options?)` accepts no arguments (resolving
`./TerminalWasm.wasm` via `import.meta.url` in both browsers and Node), or a
custom `string | URL | Response | ArrayBuffer | ArrayBufferView | WebAssembly.Module`.
In browsers it uses `WebAssembly.instantiateStreaming` and falls back to
`arrayBuffer()` when a server omits `Content-Type: application/wasm`.

| Method group | `WasmTerminal` surface |
| --- | --- |
| Lifecycle & stream | `feed(bytesOrString, nowMs?)`, `resize(cols, rows, cellW?, cellH?)`, `hardReset()`, `clearDisplay()`, `destroy()` |
| Viewport & rendering | `snapshot(nowMs?)`, `scroll(delta)`, `followTail()`, `setTheme(theme)`, `nextFrameDelay(nowMs?)`, `imageRGBA(id, genLo, genHi)` |
| Input & replies | `takeReplies()`, `encodeKey(...)`, `encodePaste(text)`, `encodeFocus(focused)`, `encodeMouse(...)` |
| Selection & search | `selectBegin`, `selectExtend`, `selectRange`, `selectCommit`, `selectClear`, `selectCopy`, `search(query, options?)`, `searchNavigate(older)`, `searchClear()` |
| Events & memory | `takeEvents()` (bells, OSC 99 notifications, OSC 52 clipboard writes, OSC 133 command events, downloads), `historyBytes()` |

## Capabilities and limits

| Area | Status in WebAssembly | Notes |
| --- | --- | --- |
| VT / CSI / OSC / DCS emulation | Full `TerminalEngine` | Same Swift parser, document, screens, and scrollback as the macOS app |
| Unicode 18.0.0 | Full | Grapheme clusters, East Asian widths, regional indicators, ZWJ emoji, combining marks |
| Incremental document reflow | Full | Runs synchronously to completion in WASI (skipping per-64-unit `clock_time_get` host calls) |
| Selection & bounded NFA search | Full | Engine-owned selection and linear-time Thompson-NFA regex search across scrollback |
| Inline graphics | Full | Kitty graphics (including pure-Swift RFC 1950/1951 DEFLATE in `DeflateInflater.swift`), Sixel, and iTerm2 |
| Protocols | Full | OSC 8 links, OSC 52 clipboard events, OSC 66 scaled text, OSC 99 notifications, OSC 133 shell marks, Kitty keyboard protocol |
| Foundation & Concurrency | Excluded | `#if os(WASI)` uses `WasmFoundationShim.swift` and `EnginePlatform.swift` to avoid linking Foundation or Concurrency |
| PTY / child processes | Host-side | WebAssembly has no OS PTY; bridge stdin/stdout/resize over WebSocket or another transport |
| GPU rendering & fonts | Host-side | `TerminalCanvasView` draws on Canvas 2D with whatever monospace web fonts the page loads; Metal stays native-only |
| Download size | `4.48 MB` raw / `1.44 MB` br Q6 / `1.23 MB` br Q11 | Floor is dominated by the Swift 6.4.4 standard library and Unicode tables; Embedded Swift is not yet viable for `TerminalEngine` |

## Binary snapshot format (`TWB1` v2)

`tw_snapshot` packs the visible viewport directly from `TerminalRow` storage
into linear memory ([`TerminalEmulator+WasmSnapshot.swift`](../Sources/TerminalEngine/Emulation/TerminalEmulator+WasmSnapshot.swift))
without building intermediate `TerminalSnapshot`, `RowSnapshot`, `CellSnapshot`,
or Swift `String` values. Steady-state frames reuse `WasmSnapshotScratch`
buffers and avoid heap allocations.

- Each cell is a fixed 32-byte record containing resolved 24-bit foreground,
  background, and underline RGB values, packed attribute bits, text reference,
  link reference, and OSC 66 `TextScale` metadata.
- Single-scalar cells set bit 25 (`TWB1_INLINE_SCALAR_BIT`) in `packedAttrs`
  and store their Unicode scalar directly in the cell's `+16` word, skipping
  UTF-8 encoding in Swift and `TextDecoder` calls in JavaScript.
- Multi-scalar grapheme clusters and deduplicated OSC 8 URLs are appended to a
  trailing UTF-8 string table referenced by offset and byte length.
- `readCellText(snapshot, cellIndex)` handles both inline scalars and string
  table lookups transparently.

## Build, verify, and package from source

### Prerequisites

Install the Swift 6.4.4 toolchain (matching `.github/actions/swift-toolchain`),
the pinned Swift 6.4.4 WebAssembly SDK, Binaryen (`wasm-opt`), and Node.js 20+:

```shell
swift sdk install \
  https://download.swift.org/swift-6.4.4-release/wasm-sdk/swift-6.4.4-RELEASE/swift-6.4.4-RELEASE_wasm.artifactbundle.tar.gz \
  --checksum 01e9c7af493f398d545050d5279901fff0fd9f3d0bd2fb345fd5ea862063a734
brew install binaryen node
```

### Commands

| Command | Purpose |
| --- | --- |
| `just wasm-build` | Compile `TerminalWasm` for `wasm32-unknown-wasip1`, run link-map bloat guard, and optimize with `wasm-opt -O3` to `dist/wasm/TerminalWasm.wasm` |
| `just wasm-check` | Run `wasm-build`, enforce size budgets (`<= 5.50 MB` raw, `<= 1.80 MB` Brotli Q6), and verify exports in Node (Sixel, OSC 8/52/66/99, selection, search, 4× reflow, input encoding) |
| `just wasm-demo` | Build and serve `Examples/WasmDemo` at `http://127.0.0.1:8787/` with a loopback `/pty` WebSocket bridge |
| `just wasm-package` | Run `wasm-check`, stage `dist/wasm-package/package`, run `Packages/terminal-wasm/test/smoke.mjs`, pack `HelgeTerminal-Wasm-<version>.tar.gz` + npm `.tgz`, and emit `.br`/`.gz` sidecars, `SHA256SUMS`, and `manifest.json` |
| `just benchmark-wasm` | Benchmark `TerminalWasm.wasm` head-to-head against `ghostty-web`, `@wterm/ghostty`, and `@xterm/headless` |

### Automated build guardrails

`tools/Dev/WasmDemo.swift` and `.github/workflows/ci.yml` enforce the same build
flags and regression checks automatically:

1. **Compiler & linker stripping:** passes `-disable-reflection-metadata`,
   `-disable-implicit-string-processing-module-import`, `--strip-all`, and
   `--gc-sections`, and writes a linker map (`target/swiftpm/wasm/TerminalWasm.map`).
2. **Link-map bloat guard:** fails the build if any forbidden runtime library is
   linked: `libFoundationEssentials.a`, `lib_FoundationCollections.a`,
   `libswift_RegexParser.a`, `libswift_StringProcessing.a`,
   `libswift_Concurrency.a`, or `libswiftObservation.a`.
3. **Binaryen pass:** runs `wasm-opt -O3` with bulk-memory, sign-ext,
   mutable-globals, nontrapping-float-to-int, and SIMD enabled while stripping
   debug and producer sections (`6.89 MB -> 4.48 MB`, `-35.1%`).
4. **Size budgets & smoke test:** `just wasm-check` fails if raw size exceeds
   `5.50 MB` or Brotli Q6 exceeds `1.80 MB`, then exercises the compiled reactor
   in Node.

## CI and release distribution

- **CI (`.github/workflows/ci.yml`):** the `WebAssembly · Build & check` job
  runs on `ubuntu-latest` inside the official `swift:6.4.4-noble` container
  using [`.github/actions/wasm-toolchain`](../.github/actions/wasm-toolchain/action.yml)
  (pinned Swift 6.4.4 Wasm SDK and Binaryen `version_134.a`, both SHA-256
  verified). It compiles `TerminalWasm`, checks the link map against all six
  forbidden libraries, runs `wasm-opt -O3`, and runs
  `Packages/terminal-wasm/test/smoke.mjs`.
- **Releases (`.github/workflows/release.yml`):** on every `v*` release tag,
  `build-wasm` packages `@helgesverre/terminal-wasm` at the release version and
  `publish-wasm` attaches `HelgeTerminal-Wasm-<version>.tar.gz` and
  `wasm-SHA256SUMS` to the GitHub Release. When repository variable
  `ENABLE_NPM_PUBLISH` is `true`, `publish-wasm` publishes the package to npm
  using OIDC Trusted Publishing (`npm publish --provenance --access public`, no
  long-lived npm token required), making the new version available automatically
  on jsDelivr and esm.sh.

## Benchmarks

Run the headless Wasm/JS comparison locally:

```shell
just benchmark-wasm reports/wasm-comparison --rounds 5
```

Measured on 29 December 2026 on an Apple M2 Max (macOS 15.6, Build 24G84) with
Node `v22.22.3` (V8), `120×40` grid, `10,000`-line scrollback, median of 5
timed rounds after warmup, using identical prebuilt `Uint8Array` payloads across
all four engines (`TerminalWasm.wasm` optimized build at `44a47ccf` / `1ef6d914`,
`4.47 MB` raw / `1.44 MB` Brotli Q6).

### Footprint and startup

| Engine | Target | Raw | Gzip (L6) | Brotli (Q6) | Cold Init (ms) |
| --- | --- | ---: | ---: | ---: | ---: |
| **Helge Terminal (Wasm)** `0.8.2-wasm` | Swift 6.4 -> WASI | 4.47 MB | 1.75 MB | 1.44 MB | 3.13 |
| **ghostty-web** `0.4.0` | Zig (`libghostty-vt`) -> Wasm | 413 KB | 123 KB | 108 KB | 1.78 |
| **@wterm/ghostty** `0.6.2` | Zig (`libghostty-vt`) -> Wasm | 586 KB | 194 KB | 176 KB | 0.21 |
| **@xterm/headless** `6.0.0` | TypeScript / JS (V8 JIT) | 144 KB | 38 KB | 36 KB | 0.47 |

### Emulation throughput and interactive operations

| Engine | ASCII Plain (MB/s) ↑ | ANSI TrueColor (MB/s) ↑ | Unicode/Emoji (MB/s) ↑ | Alt-Screen TUI (fps) ↑ | Snapshot 120×40 (ms) ↓ | 4× Reflow (ms) ↓ |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Helge Terminal (Wasm)** | **210.2** | **152.4** | **91.4** | 11,064 | **0.031** | 52.59 |
| **ghostty-web** | 69.3 | 64.7 | crash (OOB) | 7,741 | 0.114 | **1.15** |
| **@wterm/ghostty** | 116.8 | 121.8 | 40.7 | **16,248** | 0.198 | 18.18 |
| **@xterm/headless** | 26.1 | 21.8 | 21.9 | 719 | 0.050 | 97.77 |

Higher is better for `↑` columns; lower is better for `↓` columns.

Method notes and limits:

- `@xterm/headless` parses asynchronously through `write(data, cb)`, so each
  64 KiB chunk awaits its completion callback.
- `ghostty-web@0.4.0` traps (`memory access out of bounds`) on the 3 MB
  Unicode/Emoji workload.
- Snapshot timing measures extracting and reading all 4,800 styled cells of a
  dense `120×40` viewport across the engine/JS boundary; it does not include
  Canvas 2D glyph rasterization.
- 4× Reflow resizes 4,000 wrapped 140-character lines across `60 -> 140 -> 80 -> 120`
  columns. Swift's `TerminalEngine` remains slower than Zig's `libghostty-vt` on
  bulk reflow and larger to download, while leading on byte-stream parsing and
  snapshot extraction.
- A paired counterbalanced native macOS PTY check (`just benchmark-apps`)
  comparing frozen diagnostic builds before (`a3285945`) and after (`1ef6d914`)
  merging the Wasm port confirmed zero native regressions (`1.06×–1.32×` lower
  median process CPU time across all four PTY workloads).
