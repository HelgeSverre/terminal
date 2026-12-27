import Foundation

/// Floods the app with random output and reports what each frame cost.
///
/// One pane, or a quiet pane that prints 20 lines a second beside three
/// flooding ones, to show what a flood costs its neighbours. The app must be
/// a build with diagnostics. It is a measurement and sets no limits, but it
/// fails when the numbers would mean nothing: macOS shows no frames of a
/// covered window, so by default the window floats above the others. It takes
/// neither the keyboard nor the mouse.
enum RenderStress {
  static let command = Command(
    name: "render-stress",
    usage: "APP NEW_OUTPUT_DIRECTORY [text|scaled|partial|images] [--panes 1|4] [--seconds N] [--pace MS] [--seed N] "
      + "[--history ROWS] [--covered]",
    summary: "Flood APP with random text, scaled text or images and report frame rate, latency and drawable waits.",
    run: run)

  /// Seconds left out at the start, while the window and glyphs settle.
  static let warmup = 2.0
  private static let separator = UInt8(0x1E)

  private static func run(_ arguments: [String]) throws {
    if arguments.first == "play" { return try play(Array(arguments.dropFirst())) }
    let options = try Options(arguments, flags: ["--covered"],
      values: ["--panes", "--seconds", "--pace", "--seed", "--history"], command: command)
    func number(_ name: String, _ standard: Int, _ range: ClosedRange<Int>) throws -> Int {
      guard let text = options.values[name] else { return standard }
      guard let value = Int(text), range.contains(value) else { throw Failure.usage(command) }
      return value
    }
    guard (2...3).contains(options.positionals.count),
      let kind = RenderStressStream.Kind(rawValue: options.positionals.count == 3 ? options.positionals[2] : "scaled")
    else { throw Failure.usage(command) }
    let panes = try number("--panes", 4, 1...4), seconds = try number("--seconds", 6, 1...600)
    let pace = try number("--pace", 0, 0...1000), seed = try number("--seed", 1, 0...Int.max)
    let history = try number("--history", 10_000, 0...50_000)
    guard panes == 1 || panes == 4 else { throw Failure.usage(command) }
    let covered = options.flags.contains("--covered")

    let executable = try realPath(options.positionals[0]) + "/Contents/MacOS/Terminal"
    let output = try OutputDirectory(creating: options.positionals[1])
    var stream = RenderStressStream(seed: UInt64(seed))
    let pieces = stream.pieces(kind, count: kind == .images ? 700 : 12_000)
    try Data(pieces.joined(separator: String(UnicodeScalar(separator))).utf8).write(to: URL(fileURLWithPath: output.file("stream.bin")))
    let length = Int(warmup) + seconds + 2
    let flood = output.file("flood.sh"), quiet = output.file("quiet.sh"), log = output.file("frames.log")
    try Tool.writeLauncher(at: flood, subcommand: ["render-stress", "play", output.file("stream.bin"), "\(length)", "\(pace)"])
    try Tool.writeLauncher(at: quiet, subcommand: ["render-stress", "play", "-", "\(length)", "50"])

    var launch = ["--background", "--state-directory", output.file("state"), "--columns", "160", "--rows", "48",
                  "--history-limit", "\(history)", "--frame-log", log]
    if !covered { launch.append("--float-window") }
    if panes == 4 { launch += ["--render-stress", flood] }
    launch += ["--execute", "/bin/sh", panes == 4 ? quiet : flood]
    let app = try OwnedProcess(executable: executable, arguments: launch)
    let load = Host.loadAverage
    usleep(UInt32(length) * 1_000_000)
    let survived = app.isRunning
    app.stop()
    guard survived else { throw Failure("the app ended during the run") }
    guard let text = try? String(contentsOfFile: log, encoding: .utf8) else {
      throw Failure("no frame log; build the app with `just build` or `just diagnostic-build`")
    }
    let report = FrameReport(log: text, warmup: warmup, seconds: Double(seconds))
    try output.write(json: [
      "workload": kind.rawValue, "panes": panes, "seconds": seconds, "pace_ms": pace, "seed": seed,
      "history_rows": history, "covered": covered, "executable_sha256": try sha256(ofFile: executable),
      "system": Host.system, "load_average": load, "queue_blocked_percent": report.blockedPercent,
      "surfaces": report.surfaces.map(\.json),
    ] as [String: Any], to: "report.json")
    report.print(quietFirst: panes == 4)
    if !covered { try report.requireDisplayed() }
  }

  /// Writes the pieces of FILE over and over, or counted lines for `-`, then
  /// stays, so the pane does not close under the measurement.
  private static func play(_ arguments: [String]) throws {
    guard arguments.count == 3, let seconds = Int(arguments[1]), let pace = UInt32(arguments[2]) else {
      throw Failure.usage(command)
    }
    let pieces = arguments[0] == "-" ? []
      : try Data(contentsOf: URL(fileURLWithPath: arguments[0])).split(separator: separator)
    let deadline = Clock.now + UInt64(seconds) * 1_000_000_000
    var index = 0
    while Clock.now < deadline {
      let piece = pieces.isEmpty ? Data("tick \(index)\r\n".utf8) : pieces[index % pieces.count]
      try FileHandle.standardOutput.write(contentsOf: piece)
      index += 1
      if pace > 0 { usleep(pace * 1000) }
    }
    sleep(30)
  }
}

