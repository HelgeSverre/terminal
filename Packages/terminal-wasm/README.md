# `@helgesverre/terminal-wasm`

Swift `TerminalEngine` compiled to WebAssembly (`wasm32-unknown-wasip1`, zero Foundation runtime dependencies, `wasm-opt -O3`) with a zero-dependency WASI preview1 host and optional HiDPI Canvas 2D renderer.

- **Full terminal engine:** VT/CSI/OSC/DCS parser, Unicode 18.0.0 grapheme & width tables, incremental document reflow, engine-owned selection, bounded Thompson-NFA regex scrollback search, Kitty keyboard protocol, and Kitty + Sixel + iTerm2 graphics (pure-Swift DEFLATE).
- **Zero-DOM core:** `WasmTerminalModule` runs in browsers, Web Workers, Node.js (>=20), Bun, and Deno.
- **Fast binary snapshots:** `TWB1` v2 packs viewport cells directly with inline single-scalar codepoints.

## Install (npm)

```sh
npm install @helgesverre/terminal-wasm
```

## Quick start (ESM / bundlers / Node / Workers)

```js
import { WasmTerminalModule, readCellText } from "@helgesverre/terminal-wasm";

const mod = await WasmTerminalModule.load();
const term = mod.createTerminal(80, 24);

term.feed("\x1b[1;33mHello from Swift Wasm!\x1b[0m\r\n");
const snap = term.snapshot();
console.log(readCellText(snap, 0)); // "H"

term.destroy();
```

## CDN usage (zero build step)

Every published npm version is mirrored automatically by **jsDelivr** and **esm.sh** with edge Brotli compression (`~1.44 MB` over the wire), `Content-Type: application/wasm`, CORS, and immutable caching.

### jsDelivr (recommended)

`WasmTerminalModule.load()` automatically resolves `./TerminalWasm.wasm` beside `dist/index.js` with zero redirects and streams compilation with `WebAssembly.instantiateStreaming`:

```html
<link
  rel="preload"
  href="https://cdn.jsdelivr.net/npm/@helgesverre/terminal-wasm@0.8.3/dist/TerminalWasm.wasm"
  as="fetch"
  crossorigin
>
<div id="stage" style="position:relative;width:100%;height:420px;background:#0a0a0b" tabindex="-1">
  <canvas id="canvas" style="display:block;width:100%;height:100%;touch-action:none"></canvas>
  <textarea id="input" style="position:absolute;opacity:0;width:1px;height:1px;pointer-events:none"
    autocapitalize="off" autocomplete="off" autocorrect="off" spellcheck="false"></textarea>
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
      // Forward to your WebSocket PTY backend (or echo locally):
      term.feed(bytes);
      view.requestRender();
    },
  });
  term.feed("\x1b[1;33mHelge Terminal\x1b[0m in WebAssembly\r\n");
  view.renderNow();
</script>
```

### esm.sh

```html
<script type="module">
  import { WasmTerminalModule } from "https://esm.sh/@helgesverre/terminal-wasm@0.8.3";
  import { TerminalCanvasView } from "https://esm.sh/@helgesverre/terminal-wasm@0.8.3/canvas";

  const mod = await WasmTerminalModule.load(
    "https://esm.sh/@helgesverre/terminal-wasm@0.8.3/dist/TerminalWasm.wasm"
  );
  const term = mod.createTerminal(80, 24);
</script>
```

Pin an exact version in production URLs. You can also self-host `dist/` (or pass a custom URL, `Response`, `Uint8Array`, or pre-compiled `WebAssembly.Module` to `WasmTerminalModule.load(source)`). See the [full WebAssembly & CDN guide](https://github.com/HelgeSverre/terminal/blob/main/docs/wasm.md#using-from-a-cdn-zero-build-step) for import maps and Web Worker examples.

## License

MIT — see [LICENSE](https://github.com/HelgeSverre/terminal/blob/main/LICENSE).
