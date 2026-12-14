import AppKit
import CoreMedia
import Foundation
@preconcurrency import ScreenCaptureKit

/// Compares interactive user-perceived responsiveness across Terminal, Ghostty and Kitty:
/// 1. Key-to-photon latency (CGEvent key press -> ScreenCaptureKit frame showing pixel flip)
/// 2. 120 Hz scrollback smoothness (50k lines smooth wheel scroll -> distinct FPS & p95 frame delta)
/// 3. Resize reflow with 50k wrapped lines (AX window width resize -> SIGWINCH + DSR barrier)
enum CompareInteractive {
  static let command = Command(
    name: "compare-interactive", usage: "NEW_REPORT_DIRECTORY",
    summary: "Compare key-to-photon latency, 120 Hz scrollback smoothness, and 50k-line resize reflow across Terminal, Ghostty and Kitty.",
    run: run)

  static let driverSource = Repository.path("Benchmarks/TerminalBench/interactive-bench.c")

  /// Lightweight 240 Hz ScreenCaptureKit observer for a single window rect.
  private final class WindowFrameObserver: NSObject, SCStreamOutput, SCStreamDelegate {
    private let display: SCDisplay
    private let scale = 0.5
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "dev.interactive-watch")
    private let lock = NSLock()
    private var region: (x: Int, y: Int, width: Int, height: Int)
    private var lastHash: UInt64 = 0
    private var lastFrameAt: UInt64 = 0
    private var hasLast = false

    // Key-to-photon state
    private var waitingMagenta: Bool? = nil
    private var flippedAt: UInt64? = nil

    // Scroll smoothness state
    private var recordingScroll = false
    private var scrollFrameTimes: [UInt64] = []

    init(display: SCDisplay, windowFrame: CGRect) {
      self.display = display
      let origin = display.frame.origin
      self.region = (
        max(0, Int((windowFrame.minX - origin.x) * scale)),
        max(0, Int((windowFrame.minY - origin.y) * scale)),
        max(1, Int(windowFrame.width * scale)),
        max(1, Int(windowFrame.height * scale))
      )
    }

