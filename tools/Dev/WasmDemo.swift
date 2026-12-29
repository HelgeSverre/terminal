import CryptoKit
import Darwin
import Foundation

/// Builds `TerminalWasm.wasm` and serves `Examples/WasmDemo` over loopback HTTP
/// with an optional local WebSocket PTY bridge at `/pty`.
enum WasmDemo {
  static let command = Command(
    name: "wasm-demo",
    usage: "[--port N] [--build-only] [--check] [--no-build] [--no-open] [--no-wasm-opt] [--require-wasm-opt] [--allow-bloat] [--sdk NAME]",
    summary: "Build, verify, and serve TerminalWasm.wasm and the interactive browser demo.",
    run: run)

  static let defaultSDK = "swift-6.4.4-RELEASE_wasm"

  /// Static libraries that must never be linked into `TerminalWasm.wasm`.
  /// Regressing any of these adds 0.4–6.6 MB of dead code to the Wasm bundle.
  static let forbiddenStaticLibraries = [
    "libFoundationEssentials.a",
    "lib_FoundationCollections.a",
    "libswift_RegexParser.a",
    "libswift_StringProcessing.a",
    "libswift_Concurrency.a",
    "libswiftObservation.a",
  ]

  /// Hard size gates enforced by `just wasm-check`.
  static let maximumRawBytes = 5_767_168     // 5.50 MB (headroom above ~4.47 MB)
  static let maximumBrotliBytes = 1_887_437  // 1.80 MB at Q6 (headroom above ~1.44 MB)

  static func rawArtifactPath(root: String) -> String {
    root + "/target/swiftpm/wasm/release/TerminalWasm.wasm"
  }

  static func mapArtifactPath(root: String) -> String {
    root + "/target/swiftpm/wasm/TerminalWasm.map"
  }

  static func artifactPath(root: String) -> String {
    root + "/dist/wasm/TerminalWasm.wasm"
  }

  static func run(_ arguments: [String]) throws {
    let options = try Options(
      arguments,
      flags: ["--build-only", "--check", "--no-build", "--no-open", "--no-wasm-opt", "--require-wasm-opt", "--allow-bloat"],
      values: ["--port", "--sdk"],
      command: command)
    guard options.positionals.isEmpty else { throw Failure.usage(command) }

    let sdk = options.values["--sdk"] ?? defaultSDK
    let isCheck = options.flags.contains("--check")
    let port: UInt16
    if let rawPort = options.values["--port"] {
      guard let parsed = UInt16(rawPort), parsed > 0 else {
        throw Failure("invalid port: \(rawPort)")
      }
      port = parsed
    } else {
      port = 8787
    }

    let root = Repository.root
    let wasmPath = artifactPath(root: root)
    let demoDir = root + "/Examples/WasmDemo"

    if !options.flags.contains("--no-build") {
      try buildWasm(
        root: root,
        sdk: sdk,
        runWasmOpt: !options.flags.contains("--no-wasm-opt"),
        requireWasmOpt: options.flags.contains("--require-wasm-opt") || isCheck,
        allowBloat: options.flags.contains("--allow-bloat"))
    }
    guard FileManager.default.fileExists(atPath: wasmPath) else {
      throw Failure("missing \(wasmPath) — run `just wasm-build` first")
    }
    if let attrs = try? FileManager.default.attributesOfItem(atPath: wasmPath),
       let bytes = attrs[.size] as? NSNumber {
      let mb = Double(bytes.int64Value) / 1_048_576.0
      print(String(format: "Wasm ready: %@ (%.2f MB)", wasmPath, mb))
    }
    if isCheck {
      try verifyWasm(wasmPath: wasmPath)
      return
    }
    if options.flags.contains("--build-only") { return }

    guard FileManager.default.fileExists(atPath: demoDir + "/index.html") else {
      throw Failure("missing \(demoDir)/index.html")
    }

    try serve(port: port, demoDir: demoDir, wasmPath: wasmPath, openBrowser: !options.flags.contains("--no-open"))
  }

