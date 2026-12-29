import CryptoKit
import Foundation

/// Head-to-head benchmark comparing `TerminalWasm.wasm` (Swift `TerminalEngine`)
/// against other real WebAssembly and JavaScript terminal emulators:
/// `ghostty-web` (Zig/libghostty-vt), `@wterm/ghostty` (Zig/libghostty-vt),
/// and `@xterm/headless` (pure JS xterm.js).
enum CompareWasm {
  static let command = Command(
    name: "compare-wasm",
    usage: "[OUTPUT_DIRECTORY] [--rounds N] [--no-build]",
    summary: "Benchmark TerminalWasm.wasm against ghostty-web, @wterm/ghostty, and @xterm/headless.",
    run: run)

  static let pinnedPackages = [
    "@xterm/headless@6.0.0",
    "ghostty-web@0.4.0",
    "@wterm/ghostty@0.6.2",
  ]

  static func run(_ arguments: [String]) throws {
    let options = try Options(
      arguments,
      flags: ["--no-build"],
      values: ["--rounds", "--sdk"],
      command: command)
    guard options.positionals.count <= 1 else { throw Failure.usage(command) }

    let rounds = max(1, min(15, Int(options.values["--rounds"] ?? "5") ?? 5))
    let sdk = options.values["--sdk"] ?? WasmDemo.defaultSDK
    let outputDir = absolutePath(options.positionals.first ?? "reports/wasm-comparison")
    let root = Repository.root
    let wasmPath = WasmDemo.artifactPath(root: root)
    let depsDir = root + "/target/wasm-bench-deps"

    try FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

    if !options.flags.contains("--no-build") {
      try WasmDemo.run(["--build-only", "--sdk", sdk])
    }
    guard FileManager.default.fileExists(atPath: wasmPath) else {
      throw Failure("missing \(wasmPath) — run `just wasm-build` first")
    }

    // Freeze the measured binary copy into the output directory so concurrent builds cannot affect it.
    let frozenWasm = outputDir + "/TerminalWasm.frozen.wasm"
    try? FileManager.default.removeItem(atPath: frozenWasm)
    try FileManager.default.copyItem(atPath: wasmPath, toPath: frozenWasm)
    defer { try? FileManager.default.removeItem(atPath: frozenWasm) }

    let wasmData = try Data(contentsOf: URL(fileURLWithPath: frozenWasm))
    let wasmSha256 = SHA256.hash(data: wasmData).map { String(format: "%02x", $0) }.joined()
    let commit = (try? runCommand(["/usr/bin/git", "rev-parse", "--short", "HEAD"], directory: root).output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? "unknown"

    try ensureCompetitors(in: depsDir)

    let harnessPath = outputDir + "/harness.mjs"
    try harnessScript.write(toFile: harnessPath, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(atPath: harnessPath) }

    let nodeCheck = try runCommand(["/usr/bin/env", "node", "--version"])
    guard nodeCheck.succeeded else { throw Failure("node is required on PATH to run Wasm/JS benchmarks") }
    let nodeVersion = nodeCheck.output.trimmingCharacters(in: .whitespacesAndNewlines)

    print("Running Wasm/JS terminal benchmark (\(rounds) rounds, grid 120x40, scrollback 10,000)...")
    print("  Helge TerminalWasm.wasm sha256: \(wasmSha256.prefix(16))… (commit \(commit))")
    print("  Runtime: Node \(nodeVersion)")

    let jsonResultPath = outputDir + "/raw-result.json"
    try? FileManager.default.removeItem(atPath: jsonResultPath)
    defer { try? FileManager.default.removeItem(atPath: jsonResultPath) }

    let result = try runCommand(
      ["/usr/bin/env", "node", harnessPath, frozenWasm, depsDir, String(rounds), jsonResultPath],
      directory: depsDir,
      errors: .separate)
    guard result.succeeded else {
      throw Failure("benchmark harness failed:\n\(result.error)\n\(result.output)")
    }

    guard let rawData = try? Data(contentsOf: URL(fileURLWithPath: jsonResultPath)),
          let rawJSON = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] else {
      throw Failure("invalid JSON output from benchmark harness:\n\(result.output)\n\(result.error)")
    }

    var enriched = rawJSON
    enriched["commit"] = commit
    enriched["wasm_sha256"] = wasmSha256
    enriched["node_version"] = nodeVersion
    enriched["rounds"] = rounds
    enriched["timestamp"] = ISO8601DateFormatter().string(from: Date())
    enriched["machine"] = machineSummary()

    let jsonBytes = try JSONSerialization.data(withJSONObject: enriched, options: [.prettyPrinted, .sortedKeys])
    let jsonPath = outputDir + "/summary.json"
    try jsonBytes.write(to: URL(fileURLWithPath: jsonPath))

    let markdown = renderMarkdown(enriched)
    let mdPath = outputDir + "/summary.md"
    try markdown.write(toFile: mdPath, atomically: true, encoding: .utf8)

    print("")
    print(markdown)
    print("Wrote \(jsonPath)")
    print("Wrote \(mdPath)")
  }