/// What the lines of the app's `--frame-log` add up to. `FrameLog` in
/// `Sources/TerminalUI` describes them.
struct FrameReport {
  struct Surface {
    let number: Int
    var framesPerSecond = 0.0
    var notDisplayed = 0
    var wrongSizeDrops = 0
    var latency: [Double] = [], waits: [Double] = [], preparation: [Double] = [], gpu: [Double] = []
    var loadingGlyphs = 0.0, outlinedGlyphs = 0.0, images = 0.0, atlasBytes = 0.0
    var frames: Double { Double(max(1, preparation.count)) }

    var json: [String: Any] {
      ["surface": number, "displayed_per_second": framesPerSecond, "not_displayed": notDisplayed,
       "wrong_size_drops": wrongSizeDrops, "latency_ms": Self.summary(latency), "drawable_wait_ms": Self.summary(waits),
       "preparation_ms": Self.summary(preparation), "gpu_ms": Self.summary(gpu),
       "loading_glyphs_per_frame": loadingGlyphs / frames, "outlined_glyphs_per_frame": outlinedGlyphs / frames,
       "images_per_frame": images / frames, "atlas_bytes": atlasBytes]
    }
    static func percentile(_ values: [Double], _ part: Double) -> Double {
      let sorted = values.sorted()
      return sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * part))]
    }
    private static func summary(_ values: [Double]) -> [String: Double] {
      ["p50": percentile(values, 0.5), "p95": percentile(values, 0.95), "max": values.max() ?? 0]
    }
  }

  private(set) var surfaces: [Surface] = []
  /// Part of the time the one render queue spent waiting for a drawable.
  private(set) var blockedPercent = 0.0

  /// Counts the `seconds` after `warmup`, from the log's first line on.
  init(log: String, warmup: Double, seconds: Double) {
    var found: [Int: Surface] = [:]
    var start: Double?, glyphs = (0.0, 0.0), waited = 0.0
    for line in log.split(separator: "\n") {
      let fields = line.split(separator: " ")
      let values = fields.dropFirst(2).compactMap { Double($0) }
      // The app may be stopped in the middle of its last line.
      guard fields.count > 2, let number = Int(fields[1]), values.count == fields.count - 2,
        let expected = ["W": 3, "D": 6, "G": 2, "P": 3, "X": 5][fields[0]], values.count == expected else { continue }
      if start == nil { start = values[0] }
      var missed = (0.0, 0.0)
      if fields[0] == "D" {
        missed = (values[2] - glyphs.0, values[3] - glyphs.1)
        glyphs = (values[2], values[3])
      }
      let time = values[0] - start!
      guard time >= warmup, time < warmup + seconds else { continue }
      var surface = found[number] ?? Surface(number: number)
      switch fields[0] {
      case "W":
        surface.waits.append((values[1] - values[0]) * 1000)
        waited += values[1] - values[0]
      case "D":
        surface.preparation.append(values[1])
        surface.loadingGlyphs += missed.0
        surface.outlinedGlyphs += missed.1
        surface.atlasBytes = values[4]
        surface.images += values[5]
      case "G": surface.gpu.append(values[1])
      case "P" where values[2] > 0: surface.latency.append((values[2] - values[1]) * 1000)
      case "P": surface.notDisplayed += 1
      default: surface.wrongSizeDrops += 1
      }
      surface.framesPerSecond = Double(surface.latency.count) / seconds
      found[number] = surface
    }
    surfaces = found.values.sorted { $0.number < $1.number }
    blockedPercent = waited / seconds * 100
  }

  /// Fails when macOS did not show the window's frames.
  func requireDisplayed() throws {
    let shown = surfaces.reduce(0) { $0 + $1.latency.count }, hidden = surfaces.reduce(0) { $0 + $1.notDisplayed }
    guard shown > 0, hidden * 20 <= shown else {
      throw Failure("macOS did not display the window throughout (\(shown) frames shown, \(hidden) not); the numbers are void")
    }
  }

  func print(quietFirst: Bool) {
    let columns: [(String, (Surface) -> String)] = [
      ("pane   ", { quietFirst && $0.number == 0 ? "quiet" : "flood \($0.number)" }),
      ("shown/s", { String(format: "%.0f", $0.framesPerSecond) }),
      ("latency p50/p95 ms", { String(format: "%.1f / %.1f", Surface.percentile($0.latency, 0.5), Surface.percentile($0.latency, 0.95)) }),
      ("wait p95/max ms", { String(format: "%.2f / %.1f", Surface.percentile($0.waits, 0.95), $0.waits.max() ?? 0) }),
      ("CPU p95 ms", { String(format: "%.2f", Surface.percentile($0.preparation, 0.95)) }),
      ("GPU p95 ms", { String(format: "%.2f", Surface.percentile($0.gpu, 0.95)) }),
      ("loading glyphs/frame", { String(format: "%.1f", $0.loadingGlyphs / $0.frames) }),
      ("images/frame", { String(format: "%.1f", $0.images / $0.frames) }),
      ("wrong-size drops", { String($0.wrongSizeDrops) }),
    ]
    Swift.print(columns.map(\.0).joined(separator: "  "))
    for surface in surfaces {
      Swift.print(columns.map { $0.1(surface).padding(toLength: $0.0.count, withPad: " ", startingAt: 0) }.joined(separator: "  "))
    }
    Swift.print(String(format: "render queue blocked on drawables: %.0f%% of the time", blockedPercent))
  }
}
