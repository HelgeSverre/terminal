import Darwin
import Foundation

/// Compares real-world workloads across dist/Terminal.app, Ghostty and Kitty:
/// 1. Primary-screen scrollback flood (history retention & eviction)
/// 2. 60 Hz incremental TUI load on a large 160x48 grid (CPU % & footprint)
/// 3. Memory at scale: idle -> 50k colored/Unicode lines -> post-clear (\033[3J)
enum CompareWorkloads {
  static let command = Command(
    name: "compare-workloads", usage: "NEW_REPORT_DIRECTORY",
    summary: "Compare primary-screen scrollback flood, 60 Hz TUI CPU, and 50k-line memory across Terminal, Ghostty and Kitty.",
    run: run)

  static let columns = 160
  static let rows = 48
  static let historyLines = 50_000
  static let driverSource = Repository.path("Benchmarks/TerminalBench/workload-bench.c")

  static let ghosttyConfig = """
    config-default-files = false
    font-family = Obel Mono
    font-size = 13
    cursor-style-blink = false
    background-opacity = 1
    window-width = \(columns)
    window-height = \(rows)
    window-padding-x = 0
    window-padding-y = 8
    scrollback-limit-lines = \(historyLines)
    scrollback-limit-bytes = 268435456
    shell-integration = none
    confirm-close-surface = false
    quit-after-last-window-closed = true
    window-save-state = never

    """

  static let kittySettings = [
    ("font_family", "Obel Mono"), ("font_size", "13"),
    ("initial_window_width", "\(columns)c"), ("initial_window_height", "\(rows)c"),
    ("remember_window_size", "no"), ("cursor_blink_interval", "0"),
    ("scrollback_lines", "\(historyLines)"), ("background_opacity", "1"),
    ("shell_integration", "disabled"), ("window_padding_width", "0"),
    ("macos_quit_when_last_window_closed", "yes"), ("confirm_os_window_close", "0"),
  ]

  struct ProcessSample {
    let cpuSeconds: Double
    let rssMiB: Double
  }

  /// Reads cumulative CPU time (seconds) and RSS (MiB) via `ps`, which works
  /// uniformly across signed/hardened apps owned by the current user.
  static func sampleProcess(_ pid: pid_t) -> ProcessSample? {
    guard let result = try? runCommand(["/bin/ps", "-p", String(pid), "-o", "rss=,time="]),
          result.succeeded else { return nil }
    let parts = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
      .split(whereSeparator: { $0.isWhitespace })
    guard parts.count >= 2, let rssKiB = Double(parts[0]) else { return nil }
    // `ps -o time=` format is MM:SS.cc or HH:MM:SS.cc
    let timeParts = parts[1].split(separator: ":")
    var seconds = 0.0
    if timeParts.count == 2, let m = Double(timeParts[0]), let s = Double(timeParts[1]) {
      seconds = m * 60.0 + s
    } else if timeParts.count == 3, let h = Double(timeParts[0]), let m = Double(timeParts[1]), let s = Double(timeParts[2]) {
      seconds = h * 3600.0 + m * 60.0 + s
    } else {
      return nil
    }
    return ProcessSample(cpuSeconds: seconds, rssMiB: rssKiB / 1024.0)
  }

  static func run(_ arguments: [String]) throws {
    guard arguments.count == 1 else { throw Failure.usage(command) }
    let output = absolutePath(arguments[0])
    let summaryPath = output + "/workloads.json"
    guard !FileManager.default.fileExists(atPath: summaryPath) else {
      throw Failure("Output already contains a result")
    }
    try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)

    let driver = output + "/workload-bench"
    let compile = try runCommand(["xcrun", "clang", "-Wall", "-Wextra", "-Werror", "-O2", driverSource, "-o", driver])
    guard compile.succeeded else { throw Failure("Cannot compile workload-bench.c: \(compile.output)") }

    let configPath = output + "/ghostty.conf"
    try ghosttyConfig.write(toFile: configPath, atomically: true, encoding: .utf8)

    let bundles: [(String, String, String)] = [
      ("terminal", Repository.path("dist/Terminal.app"), "Terminal"),
      ("ghostty", "/Applications/Ghostty.app", "ghostty"),
      ("kitty", "/Applications/kitty.app", "kitty"),
    ]
    var records: [String: [String: Any]] = [:]
    try withTemporaryDirectory("terminal-workloads-") { temp in
      for (name, bundle, binary) in bundles {
        let srcExe = bundle + "/Contents/MacOS/" + binary
        guard FileManager.default.isExecutableFile(atPath: srcExe) else {
          print("Skipping \(name): missing \(srcExe)")
          continue
        }
        let copy = temp + "/\(name).app"
        let ditto = try runCommand(["ditto", bundle, copy])
        guard ditto.succeeded else { throw Failure("ditto failed for \(name)") }
        let exe = copy + "/Contents/MacOS/" + binary
        records[name] = try measure(name, executable: exe, driver: driver, ghosttyConfig: configPath, output: output)
      }
    }

