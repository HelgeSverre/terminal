import CryptoKit
import Darwin
import Foundation

/// Builds `TerminalWasm.wasm` and serves `Examples/WasmDemo` over loopback HTTP
/// with an optional local WebSocket PTY bridge at `/pty`.
enum WasmDemo {
  static let command = Command(
    name: "wasm-demo",
    usage: "[--port N] [--build-only] [--no-build] [--no-open] [--sdk NAME]",
    summary: "Build TerminalWasm.wasm and serve the interactive browser demo.",
    run: run)

  static let defaultSDK = "swift-6.4.4-RELEASE_wasm"

  static func run(_ arguments: [String]) throws {
    let options = try Options(
      arguments,
      flags: ["--build-only", "--no-build", "--no-open"],
      values: ["--port", "--sdk"],
      command: command)
    guard options.positionals.isEmpty else { throw Failure.usage(command) }

    let sdk = options.values["--sdk"] ?? defaultSDK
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
    let wasmPath = root + "/target/swiftpm/wasm/release/TerminalWasm.wasm"
    let demoDir = root + "/Examples/WasmDemo"

    if !options.flags.contains("--no-build") {
      try buildWasm(root: root, sdk: sdk)
    }
    guard FileManager.default.fileExists(atPath: wasmPath) else {
      throw Failure("missing \(wasmPath) — run without --no-build first")
    }
    if let attrs = try? FileManager.default.attributesOfItem(atPath: wasmPath),
       let bytes = attrs[.size] as? NSNumber {
      let mb = Double(bytes.int64Value) / 1_048_576.0
      print(String(format: "Wasm ready: %@ (%.2f MB)", wasmPath, mb))
    }
    if options.flags.contains("--build-only") { return }

    guard FileManager.default.fileExists(atPath: demoDir + "/index.html") else {
      throw Failure("missing \(demoDir)/index.html")
    }

    try serve(port: port, demoDir: demoDir, wasmPath: wasmPath, openBrowser: !options.flags.contains("--no-open"))
  }

  private static func buildWasm(root: String, sdk: String) throws {
    let sdkCheck = try runCommand(["/usr/bin/xcrun", "swift", "sdk", "list"], directory: root)
    if !sdkCheck.output.contains(sdk) {
      throw Failure(
        "Swift WebAssembly SDK '\(sdk)' is not installed.\n"
        + "Install it with:\n"
        + "  swift sdk install https://download.swift.org/swift-6.4.4-release/wasm-sdk/swift-6.4.4-RELEASE/swift-6.4.4-RELEASE_wasm.artifactbundle.tar.gz --checksum 01e9c7af493f398d545050d5279901fff0fd9f3d0bd2fb345fd5ea862063a734")
    }
    print("Building TerminalWasm.wasm with SDK \(sdk)...")
    let ok = try runInherited(
      [
        "/usr/bin/xcrun", "swift", "build",
        "-c", "release",
        "--swift-sdk", sdk,
        "--target", "TerminalWasm",
        "--scratch-path", root + "/target/swiftpm/wasm",
        "-Xlinker", "--strip-all",
        "-Xlinker", "--gc-sections",
      ],
      directory: root)
    guard ok else { throw Failure("swift build for TerminalWasm failed") }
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
