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

Every published npm version is mirrored automatically by **jsDelivr** and **esm.sh** with edge Brotli compression and immutable version caching:

```html
<script type="module">
  import { WasmTerminalModule } from "https://cdn.jsdelivr.net/npm/@helgesverre/terminal-wasm@0.8.3/dist/index.js";
  import { TerminalCanvasView } from "https://cdn.jsdelivr.net/npm/@helgesverre/terminal-wasm@0.8.3/dist/canvas.js";

  const mod = await WasmTerminalModule.load();
  const term = mod.createTerminal(80, 24);
  // Mount TerminalCanvasView onto your stage/canvas/input elements...
</script>
```

You can also pass a custom URL, `Response`, `Uint8Array`, or pre-compiled `WebAssembly.Module` to `WasmTerminalModule.load(source)`.

## License

MIT — see [LICENSE](https://github.com/HelgeSverre/terminal/blob/main/LICENSE).
