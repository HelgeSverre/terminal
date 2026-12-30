import Darwin
import Foundation

/// Shared terminal-launching definitions for multi-terminal benchmarks
/// (Terminal, Ghostty, Witty, Kitty, Alacritty, WezTerm, iTerm2).
enum BenchTarget {
  static let allOrder = ["terminal", "ghostty", "witty", "kitty", "alacritty", "wezterm", "iterm2"]

  struct Target {
    let name: String
    let bundle: String
    let binary: String
    let sharesInstance: Bool
    var sourceExecutable: String { bundle + "/Contents/MacOS/" + binary }
  }

  static let targets: [Target] = [
    Target(name: "terminal", bundle: Repository.path("dist/Terminal.app"), binary: "Terminal", sharesInstance: false),
    Target(name: "ghostty", bundle: "/Applications/Ghostty.app", binary: "ghostty", sharesInstance: false),
    Target(name: "witty", bundle: "/Applications/Witty.app", binary: "witty", sharesInstance: false),
    Target(name: "kitty", bundle: "/Applications/kitty.app", binary: "kitty", sharesInstance: false),
    Target(name: "alacritty", bundle: "/Applications/Alacritty.app", binary: "alacritty", sharesInstance: false),
    Target(name: "wezterm", bundle: "/Applications/WezTerm.app", binary: "wezterm-gui", sharesInstance: false),
    Target(name: "iterm2", bundle: "/Applications/iTerm.app", binary: "iTerm2", sharesInstance: true),
  ]

  struct PreparedConfigs {
    let ghostty: String
    let witty: String
    let alacritty: String
    let wezterm: String
  }

