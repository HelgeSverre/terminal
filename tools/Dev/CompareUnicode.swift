import Foundation

/// Runs Jeff Quast's ucs-detect in every terminal and compares how each one
/// places Unicode text.
///
/// ucs-detect prints a code point or grapheme cluster, asks the terminal where
/// the cursor went, and compares the answer with the width the Python
/// `wcwidth` specification gives it. Each terminal is launched fresh, runs the
/// same pinned ucs-detect release once, and is stopped. The scores are the
/// share of tested strings each terminal advanced by the expected width, per
/// category, as ucs-detect's published results compute them for its default
/// test set. Its feature probes (DEC modes, XTGETTCAP, graphics, clipboard) are
/// kept in each terminal's report but not scored here.
enum CompareUnicode {
  static let command = Command(
    name: "compare-unicode", usage: "APP NEW_OUTPUT_DIRECTORY [MINUTES]",
    summary: "Run ucs-detect in APP and the reference terminals and compare Unicode width scores.",
    run: run)

  /// The ucs-detect release every terminal runs. Change it on purpose: scores
  /// from different releases test different strings.
  static let release = "2.3.13"

  /// A category ucs-detect reports, and the key of its results.
  struct Category {
    let title: String
    let key: String
  }

  static let categories = [
    Category(title: "WIDE", key: "unicode_wide_results"),
    Category(title: "NARROW", key: "narrow_results"),
    Category(title: "ZWJ", key: "emoji_zwj_results"),
    Category(title: "VS16", key: "emoji_vs16_results"),
    Category(title: "VS15", key: "emoji_vs15_results"),
    Category(title: "SRI", key: "sri_results"),
    Category(title: "SFZ", key: "sfz_results"),
    Category(title: "RI", key: "ri_results"),
  ]

  static func run(_ arguments: [String]) throws {
    guard (2...3).contains(arguments.count) else { throw Failure.usage(command) }
    let app = URL(fileURLWithPath: arguments[0]).standardizedFileURL.path
    let minutes = arguments.count == 3 ? Int(arguments[2]) ?? 0 : 30
    guard minutes >= 1 else { throw Failure("MINUTES must be at least 1") }
    let uvx = try executablePath("uvx")
    // Fetch the release once, outside any terminal, so a missing uv or
    // network fails here instead of inside a window.
    let warm = try runCommand([uvx, "--from", "ucs-detect==\(release)", "ucs-detect", "--help"])
    guard warm.succeeded else { throw Failure("cannot run ucs-detect \(release) through uvx:\n\(warm.output)") }

    let output = try OutputDirectory(creating: arguments[1])
    let (measured, skipped) = try Terminal.available(app: app, output: output)
    let loadBefore = Host.loadAverage
    var reports: [String: [String: Any]] = [:]
    var unreached = skipped
    var withoutProbes: [String: String] = [:]
    let limit = UInt64(minutes) * 60_000_000_000
    for terminal in measured {
      do {
        reports[terminal.name] = try measure(terminal, uvx: uvx, output: output, limit: limit, probes: true)
      } catch let failure as Failure {
        // A terminal that stops answering after ucs-detect's feature probes
        // can still be measured without them: the width tests do not use them.
        do {
          usleep(500_000)
          reports[terminal.name] = try measure(terminal, uvx: uvx, output: output, limit: limit, probes: false)
          withoutProbes[terminal.name] = failure.message
        } catch let second as Failure {
          unreached[terminal.name] = "\(failure.message); without feature probes, \(second.message)"
        }
      }
      usleep(500_000)
    }

    let scores = reports.mapValues(score)
    try output.write(json: [
      "app": app, "system": Host.system, "ucs_detect": release,
      "method": "ucs-detect \(release), default test set, once per terminal in a fresh instance; a score is the share of tested strings the terminal advanced by the width the wcwidth specification gives",
      "unit": "percent of tested strings; seconds for elapsed",
      "load_before": loadBefore, "load_after": Host.loadAverage, "skipped": unreached,
      "measured_without_feature_probes": withoutProbes, "scores": scores,
    ], to: "unicode.json")

    print("Percent of tested strings placed at the wcwidth width, ucs-detect \(release). LANG is the geometric mean over languages.")
    let names = measured.map(\.name).filter { scores[$0] != nil }
    func value(_ name: String, _ key: String) -> [Double] {
      (scores[name]?[key] as? [String: Any]).flatMap { ReportValue.number($0["percent"]) }.map { [$0] } ?? []
    }
    Table.print(rows: names, skipped: unreached, columns:
      categories.map { category in ("\(category.title) (%)", { value($0, category.key) }) }
      + [("LANG (%)", { value($0, "language_results") }),
         ("time (s)", { name in [ReportValue.number(scores[name]?["seconds_elapsed"])].compactMap { $0 } })],
      decimals: 1, minimumWidth: 11)
    for (name, reason) in withoutProbes.sorted(by: { $0.key < $1.key }) {
      print("\(name): measured without ucs-detect's feature probes (with them, \(reason))")
    }
  }

