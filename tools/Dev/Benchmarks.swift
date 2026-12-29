import ApplicationServices
import Foundation

/// Runs every comparison against the latest release of each reference
/// terminal and writes `docs/benchmarks.md` from what was measured.
///
/// The page is never edited by hand. It holds every measurement of the run,
/// including the ones this app loses, and names the commit, the versions and
/// the machine. A reference terminal that is not at its latest release stops
/// the run before anything is measured.
enum Benchmarks {
  static let command = Command(
    name: "benchmarks", usage: "NEW_REPORT_DIRECTORY",
    summary: "Measure dist/Terminal.app against the latest reference terminals and rewrite docs/benchmarks.md.",
    run: run)
  static let pageCommand = Command(
    name: "benchmarks-page", usage: "REPORT_DIRECTORY",
    summary: "Rewrite docs/benchmarks.md from a finished `benchmarks` run, without measuring.",
    run: runPage)

  static func runPage(_ arguments: [String]) throws {
    guard arguments.count == 1 else { throw Failure.usage(pageCommand) }
    try writePage(from: absolutePath(arguments[0]))
  }

  static let page = Repository.path("docs/benchmarks.md")

  // MARK: Reference terminals and their versions

  struct Reference {
    let name: String
    let title: String
    let bundle: String
    /// The Homebrew cask whose version is taken as the latest release. Apple
    /// Terminal has none: it comes with macOS.
    let cask: String?
  }

  static let references = [
    Reference(name: "ghostty", title: "Ghostty", bundle: "/Applications/Ghostty.app", cask: "ghostty"),
    Reference(name: "kitty", title: "Kitty", bundle: "/Applications/kitty.app", cask: "kitty"),
    Reference(name: "alacritty", title: "Alacritty", bundle: "/Applications/Alacritty.app", cask: "alacritty"),
    Reference(name: "wezterm", title: "WezTerm", bundle: "/Applications/WezTerm.app", cask: "wezterm"),
    Reference(name: "iterm2", title: "iTerm2", bundle: "/Applications/iTerm.app", cask: "iterm2"),
    Reference(name: "apple_terminal", title: "Apple Terminal",
              bundle: "/System/Applications/Utilities/Terminal.app", cask: nil),
  ]
  /// Column order on the page, this app first.
  static let order = ["terminal"] + references.map(\.name)
  static func title(_ name: String) -> String {
    name == "terminal" ? "Helge Terminal" : references.first { $0.name == name }?.title ?? name
  }

  /// The version of the installed app, or nil when it is not installed.
  static func installedVersion(_ reference: Reference) -> String? {
    if reference.name == "wezterm" {
      // WezTerm's Info.plist holds a placeholder; the command-line tool prints the build.
      let result = try? runCommand([reference.bundle + "/Contents/MacOS/wezterm", "--version"], errors: .separate)
      guard let result, result.succeeded else { return nil }
      return result.output.split(whereSeparator: \.isWhitespace).last.map(String.init)
    }
    let information = NSDictionary(contentsOfFile: reference.bundle + "/Contents/Info.plist")
    return information?["CFBundleShortVersionString"] as? String
  }

  /// The version Homebrew's cask index lists, written the way the app reports it.
  static func latestVersion(cask: String) throws -> String {
    let address = "https://formulae.brew.sh/api/cask/\(cask).json"
    guard let url = URL(string: address), let data = try? Data(contentsOf: url),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let version = object["version"] as? String else {
      throw Failure("cannot read the latest \(cask) version from \(address)")
    }
    // Homebrew writes WezTerm's build as "date,commit"; the app prints "date-commit".
    return version.replacingOccurrences(of: ",", with: "-")
  }