    func start() throws {
      let config = SCStreamConfiguration()
      config.width = Int(Double(display.width) * scale)
      config.height = Int(Double(display.height) * scale)
      config.pixelFormat = kCVPixelFormatType_32BGRA
      config.minimumFrameInterval = CMTime(value: 1, timescale: 240)
      config.showsCursor = false
      config.queueDepth = 8
      let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                            configuration: config, delegate: self)
      try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
      final class Box: @unchecked Sendable { var error: Error? }
      let done = DispatchSemaphore(value: 0)
      let box = Box()
      stream.startCapture { err in box.error = err; done.signal() }
      done.wait()
      if let err = box.error { throw Failure("cannot capture screen: \(err.localizedDescription)") }
      self.stream = stream
    }

    func stop() {
      let done = DispatchSemaphore(value: 0)
      stream?.stopCapture { _ in done.signal() }
      _ = done.wait(timeout: .now() + 2)
      stream = nil
    }

    func armKeyFlip(expectMagenta: Bool) {
      lock.lock()
      waitingMagenta = expectMagenta
      flippedAt = nil
      lock.unlock()
    }

    func keyFlippedAt() -> UInt64? {
      lock.lock(); defer { lock.unlock() }
      return flippedAt
    }

    func beginScrollRecording() {
      lock.lock()
      recordingScroll = true
      scrollFrameTimes.removeAll(keepingCapacity: true)
      hasLast = false
      lock.unlock()
    }

    func endScrollRecording() -> [UInt64] {
      lock.lock(); defer { lock.unlock() }
      recordingScroll = false
      return scrollFrameTimes
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
      guard type == .screen, let buffer = sample.imageBuffer else { return }
      let shown = Clock.now
      CVPixelBufferLockBaseAddress(buffer, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
      guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return }
      let bpr = CVPixelBufferGetBytesPerRow(buffer)
      let pw = CVPixelBufferGetWidth(buffer)
      let ph = CVPixelBufferGetHeight(buffer)

      lock.lock()
      let wantMagenta = waitingMagenta
      let doScroll = recordingScroll
      let reg = region
      lock.unlock()

      guard wantMagenta != nil || doScroll else { return }
      let x0 = min(pw - 1, max(0, reg.x))
      let y0 = min(ph - 1, max(0, reg.y))
      let x1 = min(pw, x0 + reg.width)
      let y1 = min(ph, y0 + reg.height)
      guard x1 > x0, y1 > y0 else { return }

      if let expect = wantMagenta {
        var magenta = 0
        var y = y0
        while y < y1 {
          let row = base + y * bpr
          var x = x0
          while x < x1 {
            let p = row + x * 4
            // BGRA: pure magenta has B>200, G<60, R>200
            if p[0] > 200 && p[1] < 60 && p[2] > 200 { magenta += 1 }
            x += 2
          }
          y += 2
        }
        let isShown = magenta >= 80
        if isShown == expect {
          lock.lock()
          if flippedAt == nil { flippedAt = shown; waitingMagenta = nil }
          lock.unlock()
        }
      }

      if doScroll {
        var hash: UInt64 = 14695981039346656037
        var y = y0 + 20
        while y < y1 - 20 {
          let row = base + y * bpr
          var x = x0 + 10
          while x < x1 - 10 {
            let p = row + x * 4
            let pixel = UInt64(p[0]) | (UInt64(p[1]) << 8) | (UInt64(p[2]) << 16)
            hash = (hash ^ pixel) &* 1099511628211
            x += 8
          }
          y += 8
        }
        lock.lock()
        if !hasLast || hash != lastHash {
          hasLast = true
          lastHash = hash
          lastFrameAt = shown
          scrollFrameTimes.append(shown)
        }
        lock.unlock()
      }
    }
  }

  static func run(_ arguments: [String]) throws {
    guard arguments.count == 1 else { throw Failure.usage(command) }
    guard AXIsProcessTrusted() else {
      throw Failure("compare-interactive needs Accessibility permission for the app this tool runs in")
    }
    let displays = try ScreenWatch.displays()
    guard !displays.isEmpty else { throw Failure("no display available for ScreenCaptureKit") }

    let output = absolutePath(arguments[0])
    let summaryPath = output + "/interactive.json"
    guard !FileManager.default.fileExists(atPath: summaryPath) else {
      throw Failure("Output already contains a result")
    }
    try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)

    let driver = output + "/interactive-bench"
    let compile = try runCommand(["xcrun", "clang", "-Wall", "-Wextra", "-Werror", "-O2", driverSource, "-o", driver])
    guard compile.succeeded else { throw Failure("Cannot compile interactive-bench.c: \(compile.output)") }

    let configPath = output + "/ghostty.conf"
    try CompareWorkloads.ghosttyConfig.write(toFile: configPath, atomically: true, encoding: .utf8)

    let bundles: [(String, String, String)] = [
      ("terminal", Repository.path("dist/Terminal.app"), "Terminal"),
      ("ghostty", "/Applications/Ghostty.app", "ghostty"),
      ("kitty", "/Applications/kitty.app", "kitty"),
    ]
    var records: [String: [String: Any]] = [:]
    try withTemporaryDirectory("terminal-interactive-") { temp in
      for (name, bundle, binary) in bundles {
        let srcExe = bundle + "/Contents/MacOS/" + binary
        guard FileManager.default.isExecutableFile(atPath: srcExe) else { continue }
        let copy = temp + "/\(name).app"
        guard try runCommand(["ditto", bundle, copy]).succeeded else { throw Failure("ditto failed for \(name)") }
        let exe = copy + "/Contents/MacOS/" + binary
        print("Measuring interactive responsiveness: \(name)...")
        fflush(stdout)
        var rec: [String: Any] = [:]
        rec["key_to_photon"] = try measureKeyToPhoton(name, executable: exe, driver: driver, ghosttyConfig: configPath, displays: displays, output: output)
        usleep(500_000)
        rec["scroll_smoothness"] = try measureScrollSmoothness(name, executable: exe, driver: driver, ghosttyConfig: configPath, displays: displays, output: output)
        usleep(500_000)
        rec["resize_reflow"] = try measureResizeReflow(name, executable: exe, driver: driver, ghosttyConfig: configPath, output: output)
        records[name] = rec
        usleep(500_000)
      }
    }

    try JSONValue(sortingKeysOf: ["apps": records]).write(to: summaryPath)
    print("\nInteractive responsiveness:")
    print("App         Key->Photon p50/p95(ms)  Scroll FPS / p95(ms)  Reflow 50k p50/p95(ms)")
    for name in ["terminal", "ghostty", "kitty"] {
      guard let r = records[name] else { continue }
      let kp = r["key_to_photon"] as? [String: Any] ?? [:]
      let sc = r["scroll_smoothness"] as? [String: Any] ?? [:]
      let rf = r["resize_reflow"] as? [String: Any] ?? [:]
      print(String(format: "%-11s %7.1f / %6.1f         %5.1f / %6.1f        %7.1f / %6.1f",
                   (name as NSString).utf8String!,
                   kp["p50_ms"] as? Double ?? 0, kp["p95_ms"] as? Double ?? 0,
                   sc["effective_fps"] as? Double ?? 0, sc["p95_delta_ms"] as? Double ?? 0,
                   rf["p50_ms"] as? Double ?? 0, rf["p95_ms"] as? Double ?? 0))
    }
  }

  private static func launch(_ name: String, executable: String, ghosttyConfig: String, driver: [String]) throws -> [String] {
    switch name {
    case "terminal":
      return [executable, "--columns", "120", "--rows", "36", "--font-size", "13",
              "--history-limit", "50000", "--exit-after-command", "--execute"] + driver
    case "ghostty":
      return [executable, "--config-default-files=false", "--config-file=\(ghosttyConfig)", "-e"] + driver
    case "kitty":
      return [executable, "--config", "NONE", "--session", "none"]
        + CompareWorkloads.kittySettings.flatMap { ["--override", "\($0)=\($1)"] } + driver
    default:
      throw Failure("Unknown terminal \(name)")
    }
  }

  private static func waitForMarker(_ label: String, count: Int, in path: String, timeoutSeconds: Double = 20) -> UInt64? {
    let deadline = Clock.now + UInt64(timeoutSeconds * 1_000_000_000)
    while Clock.now < deadline {
      if let text = try? String(contentsOfFile: path, encoding: .utf8) {
        let hits = text.split(separator: "\n").compactMap { line -> UInt64? in
          let f = line.split(separator: " ")
          return f.count == 2 && f[0] == label ? UInt64(f[1]) : nil
        }
        if hits.count >= count { return hits[count - 1] }
      }
      usleep(2_000)
    }
    return nil
  }

  private static func activateAndFindWindow(pid: pid_t, displays: [SCDisplay]) -> (CGRect, SCDisplay)? {
    NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])
    let deadline = Clock.now + 5_000_000_000
    while Clock.now < deadline {
      if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
        for w in list {
          guard let owner = w[kCGWindowOwnerPID as String] as? Int32, owner == pid,
                let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                let boundsDict = w[kCGWindowBounds as String] as? [String: Any],
                let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                rect.width >= 200, rect.height >= 150 else { continue }
          let center = CGPoint(x: rect.midX, y: rect.midY)
          if let display = displays.first(where: { $0.frame.contains(center) }) {
            return (rect, display)
          }
        }
      }
      usleep(25_000)
    }
    return nil
  }

  private static func measureKeyToPhoton(
    _ name: String, executable: String, driver: String, ghosttyConfig: String, displays: [SCDisplay], output: String
  ) throws -> [String: Any] {
    let markers = output + "/\(name)-key.markers"
    try? FileManager.default.removeItem(atPath: markers)
    let cmd = try launch(name, executable: executable, ghosttyConfig: ghosttyConfig,
                         driver: [driver, "--mode", "key_to_photon", "--markers", markers])
    let proc = try ProcessTree(cmd, output: .log(output + "/\(name)-key.log"))
    defer { _ = proc.cleanup() }
    guard waitForMarker("ready", count: 1, in: markers) != nil else { throw Failure("\(name) key_to_photon not ready") }
    guard let (rect, display) = activateAndFindWindow(pid: proc.pid, displays: displays) else {
      throw Failure("\(name) window not found")
    }
    let observer = WindowFrameObserver(display: display, windowFrame: rect)
    try observer.start()
    defer { observer.stop() }
    usleep(300_000)

    var samples: [Double] = []
    var expectMagenta = true
    for _ in 0..<20 {
      observer.armKeyFlip(expectMagenta: expectMagenta)
      let posted = Clock.now
      CompareInputLatency.post(character: "a", to: proc.pid)
      let limit = posted + 500_000_000
      while observer.keyFlippedAt() == nil && Clock.now < limit { usleep(1_000) }
      if let shown = observer.keyFlippedAt() {
        samples.append(Clock.milliseconds(from: posted, to: shown))
      }
      expectMagenta.toggle()
      usleep(60_000)
    }
    CompareInputLatency.post(character: "q", to: proc.pid)
    _ = proc.wait(seconds: 3)
    return [
      "samples": samples.count,
      "p50_ms": CompareInputLatency.percentile(samples, 0.5) ?? 0,
      "p95_ms": CompareInputLatency.percentile(samples, 0.95) ?? 0,
    ]
  }

  private static func measureScrollSmoothness(
    _ name: String, executable: String, driver: String, ghosttyConfig: String, displays: [SCDisplay], output: String
  ) throws -> [String: Any] {
    let markers = output + "/\(name)-scroll.markers"
    try? FileManager.default.removeItem(atPath: markers)
    let cmd = try launch(name, executable: executable, ghosttyConfig: ghosttyConfig,
                         driver: [driver, "--mode", "scroll_smooth", "--markers", markers, "--lines", "50000"])
    let proc = try ProcessTree(cmd, output: .log(output + "/\(name)-scroll.log"))
    defer { _ = proc.cleanup() }
    guard waitForMarker("ready", count: 1, in: markers, timeoutSeconds: 30) != nil else {
      throw Failure("\(name) scroll_smooth not ready")
    }
    guard let (rect, display) = activateAndFindWindow(pid: proc.pid, displays: displays) else {
      throw Failure("\(name) window not found")
    }
    let observer = WindowFrameObserver(display: display, windowFrame: rect)
    try observer.start()
    defer { observer.stop() }
    // Move pointer into the window center so wheel events hit it.
    let center = CGPoint(x: rect.midX, y: rect.midY)
    CGWarpMouseCursorPosition(center)
    usleep(200_000)

    let cpu0 = CompareWorkloads.sampleProcess(proc.pid)
    observer.beginScrollRecording()
    let started = Clock.now
    let durationSeconds = 4.0
    let steps = Int(durationSeconds * 120.0)
    for i in 0..<steps {
      if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 24, wheel2: 0, wheel3: 0) {
        ev.location = center
        ev.post(tap: .cghidEventTap)
      }
      let target = started + UInt64(Double(i + 1) * (1_000_000_000.0 / 120.0))
      while Clock.now < target { usleep(500) }
    }
    let frameTimes = observer.endScrollRecording()
    let cpu1 = CompareWorkloads.sampleProcess(proc.pid)
    CompareInputLatency.post(character: "q", to: proc.pid)
    _ = proc.wait(seconds: 3)

    var deltas: [Double] = []
    if frameTimes.count >= 2 {
      for i in 1..<frameTimes.count {
        deltas.append(Clock.milliseconds(from: frameTimes[i - 1], to: frameTimes[i]))
      }
    }
    let dropped = deltas.filter { $0 > 16.7 }.count
    let cpuPct = (cpu0 != nil && cpu1 != nil) ? max(0, cpu1!.cpuSeconds - cpu0!.cpuSeconds) / durationSeconds * 100.0 : 0
    return [
      "distinct_frames": frameTimes.count,
      "effective_fps": Double(frameTimes.count) / durationSeconds,
      "p50_delta_ms": CompareInputLatency.percentile(deltas, 0.5) ?? 0,
      "p95_delta_ms": CompareInputLatency.percentile(deltas, 0.95) ?? 0,
      "dropped_over_16_7ms": dropped,
      "cpu_percent": cpuPct,
    ]
  }

  private static func measureResizeReflow(
    _ name: String, executable: String, driver: String, ghosttyConfig: String, output: String
  ) throws -> [String: Any] {
    let markers = output + "/\(name)-reflow.markers"
    try? FileManager.default.removeItem(atPath: markers)
    let cmd = try launch(name, executable: executable, ghosttyConfig: ghosttyConfig,
                         driver: [driver, "--mode", "resize_reflow", "--markers", markers, "--lines", "50000"])
    let proc = try ProcessTree(cmd, output: .log(output + "/\(name)-reflow.log"))
    defer { _ = proc.cleanup() }
    guard waitForMarker("ready", count: 1, in: markers, timeoutSeconds: 30) != nil else {
      throw Failure("\(name) resize_reflow not ready")
    }
    usleep(300_000)

    let appEl = AXUIElementCreateApplication(proc.pid)
    var winRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winRef) == .success,
          let windows = winRef as? [AXUIElement], let win = windows.first else {
      throw Failure("\(name) AX window not accessible")
    }
    var sizeRef: CFTypeRef?
    var origSize = CGSize(width: 960, height: 640)
    if AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
       let val = sizeRef, CFGetTypeID(val) == AXValueGetTypeID() {
      AXValueGetValue(val as! AXValue, .cgSize, &origSize)
    }

    var samples: [Double] = []
    let widths: [CGFloat] = [620, 1100, 620, 1100, 620, 1100]
    for (idx, w) in widths.enumerated() {
      var nextSize = CGSize(width: w, height: origSize.height)
      guard let axVal = AXValueCreate(.cgSize, &nextSize) else { continue }
      let t0 = Clock.now
      AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, axVal)
      if let done = waitForMarker("reflow", count: idx + 1, in: markers, timeoutSeconds: 10) {
        samples.append(Clock.milliseconds(from: t0, to: done))
      }
      usleep(250_000)
    }
    CompareInputLatency.post(character: "q", to: proc.pid)
    _ = proc.wait(seconds: 3)
    return [
      "samples": samples.count,
      "p50_ms": CompareInputLatency.percentile(samples, 0.5) ?? 0,
      "p95_ms": CompareInputLatency.percentile(samples, 0.95) ?? 0,
    ]
  }
}