  static func writeConfigs(into directory: String, columns: Int, rows: Int, historyLines: Int) throws -> PreparedConfigs {
    let ghosttyPath = directory + "/ghostty.conf"
    let ghosttySettings = """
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
    try ghosttySettings.write(toFile: ghosttyPath, atomically: true, encoding: .utf8)
    let wittyPath = directory + "/witty.conf"
    try wittySettings(fromGhostty: ghosttySettings).write(toFile: wittyPath, atomically: true, encoding: .utf8)

    let alacrittyPath = directory + "/alacritty.toml"
    try """
      [window]
      dimensions = { columns = \(columns), lines = \(rows) }
      [scrolling]
      history = \(historyLines)
      [font]
      size = 13.0
      normal = { family = "Obel Mono" }

      """.write(toFile: alacrittyPath, atomically: true, encoding: .utf8)

    let weztermPath = directory + "/wezterm.lua"
    try """
      local wezterm = require 'wezterm'
      return {
        initial_cols = \(columns),
        initial_rows = \(rows),
        scrollback_lines = \(historyLines),
        font_size = 13.0,
        window_close_confirmation = 'NeverPrompt',
        audible_bell = 'Disabled',
      }

      """.write(toFile: weztermPath, atomically: true, encoding: .utf8)

    return PreparedConfigs(ghostty: ghosttyPath, witty: wittyPath, alacritty: alacrittyPath, wezterm: weztermPath)
  }

  /// Witty forked from Ghostty before the scrollback limit was split into
  /// lines and bytes: it knows one limit, in bytes, and puts a dialog over
  /// the window for a setting it does not know. Its history is therefore
  /// bounded by the byte limit alone.
  static func wittySettings(fromGhostty settings: String) -> String {
    settings.split(separator: "\n", omittingEmptySubsequences: false).compactMap { line in
      line.hasPrefix("scrollback-limit-lines") ? nil
        : line.replacingOccurrences(of: "scrollback-limit-bytes", with: "scrollback-limit")
    }.joined(separator: "\n")
  }

  static func kittySettings(columns: Int, rows: Int, historyLines: Int) -> [(String, String)] {
    [
      ("font_family", "Obel Mono"), ("font_size", "13"),
      ("initial_window_width", "\(columns)c"), ("initial_window_height", "\(rows)c"),
      ("remember_window_size", "no"), ("cursor_blink_interval", "0"),
      ("scrollback_lines", "\(historyLines)"), ("background_opacity", "1"),
      ("shell_integration", "disabled"), ("window_padding_width", "0"),
      ("macos_quit_when_last_window_closed", "yes"), ("confirm_os_window_close", "0"),
    ]
  }

  /// Logical scrollback byte cap large enough that Helge Terminal retains all
  /// `historyLines` rows at `columns` (accounting charge is 32 + 64 * columns
  /// bytes/row plus styled text payloads) instead of evicting at the default 64 MiB.
  static func sufficientHistoryBytes(columns: Int, historyLines: Int) -> Int {
    max(64 * 1024 * 1024, historyLines * (32 + 64 * columns + 512))
  }

  static func launchSpec(
    _ name: String, executable: String, configs: PreparedConfigs,
    columns: Int, rows: Int, historyLines: Int,
    driver: [String], scratchDir: String, historyBytes: Int? = nil
  ) throws -> (command: [String], environment: [String: String?]) {
    switch name {
    case "terminal":
      let bytes = historyBytes ?? sufficientHistoryBytes(columns: columns, historyLines: historyLines)
      return ([executable, "--columns", "\(columns)", "--rows", "\(rows)", "--font-size", "13",
               "--history-limit", "\(historyLines)", "--history-byte-limit", "\(bytes)",
               "--exit-after-command", "--execute"] + driver, [:])
    case "ghostty", "witty":
      let settings = name == "witty" ? configs.witty : configs.ghostty
      return ([executable, "--config-default-files=false", "--config-file=\(settings)", "-e"] + driver, [:])
    case "kitty":
      let cmd = [executable, "--config", "NONE", "--session", "none"]
        + kittySettings(columns: columns, rows: rows, historyLines: historyLines).flatMap { ["--override", "\($0)=\($1)"] }
        + driver
      return (cmd, [:])
    case "alacritty":
      return ([executable, "--config-file", configs.alacritty, "-e"] + driver, [:])
    case "wezterm":
      return ([executable, "--config-file", configs.wezterm, "start", "--always-new-process", "--"] + driver, [:])
    case "iterm2":
      let zdotdir = scratchDir + "/zdotdir-\(UUID().uuidString)"
      try FileManager.default.createDirectory(atPath: zdotdir, withIntermediateDirectories: true)
      let quoted = driver.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
      try "exec \(quoted)\n".write(toFile: zdotdir + "/.zshrc", atomically: true, encoding: .utf8)
      return ([executable, "-RunJobsInServers", "NO", "-PromptOnQuit", "NO",
               "-OnlyWhenMoreTabs", "NO", "-NSQuitAlwaysKeepsWindows", "NO"],
              ["ZDOTDIR": zdotdir, "SHELL": "/bin/zsh"])
    default:
      throw Failure("Unknown terminal \(name)")
    }
  }
}

/// Compares real-world workloads across Terminal, Ghostty, Witty, Kitty, Alacritty, WezTerm and iTerm2:
/// 1. Primary-screen scrollback flood (history retention & eviction)
/// 2. 60 Hz incremental TUI load on a large 160x48 grid (CPU % & footprint)
/// 3. Memory at scale: idle -> 50k colored/Unicode lines -> post-clear (\033[3J)
enum CompareWorkloads {
  static let command = Command(
    name: "compare-workloads", usage: "NEW_REPORT_DIRECTORY",
    summary: "Compare primary-screen scrollback flood, 60 Hz TUI CPU, and 50k-line memory across installed terminals.",
    run: run)

  static let columns = 160
  static let rows = 48
  static let historyLines = 50_000
  static let driverSource = Repository.path("Benchmarks/TerminalBench/workload-bench.c")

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

    let configs = try BenchTarget.writeConfigs(into: output, columns: columns, rows: rows, historyLines: historyLines)
    var records: [String: [String: Any]] = [:]
    var skipped: [String: String] = [:]

    try withTemporaryDirectory("terminal-workloads-") { temp in
      for target in BenchTarget.targets {
        guard FileManager.default.isExecutableFile(atPath: target.sourceExecutable) else {
          skipped[target.name] = "not installed"
          continue
        }
        if target.sharesInstance, isRunning(executable: target.sourceExecutable) {
          skipped[target.name] = "already running; left alone"
          continue
        }
        let exe: String
        if target.sharesInstance {
          exe = target.sourceExecutable
        } else {
          let copy = temp + "/\(target.name).app"
          let ditto = try runCommand(["ditto", target.bundle, copy])
          guard ditto.succeeded else { throw Failure("ditto failed for \(target.name)") }
          exe = copy + "/Contents/MacOS/" + target.binary
        }
        do {
          records[target.name] = try measure(
            target.name, executable: exe, driver: driver, configs: configs, output: output,
            scratchDir: temp, selfExits: !target.sharesInstance)
        } catch let failure as Failure {
          skipped[target.name] = failure.message
        }
      }
    }

    let report: [String: Any] = [
      "geometry": [columns, rows],
      "history_lines": historyLines,
      "apps": records,
      "skipped": skipped,
    ]
    try JSONValue(sortingKeysOf: report).write(to: summaryPath)

    print("\nReal-world workloads (\(columns)x\(rows), \(historyLines) lines scrollback):")
    print("App         Scrollback(MiB/s)  60Hz TUI CPU%  Idle(MiB)  50k(MiB)  Clear(MiB)")
    for name in BenchTarget.allOrder {
      guard let r = records[name] else { continue }
      let flood = r["scrollback_flood_p50_mib_per_s"] as? Double ?? 0
      let tuiCPU = r["tui_60hz_cpu_percent"] as? Double ?? 0
      let idle = r["memory_idle_rss_mib"] as? Double ?? 0
      let filled = r["memory_filled_rss_mib"] as? Double ?? 0
      let cleared = r["memory_cleared_rss_mib"] as? Double ?? 0
      print(String(format: "%-11s %17.1f  %13.1f  %9.1f  %8.1f  %10.1f",
                   (name as NSString).utf8String!, flood, tuiCPU, idle, filled, cleared))
    }
    if !skipped.isEmpty {
      print("Skipped: " + skipped.sorted(by: { $0.key < $1.key }).map { "\($0.key) (\($0.value))" }.joined(separator: ", "))
    }
  }

  private static func measure(
    _ name: String, executable: String, driver: String, configs: BenchTarget.PreparedConfigs,
    output: String, scratchDir: String, selfExits: Bool
  ) throws -> [String: Any] {
    let reportPath = output + "/\(name).json"
    let markersPath = output + "/\(name).markers"
    try? FileManager.default.removeItem(atPath: markersPath)
    let driverArgs = [driver, "--output", reportPath, "--markers", markersPath, "--terminal", name,
                      "--flood-bytes", String(32 * 1024 * 1024), "--flood-runs", "5",
                      "--tui-seconds", "6", "--memory-lines", String(historyLines)]
    let spec = try BenchTarget.launchSpec(
      name, executable: executable, configs: configs,
      columns: columns, rows: rows, historyLines: historyLines,
      driver: driverArgs, scratchDir: scratchDir)
    print("Measuring workloads: \(name)...")
    fflush(stdout)
    let process = try ProcessTree(spec.command, environment: spec.environment, output: .log(output + "/\(name).log"))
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
      if !selfExits && sampled["tui_end"] != nil && FileManager.default.fileExists(atPath: reportPath) {
        break
      }
      exitResult = process.wait(seconds: 0.025)
    }
    if selfExits {
      guard let exit = exitResult ?? process.wait(seconds: 10), exit.succeeded else {
        throw Failure("\(name) did not complete cleanly")
      }
    }
    guard FileManager.default.fileExists(atPath: reportPath) else {
      throw Failure("\(name) did not produce a report")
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