  /// The installed and latest version of every installed reference terminal.
  /// Fails, naming each upgrade, when one of them is behind its latest release.
  static func checkVersions(
    _ references: [Reference] = references, installed: (Reference) -> String? = installedVersion,
    latest: (String) throws -> String = latestVersion
  ) throws -> [String: [String: String]] {
    var versions: [String: [String: String]] = [:]
    var stale: [String] = []
    for reference in references {
      guard let have = installed(reference) else { continue }
      versions[reference.name] = ["installed": have]
      guard let cask = reference.cask else { continue }
      let newest = try latest(cask)
      versions[reference.name]?["latest"] = newest
      if newest != have {
        stale.append("  \(reference.title) \(have) is installed; the latest is \(newest) (brew upgrade --cask \(cask))")
      }
    }
    guard stale.isEmpty else {
      throw Failure("the reference terminals must be at their latest release; upgrade and run again:\n"
        + stale.joined(separator: "\n"))
    }
    return versions
  }

  // MARK: The run

  static func run(_ arguments: [String]) throws {
    guard arguments.count == 1 else { throw Failure.usage(command) }
    let versions = try checkVersions()
    func git(_ arguments: String...) throws -> String {
      let result = try runCommand(["git"] + arguments, directory: Repository.root, errors: .separate)
      guard result.succeeded else { throw Failure("git \(arguments[0]) failed: \(result.error)") }
      return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard try git("status", "--porcelain", "--untracked-files=no").isEmpty else {
      throw Failure("commit the changes to tracked files first: the page names the commit it measured")
    }
    let output = try OutputDirectory(creating: arguments[0])
    let app = Repository.path("dist/Terminal.app")
    let executable = app + "/Contents/MacOS/Terminal"
    let hash = try sha256(ofFile: executable)
    // The one-minute load average before and after each comparison: other
    // work on the machine during one of them shows on the page beside it.
    var loads: [String: [Double]] = [:]
    func measure(_ section: String, _ comparison: ([String]) throws -> Void, _ arguments: String...) throws {
      let before = Host.loadAverage[0]
      try comparison(arguments + [output.file(section)])
      loads[section] = [before, Host.loadAverage[0]]
    }
    try measure("throughput", CompareTerminals.run)
    try measure("workloads", CompareWorkloads.run)
    try measure("startup", CompareStartup.run, app)
    try measure("shutdown", CompareShutdown.run, app)
    // The last two post keys and watch the screen, which macOS allows only
    // to an app the user has given those permissions.
    var unmeasured: [String: String] = [:]
    if AXIsProcessTrusted() {
      try measure("input-latency", CompareInputLatency.run, app)
    } else {
      unmeasured["input-latency"] = "the app that ran the tool has no Accessibility permission"
    }
    if AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() {
      try measure("interactive", CompareInteractive.run)
    } else {
      unmeasured["interactive"] = "the app that ran the tool has no Accessibility and Screen Recording permission"
    }
    guard try sha256(ofFile: executable) == hash else { throw Failure("dist/Terminal.app changed during the run") }

    func host(_ command: String...) -> String {
      ((try? runCommand(command, errors: .separate))?.output ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let day = DateFormatter()
    day.locale = Locale(identifier: "en_GB")
    day.dateFormat = "d MMMM yyyy"
    try output.write(json: [
      "date": day.string(from: Date()), "source_sha": try git("rev-parse", "HEAD"),
      "executable_sha256": hash, "versions": versions, "unmeasured": unmeasured,
      "hardware": host("sysctl", "-n", "machdep.cpu.brand_string"), "os": Host.system,
      "power": host("pmset", "-g", "batt").split(separator: "\n").first.map(String.init) ?? "",
      "loads": loads,
    ] as [String: Any], to: "run.json")
    try writePage(from: output.path)
  }

  // MARK: What a run measured

  struct Measurement {
    let title: String
    let unit: String
    let higherIsBetter: Bool
    /// One number per terminal that was measured. A runner writes zero for a
    /// terminal that gave it no samples, so only positive numbers are kept.
    let values: [String: Double]
    let ranked: Bool

    init(title: String, unit: String, higherIsBetter: Bool, ranked: Bool = true, values: [String: Double]) {
      self.ranked = ranked
      self.title = title
      self.unit = unit
      self.higherIsBetter = higherIsBetter
      self.values = values.filter { $0.value > 0 }
    }
  }

  struct Section {
    /// The run's subdirectory holding the comparison's result files.
    let key: String
    let title: String
    let method: String
    var measurements: [Measurement]
    /// Terminals the runner left out, and why.
    var skipped: [String: String] = [:]
  }

  enum Standing: String { case ahead = "Ahead", tied = "Tied", behind = "Behind" }

  /// A difference smaller than this share of the better number is a tie.
  static let tieMargin = 0.05

  /// How this app stands against the best of the other terminals. `factor`
  /// is how many times better this app does, so it is below 1 when behind.
  static func standing(_ measurement: Measurement) -> (best: String, factor: Double, standing: Standing)? {
    guard measurement.ranked else { return nil }
    let others = measurement.values.filter { $0.key != "terminal" }
    guard let ours = measurement.values["terminal"],
          let best = others.max(by: { ($0.value < $1.value) == measurement.higherIsBetter }) else { return nil }
    let factor = measurement.higherIsBetter ? ours / best.value : best.value / ours
    return (best.key, factor, abs(factor - 1) < tieMargin ? .tied : factor > 1 ? .ahead : .behind)
  }

  /// The sections whose result files exist in `directory`, in page order.
  static func sections(in directory: String) throws -> [Section] {
    func report(_ path: String) throws -> [String: Any]? {
      FileManager.default.fileExists(atPath: directory + "/" + path) ? try readJSONObject(directory + "/" + path) : nil
    }
    func skipped(_ report: [String: Any]) -> [String: String] { report["skipped"] as? [String: String] ?? [:] }
    /// One number per terminal, where `value` finds one in the terminal's record.
    func values(_ records: [String: Any], _ value: ([String: Any]) -> Double?) -> [String: Double] {
      records.compactMapValues { ($0 as? [String: Any]).flatMap(value) }
    }
    var sections: [Section] = []

    if let report = try report("throughput/comparison.json") {
      guard report["passed"] as? Bool == true else { throw Failure("the throughput comparison did not pass") }
      var medians: [String: [String: [Double]]] = [:]
      for trial in try report.objects("trials") {
        for (name, record) in try trial.object("apps") {
          guard let record = record as? [String: Any] else { continue }
          for workload in try record.object("report").objects("workloads") {
            medians[workload["name"] as? String ?? "", default: [:]][name, default: []]
              .append(try workload.object("mib_per_second").number("p50"))
          }
        }
      }
      let titles = ["Short ASCII lines", "Long ASCII lines", "ANSI truecolor", "Mixed Unicode"]
      sections.append(Section(
        key: "throughput", title: "PTY throughput",
        method: """
          A program inside each terminal writes \(try megabytes(report, "bytes_per_run")) MiB of one kind of text \
          to an alternate screen of 100 × 30 cells and waits for the reply to a cursor-position query, which \
          arrives once the terminal has parsed all of it. Each number is the mean of two trial medians over \
          \(ReportValue.integer(report["runs_per_workload"]) ?? 0) samples, one trial per launch order \
          (`dev compare-terminals`). The alternate screen keeps no history, and frames shown per second are \
          not measured.
          """,
        measurements: zip(BenchDriver.workloads, titles).map { name, title in
          Measurement(title: title, unit: "MiB/s", higherIsBetter: true,
                      values: (medians[name] ?? [:]).mapValues { $0.reduce(0, +) / Double($0.count) })
        }))
    }

    if let report = try report("workloads/workloads.json") {
      let apps = try report.object("apps")
      func row(_ title: String, _ unit: String, _ key: String, higherIsBetter: Bool = false) -> Measurement {
        Measurement(title: title, unit: unit, higherIsBetter: higherIsBetter,
                    ranked: key != "memory_filled_rss_mib",
                    values: values(apps) { ReportValue.number($0[key]) })
      }
      let lines = ReportValue.integer(report["history_lines"]) ?? 0
      sections.append(Section(
        key: "workloads", title: "Scrollback, redraw load and memory",
        method: """
          One program per terminal, on a 160 × 48 primary screen with \(lines) lines emitted \
          (`dev compare-workloads`). It floods styled, mixed-script lines into the scrollback five times, \
          redraws parts of the screen 60 times a second for six seconds, then prints \(lines) lines and \
          clears them. Processor time and resident memory are those of the terminal's main process as `ps` \
          reports them; helper processes and memory on the GPU are not counted.
          """,
        measurements: [
          row("Scrollback flood", "MiB/s", "scrollback_flood_p50_mib_per_s", higherIsBetter: true),
          row("Processor use at 60 redraws a second", "% of one core", "tui_60hz_cpu_percent"),
          row("Memory, idle", "MiB", "memory_idle_rss_mib"),
          row("Memory after \(lines) lines emitted", "MiB", "memory_filled_rss_mib"),
          row("Memory, after clearing the history", "MiB", "memory_cleared_rss_mib"),
        ], skipped: skipped(report)))
    }

    /// The median per terminal of one field of a runner's samples.
    func medians(_ report: [String: Any], _ key: String, dropFirst: Int = 0) throws -> [String: Double] {
      try report.object("samples").compactMapValues { samples in
        (samples as? [[String: Any]])?.dropFirst(dropFirst).compactMap { ReportValue.number($0[key]) }.median
      }
    }

    if let report = try report("startup/startup.json") {
      sections.append(Section(
        key: "startup", title: "Startup",
        method: """
          A new instance of each terminal is launched from its executable \
          \(ReportValue.integer(report["rounds"]) ?? 0) times, in rotating order; the first launch of each is \
          left out and the median of the rest is shown (`dev compare-startup`). The reply is the answer to a \
          cursor-position query asked by a program the terminal was told to run, so it is measured only for \
          terminals that take a command. The first launch after a restart is not measured.
          """,
        measurements: [
          Measurement(title: "Launch to a window on screen", unit: "ms", higherIsBetter: false,
                      values: try medians(report, "window_ms", dropFirst: 1)),
          Measurement(title: "Launch to the first reply to a program", unit: "ms", higherIsBetter: false,
                      values: try medians(report, "reply_ms", dropFirst: 1)),
        ], skipped: skipped(report)))
    }

    if let report = try report("shutdown/shutdown.json") {
      sections.append(Section(
        key: "shutdown", title: "Quitting",
        method: """
          Each terminal runs its default shell for 1.5 seconds and is then asked to quit the way Command-Q \
          does. The median of \(ReportValue.integer(report["rounds"]) ?? 0) quits is shown \
          (`dev compare-shutdown`).
          """,
        measurements: [
          Measurement(title: "Quit to the window gone", unit: "ms", higherIsBetter: false,
                      values: try medians(report, "window_gone_ms")),
          Measurement(title: "Quit to the process gone", unit: "ms", higherIsBetter: false,
                      values: try medians(report, "process_gone_ms")),
        ], skipped: skipped(report)))
    }

    if let report = try report("input-latency/input-latency.json") {
      let samples = try report.object("samples")
      func row(_ title: String, _ mode: String, _ share: Double) -> Measurement {
        Measurement(title: title, unit: "ms", higherIsBetter: false, values: values(samples) {
          CompareInputLatency.percentile($0[mode] as? [Double] ?? [], share)
        })
      }
      sections.append(Section(
        key: "input-latency", title: "Key to program",
        method: """
          A key event is posted to the terminal and timed until a program inside it reads the byte, over \
          \(ReportValue.integer(report["keys"]) ?? 0) keys: with the program idle, and while it floods the \
          terminal with output (`dev compare-input-latency`). The keyboard and the display are not part of it.
          """,
        measurements: [
          row("Idle, median", "idle", 0.5), row("Idle, 95th percentile", "idle", 0.95),
          row("During an output flood, median", "flood", 0.5),
          row("During an output flood, 95th percentile", "flood", 0.95),
        ], skipped: skipped(report)))
    }

    if let report = try report("interactive/interactive.json") {
      let apps = try report.object("apps")
      func row(_ title: String, _ unit: String, _ part: String, _ key: String,
               higherIsBetter: Bool = false) -> Measurement {
        Measurement(title: title, unit: unit, higherIsBetter: higherIsBetter,
                    ranked: part == "key_to_photon",
                    values: values(apps) { ReportValue.number(($0[part] as? [String: Any])?[key]) })
      }
      sections.append(Section(
        key: "interactive", title: "Key to screen, scrolling and resizing",
        method: """
          A key event is posted and timed until a screen capture at 240 frames a second shows the change; \
          the wheel scrolls through numbered input while distinct frames are counted. A window with \
          numbered input is resized and timed until the terminal answers again \
          (`dev compare-interactive`). The capture adds its own delay to every terminal alike.
          """,
        measurements: [
          row("Key to screen, median", "ms", "key_to_photon", "p50_ms"),
          row("Key to screen, 95th percentile", "ms", "key_to_photon", "p95_ms"),
          row("Distinct frames while scrolling", "frames/s", "scroll_smoothness", "effective_fps",
              higherIsBetter: true),
          row("Frame interval while scrolling, 95th percentile", "ms", "scroll_smoothness", "p95_delta_ms"),
          row("Resize after numbered input, median", "ms", "resize_reflow", "p50_ms"),
        ], skipped: skipped(report)))
    }
    return sections
  }

  private static func megabytes(_ report: [String: Any], _ key: String) throws -> String {
    number(try report.number(key) / 1_048_576)
  }

  // MARK: The page

  /// Three significant digits for small numbers, whole numbers from 100 up.
  static func number(_ value: Double) -> String {
    String(format: value >= 100 ? "%.0f" : value >= 10 ? "%.1f" : "%.2f", value)
  }

  static func writePage(from directory: String) throws {
    let run = try readJSONObject(directory + "/run.json")
    let text = try pageText(run: run, sections: try sections(in: directory),
                            report: (directory as NSString).lastPathComponent)
    try text.write(toFile: page, atomically: true, encoding: .utf8)
    print("Wrote \(page)")
  }

  static func pageText(run: [String: Any], sections: [Section], report: String) throws -> String {
    let judged = sections.flatMap { section in
      section.measurements.compactMap { measurement in standing(measurement).map { (section, measurement, $0) } }
    }
    func count(_ standing: Standing) -> Int { judged.filter { $0.2.standing == standing }.count }
    let commit = String((run["source_sha"] as? String ?? "").prefix(7))
    var lines = [
      "<!-- Written by `just benchmarks` from reports/\(report). Do not edit it: run the command again. -->",
      "# Benchmarks",
      "",
      "Measured on \(run["date"] as? String ?? "") at commit `\(commit)`, against the latest release of each "
        + "reference terminal. In \(judged.count) measurements Helge Terminal is ahead of every other terminal "
        + "in \(count(.ahead)), tied with the best of them in \(count(.tied)) and behind the best in "
        + "\(count(.behind)).",
      "",
      "| Measured | Measurement | Helge Terminal | Best other terminal | Standing |",
      "| --- | --- | ---: | ---: | --- |",
    ]
    for (section, measurement, result) in judged {
      let unit = " " + measurement.unit
      lines.append("| \(section.title) | \(measurement.title) | \(number(measurement.values["terminal"] ?? 0))\(unit) "
        + "| \(title(result.best)), \(number(measurement.values[result.best] ?? 0))\(unit) "
        + "| \(result.standing.rawValue), \(String(format: "%.2f", result.factor))× |")
    }
    lines += [
      "",
      "The factor is how many times better Helge Terminal does than the best other terminal in that row: "
        + "more throughput or frames, or less time, processor use or memory. A factor within "
        + "\(Int(tieMargin * 100))% of 1 is a tie. Every measurement of the run is on this page; each "
        + "section says what its numbers leave out and how busy the machine was.",
    ]

    for section in sections {
      let names = order.filter { name in section.measurements.contains { $0.values[name] != nil } }
      lines += ["", "## \(section.title)", "", section.method, "",
                "| Measurement | " + names.map(title).joined(separator: " | ") + " |",
                "| --- |" + names.map { _ in " ---: |" }.joined()]
      for measurement in section.measurements {
        let best = measurement.ranked ? (measurement.higherIsBetter ? measurement.values.values.max() : measurement.values.values.min()) : nil
        let cells = names.map { name -> String in
          guard let value = measurement.values[name] else { return "not measured" }
          return value == best ? "**\(number(value))**" : number(value)
        }
        lines.append("| \(measurement.title) (\(measurement.unit)) | " + cells.joined(separator: " | ") + " |")
      }
      let left = section.skipped.sorted { $0.key < $1.key }.map { "\(title($0.key)) (\($0.value))" }
      let load = (run["loads"] as? [String: [Double]])?[section.key] ?? []
      var note = "Bold marks the best ranked result. Filled memory, scrolling and resize are unranked because retained physical depth is unverified."
      if !left.isEmpty { note += " Not measured: " + left.joined(separator: "; ") + "." }
      if load.count == 2 {
        note += " The one-minute load average was \(number(load[0])) before these measurements and "
        note += "\(number(load[1])) after them."
      }
      lines += ["", note]
    }

    let unmeasured = run["unmeasured"] as? [String: String] ?? [:]
    if !unmeasured.isEmpty {
      lines += ["", "## Not measured in this run", ""]
      lines += unmeasured.sorted { $0.key < $1.key }.map { "- `dev compare-\($0.key)`: \($0.value)." }
    }

    let versions = run["versions"] as? [String: [String: String]] ?? [:]
    lines += [
      "", "## Versions and machine", "",
      "| Terminal | Version measured | Latest release |", "| --- | --- | --- |",
      "| Helge Terminal | commit `\(commit)`, diagnostic build | the commit this page was written at |",
    ]
    for reference in references {
      guard let version = versions[reference.name] else { continue }
      lines.append("| \(reference.title) | \(version["installed"] ?? "") "
        + "| \(version["latest"] ?? "comes with macOS") |")
    }
    lines += [
      "",
      "The latest release is the version in [Homebrew's cask index](https://formulae.brew.sh/cask/) when the "
        + "run started; the run stops before measuring when an installed terminal is older. The executable "
        + "measured has SHA-256 `\(run["executable_sha256"] as? String ?? "")`.",
      "",
      "\(run["hardware"] as? String ?? ""), \(run["os"] as? String ?? ""). \(run["power"] as? String ?? ""). "
        + "Every terminal is started as a separate instance with settings written for the run; "
        + "instances and settings the user has are left alone. The result files are in "
        + "[reports/\(report)](../reports/\(report)).",
      "", "## Measuring again", "",
      "```shell", "just benchmarks", "```", "",
      "This builds the diagnostic bundle, checks the versions, runs every comparison and rewrites this page. "
        + "It opens and closes terminal windows for about a quarter of an hour and wants a machine doing "
        + "nothing else. [Performance measurements](benchmarking.md) describes each runner and its limits "
        + "at length, and holds the earlier reports.",
      "",
    ]
    return lines.joined(separator: "\n")
  }
}