    let report: [String: Any] = [
      "geometry": [columns, rows],
      "history_lines": historyLines,
      "apps": records,
    ]
    try JSONValue(sortingKeysOf: report).write(to: summaryPath)

    print("\nReal-world workloads (\(columns)x\(rows), \(historyLines) lines scrollback):")
    print("App         Scrollback(MiB/s)  60Hz TUI CPU%  Idle(MiB)  50k(MiB)  Clear(MiB)")
    for name in ["terminal", "ghostty", "kitty"] {
      guard let r = records[name] else { continue }
      let flood = r["scrollback_flood_p50_mib_per_s"] as? Double ?? 0
      let tuiCPU = r["tui_60hz_cpu_percent"] as? Double ?? 0
      let idle = r["memory_idle_rss_mib"] as? Double ?? 0
      let filled = r["memory_filled_rss_mib"] as? Double ?? 0
      let cleared = r["memory_cleared_rss_mib"] as? Double ?? 0
      print(String(format: "%-11s %17.1f  %13.1f  %9.1f  %8.1f  %10.1f",
                   (name as NSString).utf8String!, flood, tuiCPU, idle, filled, cleared))
    }
  }

  private static func launchCommand(
    _ name: String, executable: String, ghosttyConfig: String, driver: [String]
  ) throws -> [String] {
    switch name {
    case "terminal":
      return [executable, "--columns", "\(columns)", "--rows", "\(rows)", "--font-size", "13",
              "--history-limit", "\(historyLines)", "--exit-after-command", "--execute"] + driver
    case "ghostty":
      return [executable, "--config-default-files=false", "--config-file=\(ghosttyConfig)", "-e"] + driver
    case "kitty":
      return [executable, "--config", "NONE", "--session", "none"]
        + kittySettings.flatMap { ["--override", "\($0)=\($1)"] } + driver
    default:
      throw Failure("Unknown terminal \(name)")
    }
  }

  private static func measure(
    _ name: String, executable: String, driver: String, ghosttyConfig: String, output: String
  ) throws -> [String: Any] {
    let reportPath = output + "/\(name).json"
    let markersPath = output + "/\(name).markers"
    try? FileManager.default.removeItem(atPath: markersPath)
    let driverArgs = [driver, "--output", reportPath, "--markers", markersPath, "--terminal", name,
                      "--flood-bytes", String(32 * 1024 * 1024), "--flood-runs", "5",
                      "--tui-seconds", "6", "--memory-lines", String(historyLines)]
    let cmd = try launchCommand(name, executable: executable, ghosttyConfig: ghosttyConfig, driver: driverArgs)
    print("Measuring workloads: \(name)...")
    fflush(stdout)
    let process = try ProcessTree(cmd, output: .log(output + "/\(name).log"))
    defer { _ = process.cleanup() }

    var sampled: [String: ProcessSample] = [:]
    let deadline = Date().addingTimeInterval(180)
    var exitResult: ProcessTree.Exit? = nil
    while exitResult == nil && Date() < deadline {
      if let text = try? String(contentsOfFile: markersPath, encoding: .utf8) {
        for line in text.split(separator: "\n") {
          let fields = line.split(separator: " ")
          if let marker = fields.first.map(String.init), sampled[marker] == nil {
            if let s = sampleProcess(process.pid) { sampled[marker] = s }
          }
        }
      }
      exitResult = process.wait(seconds: 0.025)
    }
    guard let exit = exitResult ?? process.wait(seconds: 10), exit.succeeded else {
      throw Failure("\(name) did not complete cleanly")
    }
    var data = try readJSONObject(reportPath)
    if let idle = sampled["memory_idle"] { data["memory_idle_rss_mib"] = idle.rssMiB }
    if let filled = sampled["memory_filled"] { data["memory_filled_rss_mib"] = filled.rssMiB }
    if let cleared = sampled["memory_cleared"] { data["memory_cleared_rss_mib"] = cleared.rssMiB }
    if let t0 = sampled["tui_start"], let t1 = sampled["tui_end"],
       let elapsed = data["tui_elapsed_seconds"] as? Double, elapsed > 0 {
      data["tui_60hz_cpu_seconds"] = max(0, t1.cpuSeconds - t0.cpuSeconds)
      data["tui_60hz_cpu_percent"] = max(0, t1.cpuSeconds - t0.cpuSeconds) / elapsed * 100.0
    }
    if let f0 = sampled["flood_start"], let f1 = sampled["flood_end"] {
      data["flood_cpu_seconds"] = max(0, f1.cpuSeconds - f0.cpuSeconds)
    }
    return data
  }
}