  private static func ensureCompetitors(in depsDir: String) throws {
    let required = [
      depsDir + "/node_modules/@xterm/headless/package.json",
      depsDir + "/node_modules/ghostty-web/package.json",
      depsDir + "/node_modules/@wterm/ghostty/package.json",
    ]
    if required.allSatisfy({ FileManager.default.fileExists(atPath: $0) }) { return }
    try FileManager.default.createDirectory(atPath: depsDir, withIntermediateDirectories: true)
    let pkgJSON = depsDir + "/package.json"
    if !FileManager.default.fileExists(atPath: pkgJSON) {
      try "{\"name\":\"wasm-bench-deps\",\"private\":true,\"type\":\"module\"}\n"
        .write(toFile: pkgJSON, atomically: true, encoding: .utf8)
    }
    print("Installing reference JS/Wasm terminals into \(depsDir)...")
    let ok = try runInherited(
      ["/usr/bin/env", "npm", "install", "--no-audit", "--no-fund"] + pinnedPackages,
      directory: depsDir)
    guard ok else { throw Failure("npm install of reference JS/Wasm terminals failed") }
  }

  private static func machineSummary() -> String {
    let chip = (try? runCommand(["/usr/sbin/sysctl", "-n", "machdep.cpu.brand_string"]).output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? "Apple Silicon"
    let os = ProcessInfo.processInfo.operatingSystemVersionString
    return "\(chip), macOS \(os)"
  }

  private static func renderMarkdown(_ data: [String: Any]) -> String {
    let engines = data["engines"] as? [[String: Any]] ?? []
    let commit = data["commit"] as? String ?? "unknown"
    let sha = (data["wasm_sha256"] as? String ?? "").prefix(12)
    let nodeVer = data["node_version"] as? String ?? ""
    let machine = data["machine"] as? String ?? ""
    let rounds = data["rounds"] as? Int ?? 5

    func fmt(_ val: Any?, _ pattern: String) -> String {
      if let err = val as? String { return err }
      guard let d = val as? Double else { return "—" }
      return String(format: pattern, d)
    }
    func fmtSize(_ bytes: Any?) -> String {
      guard let b = bytes as? Double else { return "—" }
      if b >= 1_048_576 { return String(format: "%.2f MB", b / 1_048_576) }
      return String(format: "%.0f KB", b / 1024)
    }

    var md = "# WebAssembly & JS Terminal Emulator Benchmark\n\n"
    md += "- **Commit:** `\(commit)` (`TerminalWasm.wasm` sha256 `\(sha)…`)\n"
    md += "- **Environment:** \(machine), Node `\(nodeVer)` (V8)\n"
    md += "- **Parameters:** `120×40` grid, `10,000`-line scrollback, median of **\(rounds)** timed rounds after warmup\n\n"

    md += "## Footprint & Startup\n\n"
    md += "| Engine | Language / Target | Raw Artifact | Gzip (L6) | Brotli (Q6) | Cold Init (ms) |\n"
    md += "| --- | --- | ---: | ---: | ---: | ---: |\n"
    for e in engines {
      let name = e["name"] as? String ?? ""
      let version = e["version"] as? String ?? ""
      let lang = e["language"] as? String ?? ""
      let size = e["size"] as? [String: Any] ?? [:]
      md += "| **\(name)** `\(version)` | \(lang) | \(fmtSize(size["raw"])) | \(fmtSize(size["gzip"])) | \(fmtSize(size["brotli"])) | \(fmt(e["coldInitMs"], "%.2f")) |\n"
    }

    md += "\n## Emulation Throughput & Interactive Operations\n\n"
    md += "| Engine | ASCII Plain (MB/s) ↑ | ANSI TrueColor (MB/s) ↑ | Unicode/Emoji (MB/s) ↑ | Alt-Screen TUI (fps) ↑ | Snapshot 120×40 (ms) ↓ | 4× Reflow (ms) ↓ |\n"
    md += "| --- | ---: | ---: | ---: | ---: | ---: | ---: |\n"
    for e in engines {
      let name = e["name"] as? String ?? ""
      let m = e["metrics"] as? [String: Any] ?? [:]
      md += "| **\(name)** | \(fmt(m["asciiMBps"], "%.1f")) | \(fmt(m["sgrMBps"], "%.1f")) | \(fmt(m["unicodeMBps"], "%.1f")) | \(fmt(m["tuiFps"], "%.0f")) | \(fmt(m["snapshotMs"], "%.3f")) | \(fmt(m["reflowMs"], "%.2f")) |\n"
    }

    md += "\n> Higher is better for `↑` columns; lower is better for `↓` columns.\n"
    md += "> Notes: `@xterm/headless` parses asynchronously via `write(data, cb)` so each write awaits its completion callback. Snapshot timing measures extracting & iterating all 4,800 styled cells of a dense `120×40` viewport across the engine/JS boundary.\n"
    return md
  }

  // Self-contained Node ESM benchmark harness executed by `dev compare-wasm`.
  private static let harnessScript = #"""
import fs from "fs";
import path from "path";
import zlib from "zlib";
import crypto from "crypto";
import { createRequire } from "module";

const [wasmPath, depsDir, roundsArg, resultPath] = process.argv.slice(2);
const ROUNDS = Math.max(1, Number(roundsArg) || 5);
const COLS = 120;
const ROWS = 40;
const SCROLLBACK = 10000;

const require = createRequire(path.join(depsDir, "package.json"));
const encoder = new TextEncoder();
const decoder = new TextDecoder();

// Allow browser-oriented Wasm loaders (ghostty-web, @wterm/ghostty) to fetch local file paths in Node.
const origFetch = globalThis.fetch;
globalThis.fetch = async (url, opts) => {
  const s = String(url);
  if (s.startsWith("/") || s.startsWith("file://")) {
    const filePath = s.startsWith("file://") ? new URL(s) : s;
    const data = fs.readFileSync(filePath);
    return new Response(data, { status: 200, headers: { "content-type": "application/wasm" } });
  }
  return origFetch(url, opts);
};

function median(values) {
  const sorted = [...values].sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  return sorted.length % 2 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
}

function measureSizes(filePath) {
  const raw = fs.readFileSync(filePath);
  const gzip = zlib.gzipSync(raw, { level: 6 });
  const brotli = zlib.brotliCompressSync(raw, {
    params: { [zlib.constants.BROTLI_PARAM_QUALITY]: 6 },
  });
  return { raw: raw.length, gzip: gzip.length, brotli: brotli.length };
}

function chunkBuffer(buf, chunkSize = 65536) {
  const chunks = [];
  for (let off = 0; off < buf.length; off += chunkSize) {
    chunks.push(buf.subarray(off, Math.min(off + chunkSize, buf.length)));
  }
  return chunks;
}

// MARK: - Shared deterministic workloads (identical Uint8Array inputs for all engines)

function buildWorkloads() {
  // 1. Plain ASCII log stream (~8 MB)
  const asciiLine = "2026-12-29T17:45:01.123Z INFO  worker.queue processed request_id=9f8a7b6c5d latency_ms=1.42 status=200\r\n";
  const asciiRepeat = Math.ceil((8 * 1048576) / asciiLine.length);
  const asciiBytes = encoder.encode(asciiLine.repeat(asciiRepeat));

  // 2. Dense ANSI 24-bit TrueColor + SGR stream (~6 MB)
  const sgrLines = [];
  for (let i = 0; i < 64; i++) {
    const r = (i * 19) % 256, g = (i * 43) % 256, b = (255 - i * 3) % 256;
    sgrLines.push(
      `\x1b[1;38;2;${r};${g};${b}m[mod_${String(i).padStart(2, "0")}]\x1b[0m ` +
      `\x1b[3;38;2;180;181;186msrc/engine/parser_${i}.swift:\x1b[4;38;2;250;204;21m${i * 17}\x1b[0m ` +
      `\x1b[48;2;27;28;31;38;2;74;222;128m PASS \x1b[0m diff=+42/-18\r\n`
    );
  }
  const sgrBlock = sgrLines.join("");
  const sgrBytes = encoder.encode(sgrBlock.repeat(Math.ceil((6 * 1048576) / Buffer.byteLength(sgrBlock))));

  // 3. Unicode 18 / CJK / Hangul / ZWJ emoji / combining marks (~3 MB)
  const uniLine =
    "\x1b[38;2;250;204;21m日本語ターミナル\x1b[0m 웹어셈블리 " +
    "👨‍👩‍👧‍👦 👩🏽‍🔬 🇳🇴 🇯🇵 e\u0301a\u0308n\u0303 " +
    "┌───┬───┐ ▁▂▃▄▅▆▇█ HelgeTerminal-Wasm\r\n";
  const uniBytes = encoder.encode(uniLine.repeat(Math.ceil((3 * 1048576) / Buffer.byteLength(uniLine))));

  // 4. Alt-screen TUI full-viewport repaints (400 frames x 120x40)
  const tuiFrames = [];
  for (let f = 0; f < 400; f++) {
    let frame = "\x1b[H";
    for (let r = 0; r < ROWS; r++) {
      const pct = (f * 7 + r * 3) % 100;
      const barLen = Math.floor((pct / 100) * 32);
      const col = pct > 75 ? "248;113;113" : pct > 45 ? "250;204;21" : "74;222;128";
      frame += `\x1b[${r + 1};1H\x1b[38;2;142;143;150mPID ${String(1000 + r).padStart(4)} \x1b[38;2;230;230;230mworker-${String((r + f) % 99).padStart(2, "0")}  \x1b[38;2;${col}m${"█".repeat(barLen)}${"░".repeat(32 - barLen)}\x1b[0m ${String(pct).padStart(3)}%  mem=${(12 + (r * 3 + f) % 90).toFixed(1)}MB\x1b[K`;
    }
    tuiFrames.push(encoder.encode(frame));
  }

  // 5. Dense styled viewport for snapshot extraction
  let snapPayload = "\x1b[2J\x1b[H";
  for (let r = 0; r < ROWS; r++) {
    snapPayload += `\x1b[${r + 1};1H\x1b[1;38;2;250;204;21m[${String(r).padStart(2, "0")}]\x1b[0m `;
    for (let c = 0; c < 11; c++) {
      snapPayload += `\x1b[38;2;${(r * 6 + c * 20) % 256};${(180 + c * 6) % 256};220mcell_${c}_${r % 10} \x1b[0m`;
    }
  }
  const snapBytes = encoder.encode(snapPayload);

  // 6. Scrollback reflow payload (4,000 wrapped 140-char lines)
  const reflowLines = [];
  for (let i = 0; i < 4000; i++) {
    reflowLines.push(
      `\x1b[38;2;250;204;21m[${String(i).padStart(4, "0")}]\x1b[0m ` +
      `The quick brown fox jumps over the lazy dog while reflowing wrapped scrollback line ${i} across changing column widths (日本語テスト 🚀).\r\n`
    );
  }
  const reflowBytes = encoder.encode(reflowLines.join(""));

  return {
    ascii: { bytes: asciiBytes, chunks: chunkBuffer(asciiBytes) },
    sgr: { bytes: sgrBytes, chunks: chunkBuffer(sgrBytes) },
    unicode: { bytes: uniBytes, chunks: chunkBuffer(uniBytes) },
    tui: { enter: encoder.encode("\x1b[?1049h"), exit: encoder.encode("\x1b[?1049l"), frames: tuiFrames },
    snapBytes,
    reflow: { bytes: reflowBytes, chunks: chunkBuffer(reflowBytes) },
  };
}

// MARK: - Helge Terminal Wasm adapter

function instantiateHelge(wasmBytes) {
  let memory = null;
  const dv = () => new DataView(memory.buffer);
  const u8 = () => new Uint8Array(memory.buffer);
  const EBADF = 8, ENOSYS = 52;
  const wasi = {
    args_sizes_get(a, b) { dv().setUint32(a, 0, true); dv().setUint32(b, 0, true); return 0; },
    args_get() { return 0; },
    environ_sizes_get(a, b) { dv().setUint32(a, 0, true); dv().setUint32(b, 0, true); return 0; },
    environ_get() { return 0; },
    clock_res_get(i, p) { dv().setBigUint64(p, 1000n, true); return 0; },
    clock_time_get(i, r, p) {
      const ns = i === 0 ? BigInt(Date.now()) * 1000000n : BigInt(Math.round(performance.now() * 1e6));
      dv().setBigUint64(p, ns, true); return 0;
    },
    random_get(b, l) { crypto.randomFillSync(u8().subarray(b, b + l)); return 0; },
    fd_write(fd, ip, il, nw) {
      let t = 0; const v = dv();
      for (let i = 0; i < il; i++) t += v.getUint32(ip + i * 8 + 4, true);
      v.setUint32(nw, t, true); return 0;
    },
    fd_fdstat_get(fd, p) { if (fd > 2) return EBADF; dv().setUint8(p, 2); return 0; },
    fd_prestat_get() { return EBADF; }, fd_prestat_dir_name() { return EBADF; },
    fd_close() { return 0; }, fd_read() { return EBADF; }, fd_seek() { return EBADF; },
    fd_tell() { return EBADF; }, fd_sync() { return 0; }, fd_pread() { return EBADF; },
    fd_readdir() { return EBADF; }, fd_fdstat_set_flags() { return 0; },
    fd_filestat_get() { return EBADF; }, fd_filestat_set_size() { return EBADF; },
    fd_filestat_set_times() { return EBADF; },
    path_create_directory() { return ENOSYS; }, path_filestat_get() { return ENOSYS; },
    path_filestat_set_times() { return ENOSYS; }, path_link() { return ENOSYS; },
    path_open() { return ENOSYS; }, path_readlink() { return ENOSYS; },
    path_remove_directory() { return ENOSYS; }, path_rename() { return ENOSYS; },
    path_symlink() { return ENOSYS; }, path_unlink_file() { return ENOSYS; },
    poll_oneoff() { return ENOSYS; },
    proc_exit(c) { throw new Error("WASI exit " + c); },
  };
  const mod = new WebAssembly.Module(wasmBytes);
  const inst = new WebAssembly.Instance(mod, { wasi_snapshot_preview1: wasi });
  memory = inst.exports.memory;
  inst.exports._initialize();
  return inst;
}

function makeHelgeEngine(wasmBytes) {
  let sharedInst = null;
  return {
    name: "Helge Terminal (Wasm)",
    version: "0.8.2-wasm",
    language: "Swift 6.4 -> WASI",
    size: measureSizes(wasmPath),
    async coldInit() {
      const t0 = performance.now();
      const inst = instantiateHelge(wasmBytes);
      const h = inst.exports.tw_create(COLS, ROWS);
      const ms = performance.now() - t0;
      inst.exports.tw_destroy(h);
      return ms;
    },
    async create() {
      if (!sharedInst) sharedInst = instantiateHelge(wasmBytes);
      const ex = sharedInst.exports;
      const h = ex.tw_create(COLS, ROWS);
      let scratchPtr = ex.tw_alloc(131072);
      let scratchCap = 131072;
      return {
        async write(bytes) {
          if (bytes.length > scratchCap) {
            ex.tw_free(scratchPtr);
            scratchPtr = ex.tw_alloc(bytes.length);
            scratchCap = bytes.length;
          }
          new Uint8Array(ex.memory.buffer, scratchPtr, bytes.length).set(bytes);
          ex.tw_feed(h, scratchPtr, bytes.length, performance.now());
        },
        resize(c, r) { ex.tw_resize(h, c, r, 9, 19); },
        snapshot() {
          ex.tw_snapshot(h, performance.now());
          const ptr = ex.tw_output_ptr(), len = ex.tw_output_len();
          const dv = new DataView(ex.memory.buffer, ptr, len);
          const cols = dv.getInt32(16, true), rows = dv.getInt32(20, true);
          const cellsOff = dv.getUint32(104, true);
          let checksum = 0;
          const count = cols * rows;
          for (let i = 0; i < count; i++) {
            const o = cellsOff + i * 32;
            const attrs = dv.getUint32(o + 12, true);
            const code = (attrs & (1 << 25)) !== 0 ? dv.getUint32(o + 16, true) : (dv.getUint32(o + 20, true) & 0xffff);
            checksum = (checksum + dv.getUint32(o, true) + attrs + code) | 0;
          }
          return checksum;
        },
        dispose() {
          ex.tw_free(scratchPtr);
          ex.tw_destroy(h);
        },
      };
    },
  };
}

// MARK: - ghostty-web adapter

async function makeGhosttyWebEngine() {
  const pkg = JSON.parse(fs.readFileSync(path.join(depsDir, "node_modules/ghostty-web/package.json"), "utf8"));
  const gw = await import(path.join(depsDir, "node_modules/ghostty-web/dist/ghostty-web.js"));
  const gwWasmPath = path.join(depsDir, "node_modules/ghostty-web/dist/ghostty-vt.wasm");
  return {
    name: "ghostty-web",
    version: pkg.version,
    language: "Zig (libghostty-vt) -> Wasm",
    size: measureSizes(gwWasmPath),
    async coldInit() {
      const t0 = performance.now();
      const g = await gw.Ghostty.load(gwWasmPath);
      const t = g.createTerminal(COLS, ROWS, { scrollbackLimit: SCROLLBACK });
      const ms = performance.now() - t0;
      t.free();
      return ms;
    },
    async create() {
      const inst = await gw.Ghostty.load(gwWasmPath);
      const t = inst.createTerminal(COLS, ROWS, { scrollbackLimit: SCROLLBACK });
      return {
        async write(bytes) { t.write(bytes); },
        resize(c, r) { t.resize(c, r); },
        snapshot() {
          t.update();
          const cells = t.getViewport();
          let checksum = 0;
          for (let i = 0; i < cells.length; i++) {
            const c = cells[i];
            checksum = (checksum + c.codepoint + c.fg_r + c.flags) | 0;
          }
          t.markClean();
          return checksum;
        },
        dispose() { t.free(); },
      };
    },
  };
}

// MARK: - @wterm/ghostty adapter

async function makeWtermGhosttyEngine() {
  const pkg = JSON.parse(fs.readFileSync(path.join(depsDir, "node_modules/@wterm/ghostty/package.json"), "utf8"));
  const wg = await import(path.join(depsDir, "node_modules/@wterm/ghostty/dist/index.js"));
  const wgWasmPath = path.join(depsDir, "node_modules/@wterm/ghostty/wasm/ghostty-vt.wasm");
  return {
    name: "@wterm/ghostty",
    version: pkg.version,
    language: "Zig (libghostty-vt) -> Wasm",
    size: measureSizes(wgWasmPath),
    async coldInit() {
      const t0 = performance.now();
      const core = await wg.GhosttyCore.load({ wasmPath: wgWasmPath, scrollbackLines: SCROLLBACK });
      core.init(COLS, ROWS);
      const ms = performance.now() - t0;
      core.dispose();
      return ms;
    },
    async create() {
      const core = await wg.GhosttyCore.load({ wasmPath: wgWasmPath, scrollbackLines: SCROLLBACK });
      core.init(COLS, ROWS);
      return {
        async write(bytes) { core.writeRaw(bytes); },
        resize(c, r) { core.resize(c, r); },
        snapshot() {
          const rows = core.getRows(), cols = core.getCols();
          let checksum = 0;
          for (let r = 0; r < rows; r++) {
            for (let c = 0; c < cols; c++) {
              const cell = core.getCell(r, c);
              checksum = (checksum + (typeof cell.char === "number" ? cell.char : 0) + (cell.fg || 0)) | 0;
            }
          }
          core.clearDirty();
          return checksum;
        },
        dispose() { core.dispose(); },
      };
    },
  };
}

// MARK: - @xterm/headless adapter

function makeXtermEngine() {
  const pkg = JSON.parse(fs.readFileSync(path.join(depsDir, "node_modules/@xterm/headless/package.json"), "utf8"));
  const xtermPkg = require("@xterm/headless");
  const jsPath = path.join(depsDir, "node_modules/@xterm/headless/lib-headless/xterm-headless.mjs");
  return {
    name: "@xterm/headless",
    version: pkg.version,
    language: "TypeScript / JS (V8 JIT)",
    size: measureSizes(jsPath),
    async coldInit() {
      const t0 = performance.now();
      const t = new xtermPkg.Terminal({ cols: COLS, rows: ROWS, scrollback: SCROLLBACK, allowProposedApi: true });
      const ms = performance.now() - t0;
      t.dispose();
      return ms;
    },
    async create() {
      const t = new xtermPkg.Terminal({ cols: COLS, rows: ROWS, scrollback: SCROLLBACK, allowProposedApi: true });
      const reusableCell = t.buffer.active.getNullCell();
      return {
        write(bytes) {
          return new Promise((resolve) => t.write(bytes, resolve));
        },
        resize(c, r) { t.resize(c, r); },
        snapshot() {
          const buf = t.buffer.active;
          const baseY = buf.viewportY;
          let checksum = 0;
          for (let r = 0; r < t.rows; r++) {
            const line = buf.getLine(baseY + r);
            if (!line) continue;
            for (let c = 0; c < t.cols; c++) {
              const cell = line.getCell(c, reusableCell);
              if (cell) checksum = (checksum + cell.getCode() + cell.getFgColor()) | 0;
            }
          }
          return checksum;
        },
        dispose() { t.dispose(); },
      };
    },
  };
}

// MARK: - Runner

async function benchmarkEngine(engine, workloads) {
  // Cold init (median of 5)
  const coldRuns = [];
  for (let i = 0; i < 5; i++) coldRuns.push(await engine.coldInit());

  // Warmup
  {
    const w = await engine.create();
    await w.write(workloads.sgr.chunks[0]);
    w.snapshot();
    w.resize(60, ROWS);
    w.resize(COLS, ROWS);
    w.dispose();
  }

  async function runWorkload(fn) {
    const vals = [];
    for (let round = 0; round < ROUNDS; round++) {
      try {
        vals.push(await fn());
      } catch (err) {
        return { value: `crash (${err?.message || "trap"})`, samples: [] };
      }
    }
    return { value: median(vals), samples: vals };
  }

  const ascii = await runWorkload(async () => {
    const t = await engine.create();
    const t0 = performance.now();
    for (const ch of workloads.ascii.chunks) await t.write(ch);
    const dt = (performance.now() - t0) / 1000;
    t.dispose();
    return (workloads.ascii.bytes.length / 1048576) / dt;
  });

  const sgr = await runWorkload(async () => {
    const t = await engine.create();
    const t0 = performance.now();
    for (const ch of workloads.sgr.chunks) await t.write(ch);
    const dt = (performance.now() - t0) / 1000;
    t.dispose();
    return (workloads.sgr.bytes.length / 1048576) / dt;
  });

  const unicode = await runWorkload(async () => {
    const t = await engine.create();
    const t0 = performance.now();
    for (const ch of workloads.unicode.chunks) await t.write(ch);
    const dt = (performance.now() - t0) / 1000;
    t.dispose();
    return (workloads.unicode.bytes.length / 1048576) / dt;
  });

  const tui = await runWorkload(async () => {
    const t = await engine.create();
    await t.write(workloads.tui.enter);
    const t0 = performance.now();
    for (const frame of workloads.tui.frames) await t.write(frame);
    const dt = (performance.now() - t0) / 1000;
    await t.write(workloads.tui.exit);
    t.dispose();
    return workloads.tui.frames.length / dt;
  });

  const snapshot = await runWorkload(async () => {
    const t = await engine.create();
    await t.write(workloads.snapBytes);
    let sink = 0;
    const iters = 400;
    const t0 = performance.now();
    for (let i = 0; i < iters; i++) sink ^= t.snapshot();
    const dt = performance.now() - t0;
    if (sink === 0xdeadbeef) process.stderr.write("");
    t.dispose();
    return dt / iters;
  });

  const reflow = await runWorkload(async () => {
    const t = await engine.create();
    for (const ch of workloads.reflow.chunks) await t.write(ch);
    const t0 = performance.now();
    t.resize(60, ROWS);
    t.resize(140, ROWS);
    t.resize(80, ROWS);
    t.resize(COLS, ROWS);
    const dt = performance.now() - t0;
    t.dispose();
    return dt;
  });

  return {
    name: engine.name,
    version: engine.version,
    language: engine.language,
    size: engine.size,
    coldInitMs: median(coldRuns),
    metrics: {
      asciiMBps: ascii.value,
      sgrMBps: sgr.value,
      unicodeMBps: unicode.value,
      tuiFps: tui.value,
      snapshotMs: snapshot.value,
      reflowMs: reflow.value,
    },
    samples: {
      asciiMBps: ascii.samples,
      sgrMBps: sgr.samples,
      unicodeMBps: unicode.samples,
      tuiFps: tui.samples,
      snapshotMs: snapshot.samples,
      reflowMs: reflow.samples,
      coldRuns,
    },
  };
}

const workloads = buildWorkloads();
const wasmBytes = fs.readFileSync(wasmPath);

const engines = [
  makeHelgeEngine(wasmBytes),
  await makeGhosttyWebEngine(),
  await makeWtermGhosttyEngine(),
  makeXtermEngine(),
];

const results = [];
for (const eng of engines) {
  results.push(await benchmarkEngine(eng, workloads));
}

fs.writeFileSync(resultPath, JSON.stringify({
  grid: { cols: COLS, rows: ROWS, scrollback: SCROLLBACK },
  workloads: {
    asciiBytes: workloads.ascii.bytes.length,
    sgrBytes: workloads.sgr.bytes.length,
    unicodeBytes: workloads.unicode.bytes.length,
    tuiFrames: workloads.tui.frames.length,
    reflowBytes: workloads.reflow.bytes.length,
  },
  engines: results,
}, null, 2));
"""#
}