  /// Runs ucs-detect once in a fresh instance of `terminal` and returns its
  /// report. Without `probes`, ucs-detect skips its terminal feature probes.
  static func measure(_ terminal: Terminal, uvx: String, output: OutputDirectory, limit: UInt64,
                      probes: Bool) throws -> [String: Any] {
    let report = output.file("\(terminal.name).json")
    let status = report + ".status"
    for stale in [report, status] { try? FileManager.default.removeItem(atPath: stale) }
    let script = output.file("ucs-detect-\(terminal.name)\(probes ? "" : "-without-probes")")
    // ucs-detect talks to the terminal on standard output here, so that its
    // progress and errors can go to a log the run keeps. WezTerm sometimes
    // takes longer than ucs-detect's default three seconds to answer a cursor
    // report; a slow answer changes no result, but a missed one ends the run.
    try writeScript("""
      '\(uvx)' --from 'ucs-detect==\(release)' ucs-detect --save-json "$1" --stream stdout --timeout-cps 10 \\
        --set-software-name '\(terminal.name)' --no-final-summary\(probes ? "" : " --no-terminal-test") 2> "$1.log"
      echo $? > "$1.status"
      """, to: script)
    let process: OwnedProcess
    // The terminal this tool runs in would otherwise pass its own identity
    // on to a terminal that does not set these, and ucs-detect reads them.
    let inherited = ["TERM_PROGRAM", "TERM_PROGRAM_VERSION", "COLORTERM"]
    if let command = terminal.command {
      process = try OwnedProcess(executable: terminal.executable, arguments: command(script, report), removing: inherited)
    } else {
      // A terminal that takes no command runs the default shell; a zsh
      // start-up file hands that shell over to the script.
      let shellDirectory = output.file("zdotdir-\(terminal.name)")
      try FileManager.default.createDirectory(atPath: shellDirectory, withIntermediateDirectories: true)
      try "exec '\(script)' '\(report)'\n".write(toFile: shellDirectory + "/.zshrc", atomically: true, encoding: .utf8)
      process = try OwnedProcess(executable: terminal.executable, arguments: terminal.bare,
                                 environment: ["ZDOTDIR": shellDirectory, "SHELL": "/bin/zsh"], removing: inherited)
    }
    defer { process.stop() }
    let deadline = process.launchedAt + limit
    while !FileManager.default.fileExists(atPath: status), Clock.now < deadline, process.isRunning {
      usleep(200_000)
    }
    // The status line can land a moment after the terminal has exited.
    usleep(200_000)
    guard let code = try? String(contentsOfFile: status, encoding: .utf8) else {
      throw Failure(process.isRunning
        ? "ucs-detect did not finish within \(limit / 60_000_000_000) minutes"
        : "the terminal exited before ucs-detect finished")
    }
    guard code.trimmingCharacters(in: .whitespacesAndNewlines) == "0" else {
      // ucs-detect reports a cursor report that never came on the terminal itself.
      throw Failure("ucs-detect exited with status \(code.trimmingCharacters(in: .whitespacesAndNewlines)), as when the terminal stops answering cursor reports")
    }
    var object = try readJSONObject(report)
    object["bundle_version"] = bundleVersion(of: terminal.executable)
    return object
  }

  /// The scores ucs-detect's published results compute from one report.
  static func score(_ report: [String: Any]) -> [String: Any] {
    let tests = report["test_results"] as? [String: Any] ?? [:]
    var scores: [String: Any] = [:]
    for category in categories {
      // Each category holds one entry, keyed by the Unicode version it tested.
      guard let result = (tests[category.key] as? [String: Any])?.values.first as? [String: Any],
            let total = ReportValue.integer(result["n_total"]), let errors = ReportValue.integer(result["n_errors"]),
            total > 0 else { continue }
      scores[category.key] = ["passed": total - errors, "total": total,
                              "percent": Double(total - errors) / Double(total) * 100]
    }
    // Languages are combined by geometric mean, a language at 0 % counting as 0.01 %.
    let languages = (tests["language_results"] as? [String: Any] ?? [:]).values.compactMap {
      ($0 as? [String: Any]).flatMap { ReportValue.number($0["pct_success"]) }
    }
    if !languages.isEmpty {
      let logs = languages.map { log(max($0 / 100, 0.0001)) }
      scores["language_results"] = ["languages": languages.count,
                                    "percent": exp(logs.reduce(0, +) / Double(logs.count)) * 100]
    }
    let detected = report["terminal_results"] as? [String: Any] ?? [:]
    scores["seconds_elapsed"] = report["seconds_elapsed"]
    scores["software"] = detected["software_name"] ?? NSNull()
    scores["software_version"] = detected["software_version"] ?? NSNull()
    scores["bundle_version"] = report["bundle_version"] ?? NSNull()
    scores["unicode_version"] = report["unicode_version"] ?? NSNull()
    scores["wcwidth_version"] = report["wcwidth_version"] ?? NSNull()
    return scores
  }

  /// The short version in the Info.plist of the bundle around `executable`.
  static func bundleVersion(of executable: String) -> Any {
    let plist = URL(fileURLWithPath: executable).deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Info.plist")
    guard let data = try? Data(contentsOf: plist),
          let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
      return NSNull()
    }
    return info["CFBundleShortVersionString"] ?? NSNull()
  }
}
