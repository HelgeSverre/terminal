# Helge Terminal — WebAssembly Browser Demo

An experimental WebAssembly build of `TerminalEngine` (`wasm32-unknown-wasip1`, zero Foundation/Concurrency runtime dependencies) paired with a zero-dependency HiDPI Canvas 2D browser frontend.

## Quick start

1. Install the matching Swift 6.4.4 WebAssembly SDK and `binaryen` (`wasm-opt`, one time):

   ```shell
   swift sdk install https://download.swift.org/swift-6.4.4-release/wasm-sdk/swift-6.4.4-RELEASE/swift-6.4.4-RELEASE_wasm.artifactbundle.tar.gz \
     --checksum 01e9c7af493f398d545050d5279901fff0fd9f3d0bd2fb345fd5ea862063a734
   brew install binaryen
   ```

2. Build `TerminalWasm.wasm` and launch the demo server:

   ```shell
   just wasm-demo
   ```

   This compiles `TerminalWasm.wasm` in release mode (`-disable-reflection-metadata`, `-disable-implicit-string-processing-module-import`, `--strip-all`, `--gc-sections`), checks the link map against forbidden runtime libraries, runs `wasm-opt -O3` to produce `dist/wasm/TerminalWasm.wasm` (~4.47 MB raw / ~1.44 MB brotli), serves this directory on `http://127.0.0.1:8787/`, and exposes an optional loopback-only WebSocket PTY bridge at `ws://127.0.0.1:8787/pty` so you can also attach a real local `zsh` session.

3. Verify build guardrails, size budgets, and runtime exports, or run head-to-head benchmarks:

   ```shell
   just wasm-check
   just benchmark-wasm
   ```

## What runs inside WebAssembly

- Full VT/CSI/OSC/DCS parser, scrollback, alternate screen, and synchronized output (DEC mode 2026)
- Pinned Unicode 18.0.0 grapheme segmentation and cell width tables
- Document reflow (`tw_resize`) and engine-owned selection (drag, word, line, rectangular, copy)
- Bounded Thompson-NFA scrollback search (literal, regex, case-sensitive, whole-word)
- Keyboard encoding (including Kitty keyboard protocol), bracketed paste, and SGR/X10/UTF-8 mouse encoding
- All three terminal graphics protocols:
  - Kitty graphics (direct RGBA, zlib-compressed `o=z`, PNG `f=100`, multi-frame animations) via a pure-Swift RFC 1951 DEFLATE inflater
  - Sixel graphics (`SixelDecoder`)
  - iTerm2 OSC 1337 inline PNGs
- OSC 66 text sizing, OSC 8 hyperlinks, OSC 52 clipboard, OSC 99 notifications, OSC 133 command markers, OSC 7 cwd, OSC 2 title, BEL

## Files

- [`index.html`](index.html), [`styles.css`](styles.css) — UI shell, scenario bar, find bar, telemetry inspector, dark/light theme support
- [`wasm-terminal.js`](wasm-terminal.js) — minimal `wasi_snapshot_preview1` browser host + `TWB1` binary snapshot decoder
- [`renderer.js`](renderer.js) — HiDPI Canvas 2D renderer, image cache, selection/mouse/keyboard/IME controller
- [`scenarios.js`](scenarios.js) — built-in virtual shell, interactive TUI, playable Snake game, procedural Kitty/Sixel/iTerm2 generators
- [`app.js`](app.js) — demo coordinator, find bar, reflow slider, raw escape injector, optional loopback PTY WebSocket client