  private static func findWasmOpt() -> String? {
    for candidate in ["/opt/homebrew/bin/wasm-opt", "/usr/local/bin/wasm-opt"] {
      if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
    }
    if let res = try? runCommand(["/usr/bin/env", "which", "wasm-opt"]), res.succeeded {
      let path = res.output.trimmingCharacters(in: .whitespacesAndNewlines)
      if !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) { return path }
    }
    return nil
  }

  private static func buildWasm(
    root: String,
    sdk: String,
    runWasmOpt: Bool,
    requireWasmOpt: Bool,
    allowBloat: Bool
  ) throws {
    let sdkCheck = try runCommand(["/usr/bin/xcrun", "swift", "sdk", "list"], directory: root)
    if !sdkCheck.output.contains(sdk) {
      throw Failure(
        "Swift WebAssembly SDK '\(sdk)' is not installed.\n"
        + "Install it with:\n"
        + "  swift sdk install https://download.swift.org/swift-6.4.4-release/wasm-sdk/swift-6.4.4-RELEASE/swift-6.4.4-RELEASE_wasm.artifactbundle.tar.gz --checksum 01e9c7af493f398d545050d5279901fff0fd9f3d0bd2fb345fd5ea862063a734")
    }
    let mapPath = mapArtifactPath(root: root)
    let outPath = artifactPath(root: root)

    try FileManager.default.createDirectory(
      atPath: (mapPath as NSString).deletingLastPathComponent,
      withIntermediateDirectories: true)

    print("Building TerminalWasm.wasm with SDK \(sdk)...")
    let ok = try runInherited(
      [
        "/usr/bin/xcrun", "swift", "build",
        "-c", "release",
        "--swift-sdk", sdk,
        "--target", "TerminalWasm",
        "--scratch-path", root + "/target/swiftpm/wasm",
        "--jobs", "3",
        "-Xswiftc", "-Xfrontend", "-Xswiftc", "-disable-reflection-metadata",
        "-Xswiftc", "-Xfrontend", "-Xswiftc", "-disable-implicit-string-processing-module-import",
        "-Xlinker", "--strip-all",
        "-Xlinker", "--gc-sections",
        "-Xlinker", "--Map=" + mapPath,
      ],
      directory: root)
    guard ok else { throw Failure("swift build for TerminalWasm failed") }
    let primaryRawPath = rawArtifactPath(root: root)
    let fallbackRawPath = root + "/target/swiftpm/wasm/out/Products/Release-webassembly-wasm32/TerminalWasm.wasm"
    let rawPath = FileManager.default.fileExists(atPath: primaryRawPath) ? primaryRawPath : fallbackRawPath
    guard FileManager.default.fileExists(atPath: rawPath) else {
      throw Failure("swift build succeeded but \(primaryRawPath) is missing")
    }

    if !allowBloat, FileManager.default.fileExists(atPath: mapPath) {
      let mapContents = try String(contentsOfFile: mapPath, encoding: .utf8)
      let found = forbiddenStaticLibraries.filter { mapContents.contains($0) }
      if !found.isEmpty {
        throw Failure(
          "TerminalWasm.wasm linked forbidden runtime libraries: \(found.joined(separator: ", ")).\n"
          + "Inspect \(mapPath) to find the caller (common cause: importing FoundationEssentials, "
          + "calling ContinuousClock, or calling String.contains(String) from _StringProcessing). "
          + "Pass --allow-bloat to bypass temporarily.")
      }
    }

    let outDir = (outPath as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

    let rawSize = (try? FileManager.default.attributesOfItem(atPath: rawPath)[.size] as? NSNumber)?.int64Value ?? 0

    if runWasmOpt {
      if let wasmOpt = findWasmOpt() {
        let rawDate = (try? FileManager.default.attributesOfItem(atPath: rawPath)[.modificationDate] as? Date) ?? .distantFuture
        let outDate = (try? FileManager.default.attributesOfItem(atPath: outPath)[.modificationDate] as? Date) ?? .distantPast
        if !FileManager.default.fileExists(atPath: outPath) || rawDate > outDate {
          let tmpPath = outPath + ".tmp"
          try? FileManager.default.removeItem(atPath: tmpPath)
          print("Optimizing Wasm with wasm-opt -O3...")
          let optOk = try runInherited(
            [
              wasmOpt, "-O3",
              "--enable-bulk-memory",
              "--enable-sign-ext",
              "--enable-mutable-globals",
              "--enable-nontrapping-float-to-int",
              "--enable-simd",
              "--strip-debug",
              "--strip-producers",
              rawPath,
              "-o", tmpPath,
            ],
            directory: root)
          guard optOk else {
            try? FileManager.default.removeItem(atPath: tmpPath)
            throw Failure("wasm-opt -O3 failed")
          }
          try? FileManager.default.removeItem(atPath: outPath)
          try FileManager.default.moveItem(atPath: tmpPath, toPath: outPath)
          let optSize = (try? FileManager.default.attributesOfItem(atPath: outPath)[.size] as? NSNumber)?.int64Value ?? 0
          let pct = rawSize > 0 ? (1.0 - Double(optSize) / Double(rawSize)) * 100.0 : 0.0
          print(String(
            format: "wasm-opt -O3: %.2f MB -> %.2f MB (-%.1f%%)",
            Double(rawSize) / 1_048_576.0, Double(optSize) / 1_048_576.0, pct))
        }
      } else if requireWasmOpt {
        throw Failure("wasm-opt (binaryen) is required for --check / --require-wasm-opt. Install with: brew install binaryen")
      } else {
        print("Warning: wasm-opt not found on PATH (install with `brew install binaryen` to shrink Wasm by ~35%). Copying unoptimized binary.")
        try? FileManager.default.removeItem(atPath: outPath)
        try FileManager.default.copyItem(atPath: rawPath, toPath: outPath)
      }
    } else {
      try? FileManager.default.removeItem(atPath: outPath)
      try FileManager.default.copyItem(atPath: rawPath, toPath: outPath)
    }
  }

  private static func verifyWasm(wasmPath: String) throws {
    let nodeCheck = try runCommand(["/usr/bin/env", "node", "--version"])
    guard nodeCheck.succeeded else {
      throw Failure("node is required on PATH to run Wasm verification")
    }
    print("Verifying TerminalWasm.wasm size budgets and runtime exports via Node...")
    let script = #"""
const fs = require("fs"), zlib = require("zlib"), crypto = require("crypto");
const [wasmPath, maxRawArg, maxBrArg] = process.argv.slice(1);
const maxRaw = Number(maxRawArg), maxBr = Number(maxBrArg);
const raw = fs.readFileSync(wasmPath);
const gzip = zlib.gzipSync(raw, { level: 6 });
const br6 = zlib.brotliCompressSync(raw, { params: { [zlib.constants.BROTLI_PARAM_QUALITY]: 6 } });
const fmtMB = (b) => (b / 1048576).toFixed(2) + " MB";
console.log(`Size check: raw=${fmtMB(raw.length)} (limit ${fmtMB(maxRaw)}), gzip=${fmtMB(gzip.length)}, brotli(q6)=${fmtMB(br6.length)} (limit ${fmtMB(maxBr)})`);
if (raw.length > maxRaw) throw new Error(`Raw Wasm size ${raw.length} exceeds limit ${maxRaw}`);
if (br6.length > maxBr) throw new Error(`Brotli-Q6 Wasm size ${br6.length} exceeds limit ${maxBr}`);

let memory = null;
const dv = () => new DataView(memory.buffer), u8 = () => new Uint8Array(memory.buffer);
const enc = new TextEncoder(), dec = new TextDecoder();
const wasi = {
  args_sizes_get(a, b) { dv().setUint32(a, 0, true); dv().setUint32(b, 0, true); return 0; },
  args_get() { return 0; },
  environ_sizes_get(a, b) { dv().setUint32(a, 0, true); dv().setUint32(b, 0, true); return 0; },
  environ_get() { return 0; },
  clock_res_get(_i, p) { dv().setBigUint64(p, 1000n, true); return 0; },
  clock_time_get(i, _r, p) {
    const ns = i === 0 ? BigInt(Date.now()) * 1000000n : BigInt(Math.round(performance.now() * 1e6));
    dv().setBigUint64(p, ns, true); return 0;
  },
  random_get(b, l) { crypto.randomFillSync(u8().subarray(b, b + l)); return 0; },
  fd_write(_fd, ip, il, nw) {
    let t = 0; const v = dv();
    for (let i = 0; i < il; i++) t += v.getUint32(ip + i * 8 + 4, true);
    v.setUint32(nw, t, true); return 0;
  },
  fd_fdstat_get(fd, p) { if (fd > 2) return 8; dv().setUint8(p, 2); return 0; },
  fd_prestat_get() { return 8; }, fd_prestat_dir_name() { return 8; }, fd_close() { return 0; },
  fd_read() { return 8; }, fd_seek() { return 8; }, fd_tell() { return 8; }, fd_sync() { return 0; },
  fd_pread() { return 8; }, fd_readdir() { return 8; }, fd_fdstat_set_flags() { return 0; },
  fd_filestat_get() { return 8; }, fd_filestat_set_size() { return 8; }, fd_filestat_set_times() { return 8; },
  path_create_directory() { return 52; }, path_filestat_get() { return 52; }, path_filestat_set_times() { return 52; },
  path_link() { return 52; }, path_open() { return 52; }, path_readlink() { return 52; },
  path_remove_directory() { return 52; }, path_rename() { return 52; }, path_symlink() { return 52; },
  path_unlink_file() { return 52; }, poll_oneoff() { return 52; },
  proc_exit(c) { throw new Error("WASI proc_exit " + c); },
};

const inst = new WebAssembly.Instance(new WebAssembly.Module(raw), { wasi_snapshot_preview1: wasi });
memory = inst.exports.memory;
inst.exports._initialize();
const ex = inst.exports;
const h = ex.tw_create(80, 24);
if (!h) throw new Error("tw_create failed");
const ptr = ex.tw_alloc(65536);
const feedStr = (s) => {
  const b = enc.encode(s);
  new Uint8Array(ex.memory.buffer, ptr, b.length).set(b);
  const consumed = ex.tw_feed(h, ptr, b.length, performance.now());
  if (consumed !== b.length) throw new Error(`tw_feed consumed ${consumed}/${b.length}`);
};
const assert = (cond, msg) => { if (!cond) throw new Error("Assertion failed: " + msg); };

// 1. Text, TrueColor SGR, Unicode ZWJ, OSC 8 hyperlink, OSC 66 scaled, OSC 52, OSC 99, BEL, Sixel
feedStr("\x1b[1;38;2;250;204;21mHello\x1b[0m 日本語 👨‍👩‍👧‍👦 \x1b]8;;https://helgesver.re\x1b\\link\x1b]8;;\x1b\\\r\n");
feedStr("\x1b]66;s=2;BIG\x1b\\\r\n\r\n");
feedStr("\x1b]52;c;aGVsbG8=\x1b\\\x1b]99;i=1:d=0:p=title;Alert\x1b\\\x1b]99;i=1:d=1:p=body;Body\x1b\\\x07");
feedStr("\x1bPq#0;2;100;80;8#0!8~\x1b\\");
assert(ex.tw_snapshot(h, performance.now()) === 1, "tw_snapshot failed");
const sp = ex.tw_output_ptr(), sl = ex.tw_output_len();
const sdv = new DataView(ex.memory.buffer, sp, sl);
assert(sdv.getUint32(0, true) === 0x31425754, "TWB1 magic mismatch");
assert(sdv.getInt32(16, true) === 80 && sdv.getInt32(20, true) === 24, "grid mismatch");
const cellsOff = sdv.getUint32(104, true);
const firstAttrs = sdv.getUint32(cellsOff + 12, true);
assert((firstAttrs & (1 << 25)) !== 0, "expected inline scalar bit 25 on ASCII cell");
assert(sdv.getUint32(cellsOff + 16, true) === 0x48, "expected 'H' codepoint");
assert(sdv.getUint32(100, true) >= 1, "expected at least 1 decoded Sixel image placement");

// 2. Events JSON (manual serializer)
const evLen = ex.tw_take_events_json(h);
assert(evLen > 0, "empty events json");
const ev = JSON.parse(dec.decode(new Uint8Array(ex.memory.buffer, ex.tw_output_ptr(), evLen)));
assert(ev.bells === 1, `expected 1 bell, got ${ev.bells}`);
assert(ev.clipboardWrites.length === 1 && ev.clipboardWrites[0].text === "hello", "OSC 52 mismatch");
assert(ev.notifications.length === 1 && ev.notifications[0].title === "Alert", "OSC 99 mismatch");

// 3. Selection & copy
assert(ex.tw_select_range(h, 0, 0, 0, 5, 0) === 1, "tw_select_range failed");
assert(ex.tw_select_commit(h) === 1, "tw_select_commit failed");
assert(ex.tw_snapshot(h, performance.now()) === 1, "post-select snapshot failed");
const copyLen = ex.tw_select_copy(h);
assert(copyLen === 5, `expected copyLen 5, got ${copyLen}`);
const copied = dec.decode(new Uint8Array(ex.memory.buffer, ex.tw_output_ptr(), copyLen));
assert(copied === "Hello", `expected 'Hello', got '${copied}'`);

// 4. Search
const q = enc.encode("Hello");
new Uint8Array(ex.memory.buffer, ptr, q.length).set(q);
const hits = ex.tw_search(h, ptr, q.length, 1, 0, 0);
assert(hits >= 1, `expected search hits >= 1, got ${hits}`);

// 5. Reflow across 4 widths with wide CJK + emoji
ex.tw_hard_reset(h);
let reflowText = "";
for (let i = 0; i < 400; i++) reflowText += `Line ${i}: The quick brown fox jumps over the lazy dog (日本語 🚀)\r\n`;
for (let off = 0; off < reflowText.length; off += 8192) feedStr(reflowText.slice(off, off + 8192));
assert(ex.tw_resize(h, 40, 24, 9, 19) === 1, "resize 40 failed");
assert(ex.tw_resize(h, 120, 24, 9, 19) === 1, "resize 120 failed");
assert(ex.tw_resize(h, 60, 24, 9, 19) === 1, "resize 60 failed");
assert(ex.tw_resize(h, 80, 24, 9, 19) === 1, "resize 80 failed");
assert(ex.tw_snapshot(h, performance.now()) === 1, "post-reflow snapshot failed");

// 6. Input encoding
const kLen = ex.tw_encode_key(h, 0, 0, 10, 0, 0, 0, 0); // ArrowUp
assert(kLen === 3, `expected ArrowUp len 3, got ${kLen}`);

ex.tw_free(ptr);
ex.tw_destroy(h);
console.log("Wasm verification passed (size budgets, TWB1 inline scalars, Sixel, OSC 8/52/66/99, selection, search, 4x reflow, input).");
"""#
    let result = try runCommand(
      ["/usr/bin/env", "node", "-e", script, wasmPath, String(maximumRawBytes), String(maximumBrotliBytes)],
      errors: .separate)
    if !result.output.isEmpty { print(result.output, terminator: "") }
    if !result.error.isEmpty { fputs(result.error, stderr) }
    guard result.succeeded else {
      throw Failure("Wasm verification failed")
    }
  }

  private static func serve(port: UInt16, demoDir: String, wasmPath: String, openBrowser: Bool) throws {
    signal(SIGPIPE, SIG_IGN)
    let serverFD = socket(AF_INET, SOCK_STREAM, 0)
    guard serverFD >= 0 else { throw Failure(SystemFailure("socket").message) }
    defer { Darwin.close(serverFD) }

    var reuse: Int32 = 1
    setsockopt(serverFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let bound = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bound == 0 else {
      throw Failure("cannot bind 127.0.0.1:\(port): \(String(cString: strerror(errno)))")
    }
    guard listen(serverFD, 32) == 0 else {
      throw Failure(SystemFailure("listen").message)
    }

    let url = "http://127.0.0.1:\(port)/"
    print("Serving Helge Terminal Wasm Demo at \(url)")
    print("Loopback PTY WebSocket bridge ready at ws://127.0.0.1:\(port)/pty")
    print("Press Ctrl+C to stop.")
    fflush(stdout)

    if openBrowser {
      _ = try? runCommand(["/usr/bin/open", url])
    }

    while true {
      var clientAddr = sockaddr_in()
      var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
      let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          accept(serverFD, $0, &clientLen)
        }
      }
      if clientFD < 0 {
        if errno == EINTR { continue }
        throw Failure(SystemFailure("accept").message)
      }
      var noSigPipe: Int32 = 1
      setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
      DispatchQueue.global(qos: .userInitiated).async {
        handleClient(fd: clientFD, port: port, demoDir: demoDir, wasmPath: wasmPath)
      }
    }
  }

  private static func handleClient(fd: Int32, port: UInt16, demoDir: String, wasmPath: String) {
    defer { Darwin.close(fd) }
    guard let request = readHTTPHeader(fd: fd) else { return }
    let lines = request.split(separator: "\r\n", omittingEmptySubsequences: false)
    guard let first = lines.first else { return }
    let parts = first.split(separator: " ")
    guard parts.count >= 2, parts[0] == "GET" || parts[0] == "HEAD" else {
      sendHTTP(fd: fd, status: "405 Method Not Allowed", contentType: "text/plain", body: Data("Method not allowed".utf8))
      return
    }
    let isHead = parts[0] == "HEAD"

    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      headers[key] = val
    }

    let rawTarget = String(parts[1])
    let targetParts = rawTarget.split(separator: "?", maxSplits: 1).map(String.init)
    let path = targetParts[0]
    let query = targetParts.count > 1 ? targetParts[1] : ""

    if path == "/pty", headers["upgrade"]?.lowercased() == "websocket", let wsKey = headers["sec-websocket-key"] {
      if let origin = headers["origin"] {
        let allowed = ["http://127.0.0.1:\(port)", "http://localhost:\(port)"]
        guard allowed.contains(origin) else {
          sendHTTP(fd: fd, status: "403 Forbidden", contentType: "text/plain", body: Data("Origin rejected".utf8))
          return
        }
      }
      handlePtyWebSocket(fd: fd, wsKey: wsKey, query: query)
      return
    }

    let resolvedPath: String
    if path == "/" || path == "/index.html" {
      resolvedPath = demoDir + "/index.html"
    } else if path == "/TerminalWasm.wasm" {
      resolvedPath = wasmPath
    } else if path == "/AppIcon.png" {
      resolvedPath = Repository.root + "/assets/AppIcon.png"
    } else if path.hasPrefix("/fonts/") {
      let fontName = String(path.dropFirst("/fonts/".count))
      let fontMap: [String: String] = [
        "ObelMono-Regular.ttf": "Sources/TerminalFonts/Resources/Fonts/obel-mono/ObelMono-Regular.ttf",
        "ObelMono-Bold.ttf": "Sources/TerminalFonts/Resources/Fonts/obel-mono/ObelMono-Bold.ttf",
        "ObelMono-Italic.ttf": "Sources/TerminalFonts/Resources/Fonts/obel-mono/ObelMono-Italic.ttf",
        "ObelMono-BoldItalic.ttf": "Sources/TerminalFonts/Resources/Fonts/obel-mono/ObelMono-BoldItalic.ttf",
        "SymbolsNerdFontMono-Regular.ttf": "Sources/TerminalFonts/Resources/Fonts/nerd-symbols/SymbolsNerdFontMono-Regular.ttf",
      ]
      guard let relative = fontMap[fontName] else {
        sendHTTP(fd: fd, status: "404 Not Found", contentType: "text/plain", body: Data("Font not found: \(fontName)".utf8))
        return
      }
      resolvedPath = Repository.root + "/" + relative
    } else {
      let clean = path.hasPrefix("/") ? String(path.dropFirst()) : path
      guard !clean.contains(".."), !clean.contains("\\"), !clean.contains("\0") else {
        sendHTTP(fd: fd, status: "403 Forbidden", contentType: "text/plain", body: Data("Forbidden".utf8))
        return
      }
      resolvedPath = demoDir + "/" + clean
    }

    guard let data = try? Data(contentsOf: URL(fileURLWithPath: resolvedPath)) else {
      sendHTTP(fd: fd, status: "404 Not Found", contentType: "text/plain", body: Data("Not found: \(path)".utf8))
      return
    }
    sendHTTP(fd: fd, status: "200 OK", contentType: mimeType(for: resolvedPath), body: data, headOnly: isHead)
  }

  private static func readHTTPHeader(fd: Int32) -> String? {
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    let delimiter = Data("\r\n\r\n".utf8)
    while buffer.count < 16_384 {
      let n = Darwin.read(fd, &chunk, chunk.count)
      if n <= 0 { return nil }
      buffer.append(contentsOf: chunk[..<n])
      if let range = buffer.range(of: delimiter) {
        return String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
      }
    }
    return nil
  }

  private static func mimeType(for path: String) -> String {
    if path.hasSuffix(".html") { return "text/html; charset=utf-8" }
    if path.hasSuffix(".css") { return "text/css; charset=utf-8" }
    if path.hasSuffix(".js") || path.hasSuffix(".mjs") { return "application/javascript; charset=utf-8" }
    if path.hasSuffix(".wasm") { return "application/wasm" }
    if path.hasSuffix(".json") { return "application/json; charset=utf-8" }
    if path.hasSuffix(".svg") { return "image/svg+xml" }
    if path.hasSuffix(".png") { return "image/png" }
    if path.hasSuffix(".ttf") { return "font/ttf" }
    if path.hasSuffix(".woff2") { return "font/woff2" }
    return "application/octet-stream"
  }

  private static func sendHTTP(fd: Int32, status: String, contentType: String, body: Data, headOnly: Bool = false) {
    let header =
      "HTTP/1.1 \(status)\r\n"
      + "Content-Type: \(contentType)\r\n"
      + "Content-Length: \(body.count)\r\n"
      + "Cache-Control: no-cache\r\n"
      + "Connection: close\r\n\r\n"
    try? writeAll(fd, Data(header.utf8))
    if !headOnly, !body.isEmpty {
      try? writeAll(fd, body)
    }
  }

  // MARK: - Loopback RFC 6455 WebSocket PTY bridge

  private static func parseQueryInt(_ query: String, key: String, default fallback: Int) -> Int {
    for pair in query.split(separator: "&") {
      let kv = pair.split(separator: "=", maxSplits: 1)
      if kv.count == 2, kv[0] == key, let value = Int(kv[1]) {
        return value
      }
    }
    return fallback
  }

  private static func handlePtyWebSocket(fd: Int32, wsKey: String, query: String) {
    let acceptInput = wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    let digest = Insecure.SHA1.hash(data: Data(acceptInput.utf8))
    let accept = Data(digest).base64EncodedString()
    let handshake =
      "HTTP/1.1 101 Switching Protocols\r\n"
      + "Upgrade: websocket\r\n"
      + "Connection: Upgrade\r\n"
      + "Sec-WebSocket-Accept: \(accept)\r\n\r\n"
    guard (try? writeAll(fd, Data(handshake.utf8))) != nil else { return }

    let cols = max(20, min(240, parseQueryInt(query, key: "cols", default: 80)))
    let rows = max(6, min(120, parseQueryInt(query, key: "rows", default: 24)))

    guard let pty = try? PseudoTerminal() else { return }
    try? pty.setSize(rows: rows, columns: cols)

    let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    guard let childPid = try? spawnChild(
      [shell, "-l"],
      environment: [
        "TERM": "xterm-256color",
        "COLORTERM": "truecolor",
        "TERM_PROGRAM": "HelgeTerminal-Wasm",
      ],
      directory: home,
      terminal: pty.slavePath,
      leadsSession: true
    ) else {
      pty.close()
      return
    }
    pty.releaseSlave()

    defer {
      kill(-childPid, SIGHUP)
      kill(childPid, SIGTERM)
      _ = try? reap(childPid, within: 1.0)
      pty.close()
    }

    var rxBuffer = Data()
    var rawChunk = [UInt8](repeating: 0, count: 16_384)

    while true {
      var pfds = [
        pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
        pollfd(fd: pty.master, events: Int16(POLLIN), revents: 0),
      ]
      let ready = poll(&pfds, 2, 250)
      if ready < 0 {
        if errno == EINTR { continue }
        break
      }
      if ready == 0 {
        if (try? reapIfEnded(childPid)) != nil { break }
        continue
      }

      if pfds[1].revents & Int16(POLLIN | POLLHUP) != 0 {
        let n = Darwin.read(pty.master, &rawChunk, rawChunk.count)
        if n > 0 {
          if !sendWSFrame(fd: fd, opcode: 0x02, payload: Data(rawChunk[..<n])) { break }
        } else if n == 0 || (errno != EINTR && errno != EAGAIN) {
          _ = sendWSFrame(fd: fd, opcode: 0x08, payload: Data())
          break
        }
      }

      if pfds[0].revents & Int16(POLLIN | POLLHUP) != 0 {
        let n = Darwin.read(fd, &rawChunk, rawChunk.count)
        if n <= 0 { break }
        rxBuffer.append(contentsOf: rawChunk[..<n])

        var shouldClose = false
        while let frame = decodeWSFrame(from: &rxBuffer) {
          switch frame.opcode {
          case 0x02: // binary -> PTY stdin
            try? writeAll(pty.master, frame.payload)
          case 0x01: // text -> resize JSON or UTF-8 stdin
            if let obj = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
               obj["type"] as? String == "resize",
               let c = obj["cols"] as? Int, let r = obj["rows"] as? Int {
              let clampedC = max(10, min(300, c))
              let clampedR = max(4, min(150, r))
              try? pty.setSize(rows: clampedR, columns: clampedC)
              kill(-childPid, SIGWINCH)
            } else {
              try? writeAll(pty.master, frame.payload)
            }
          case 0x09: // ping -> pong
            _ = sendWSFrame(fd: fd, opcode: 0x0A, payload: frame.payload)
          case 0x08: // close
            _ = sendWSFrame(fd: fd, opcode: 0x08, payload: Data())
            shouldClose = true
          default:
            break
          }
          if shouldClose { break }
        }
        if shouldClose { break }
      }
    }
  }

  private struct WSFrame {
    let opcode: UInt8
    let payload: Data
  }

  private static func decodeWSFrame(from buffer: inout Data) -> WSFrame? {
    guard buffer.count >= 2 else { return nil }
    let bytes = [UInt8](buffer)
    let opcode = bytes[0] & 0x0F
    let masked = (bytes[1] & 0x80) != 0
    var payloadLen = UInt64(bytes[1] & 0x7F)
    var offset = 2
    if payloadLen == 126 {
      guard bytes.count >= 4 else { return nil }
      payloadLen = (UInt64(bytes[2]) << 8) | UInt64(bytes[3])
      offset = 4
    } else if payloadLen == 127 {
      guard bytes.count >= 10 else { return nil }
      payloadLen = 0
      for i in 0..<8 { payloadLen = (payloadLen << 8) | UInt64(bytes[2 + i]) }
      offset = 10
    }
    guard payloadLen <= 4 * 1024 * 1024 else { return nil }
    let maskLen = masked ? 4 : 0
    let total = offset + maskLen + Int(payloadLen)
    guard bytes.count >= total else { return nil }
    var payload = Data(bytes[(offset + maskLen)..<total])
    if masked {
      let mask = Array(bytes[offset..<(offset + 4)])
      payload.withUnsafeMutableBytes { raw in
        let dst = raw.bindMemory(to: UInt8.self)
        for i in 0..<dst.count { dst[i] ^= mask[i & 3] }
      }
    }
    buffer.removeSubrange(0..<total)
    return WSFrame(opcode: opcode, payload: payload)
  }

  private static func sendWSFrame(fd: Int32, opcode: UInt8, payload: Data) -> Bool {
    var header = Data()
    header.append(0x80 | (opcode & 0x0F))
    if payload.count < 126 {
      header.append(UInt8(payload.count))
    } else if payload.count <= 65_535 {
      header.append(126)
      header.append(UInt8((payload.count >> 8) & 0xFF))
      header.append(UInt8(payload.count & 0xFF))
    } else {
      header.append(127)
      let len = UInt64(payload.count)
      for shift in stride(from: 56, through: 0, by: -8) {
        header.append(UInt8((len >> shift) & 0xFF))
      }
    }
    do {
      try writeAll(fd, header)
      if !payload.isEmpty { try writeAll(fd, payload) }
      return true
    } catch {
      return false
    }
  }
}
