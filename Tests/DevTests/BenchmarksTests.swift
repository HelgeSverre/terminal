import Foundation
import Testing
@testable import dev

@Suite struct BenchmarksTests {
  private let references = [
    Benchmarks.Reference(name: "kitty", title: "Kitty", bundle: "/fixture/kitty.app", cask: "kitty"),
    Benchmarks.Reference(name: "ghostty", title: "Ghostty", bundle: "/fixture/Ghostty.app", cask: "ghostty"),
    Benchmarks.Reference(name: "alacritty", title: "Alacritty", bundle: "/fixture/Alacritty.app", cask: "alacritty"),
    Benchmarks.Reference(name: "apple_terminal", title: "Apple Terminal", bundle: "/fixture/Terminal.app", cask: nil),
  ]
  private let installed = ["kitty": "0.45.0", "ghostty": "1.4.0", "apple_terminal": "2.14"]

  @Test("benchmarks: a reference terminal behind its latest release stops the run") func aStaleReferenceStopsTheRun() {
    let failure = #expect(throws: Failure.self) {
      try Benchmarks.checkVersions(references, installed: { installed[$0.name] },
                                   latest: { $0 == "kitty" ? "0.51.1" : "1.4.0" })
    }
    #expect(failure?.message.contains("Kitty 0.45.0 is installed; the latest is 0.51.1") == true)
    #expect(failure?.message.contains("brew upgrade --cask kitty") == true)
    #expect(failure?.message.contains("Ghostty") == false, "a current terminal is not named")
  }

  @Test("benchmarks: current terminals pass; one not installed or without a cask is not looked up")
  func currentTerminalsPass() throws {
    var asked: [String] = []
    let versions = try Benchmarks.checkVersions(references, installed: { installed[$0.name] }, latest: {
      asked.append($0)
      return $0 == "kitty" ? "0.45.0" : "1.4.0"
    })
    #expect(asked == ["kitty", "ghostty"])
    #expect(versions["ghostty"] == ["installed": "1.4.0", "latest": "1.4.0"])
    #expect(versions["apple_terminal"] == ["installed": "2.14"])
    #expect(versions["alacritty"] == nil)
  }

  @Test("benchmarks: standing compares with the best other terminal, in the measurement's direction")
  func standingFollowsTheDirection() throws {
    func standing(_ ours: Double, higherIsBetter: Bool) throws -> (String, Benchmarks.Standing) {
      let result = try #require(Benchmarks.standing(Benchmarks.Measurement(
        title: "", unit: "", higherIsBetter: higherIsBetter, values: ["terminal": ours, "ghostty": 200, "kitty": 100])))
      return (result.best, result.standing)
    }
    #expect(try standing(250, higherIsBetter: true) == ("ghostty", .ahead))
    #expect(try standing(195, higherIsBetter: true) == ("ghostty", .tied))
    #expect(try standing(150, higherIsBetter: true) == ("ghostty", .behind), "ahead of Kitty alone is behind")
    #expect(try standing(80, higherIsBetter: false) == ("kitty", .ahead))
    #expect(try standing(104, higherIsBetter: false) == ("kitty", .tied))
    #expect(try standing(150, higherIsBetter: false) == ("kitty", .behind))
    #expect(Benchmarks.standing(Benchmarks.Measurement(
      title: "", unit: "", higherIsBetter: true, values: ["terminal": 1])) == nil, "nothing to compare with")
  }

  @Test("benchmarks: the page shows every measurement of a run, lost ones too") func thePageShowsEveryMeasurement() throws {
    try withTemporaryDirectory("dev-benchmarks-") { directory in
      func workload(_ rate: Double) -> [[String: Any]] {
        BenchDriver.workloads.map { ["name": $0, "mib_per_second": ["p50": $0 == "unicode" ? rate / 2 : rate]] }
      }
      func trial(_ ours: Double) -> [String: Any] {
        ["apps": ["terminal": ["report": ["workloads": workload(ours)]],
                  "ghostty": ["report": ["workloads": workload(200)]]]]
      }
      try FileManager.default.createDirectory(atPath: directory + "/throughput", withIntermediateDirectories: true)
      try FileManager.default.createDirectory(atPath: directory + "/startup", withIntermediateDirectories: true)
      try writeJSON(["passed": true, "bytes_per_run": 16_777_216, "runs_per_workload": 10,
                     "trials": [trial(300), trial(320)]], to: directory + "/throughput/comparison.json")
      try writeJSON(["rounds": 3, "skipped": ["iterm2": "already running; left alone"], "samples": [
        "terminal": [["window_ms": 900.0, "reply_ms": 90.0], ["window_ms": 120.0, "reply_ms": 90.0],
                     ["window_ms": 130.0, "reply_ms": 92.0]],
        "apple_terminal": [["window_ms": 500.0], ["window_ms": 100.0], ["window_ms": 104.0]],
        "kitty": [["window_ms": 0.0, "reply_ms": 0.0], ["window_ms": 0.0, "reply_ms": 0.0]],
      ]], to: directory + "/startup/startup.json")

      let sections = try Benchmarks.sections(in: directory)
      #expect(sections.map(\.title) == ["PTY throughput", "Startup"])
      let page = try Benchmarks.pageText(run: [
        "date": "16 December 2026", "source_sha": "0123456789abcdef", "unmeasured": ["interactive": "no permission"],
        "versions": ["ghostty": ["installed": "1.4.0", "latest": "1.4.0"]], "loads": ["startup": [2.5, 3.0]],
      ], sections: sections, report: "benchmarks-fixture")
      #expect(page.contains("In 5 measurements Helge Terminal is ahead of every other terminal in 4, "
        + "tied with the best of them in 0 and behind the best in 1."))
      #expect(page.contains("| PTY throughput | Short ASCII lines | 310 MiB/s | Ghostty, 200 MiB/s | Ahead, 1.55× |"))
      #expect(page.contains("| PTY throughput | Mixed Unicode | 155 MiB/s | Ghostty, 100 MiB/s | Ahead, 1.55× |"))
      #expect(page.contains("| Startup | Launch to a window on screen | 130 ms | Apple Terminal, 104 ms | Behind, 0.80× |"),
              "the first launch is left out, a loss is shown, and a terminal without samples is not the best")
      #expect(page.contains("| Launch to the first reply to a program (ms) | **92.0** | not measured |"))
      #expect(page.contains("Not measured: iTerm2 (already running; left alone). The one-minute load average "
        + "was 2.50 before these measurements and 3.00 after them."))
      #expect(page.contains("- `dev compare-interactive`: no permission."))
      #expect(page.contains("| Ghostty | 1.4.0 | 1.4.0 |"))
    }
  }

  @Test("benchmarks: a throughput comparison that did not pass is not published") func aFailedComparisonIsNotPublished() throws {
    try withTemporaryDirectory("dev-benchmarks-") { directory in
      try FileManager.default.createDirectory(atPath: directory + "/throughput", withIntermediateDirectories: true)
      try writeJSON(["passed": false, "trials": [[String: Any]]()], to: directory + "/throughput/comparison.json")
      #expect(throws: Failure.self) { try Benchmarks.sections(in: directory) }
    }
  }
}

@Test func historyProbeRejectsEvictedPrefix() {
  #expect(HistoryProbe.verify("Line 000000 sentinel\nLine 000001 sentinel\n", count: 2))
  #expect(!HistoryProbe.verify("Line 000001 sentinel\n", count: 2))
  let row = Benchmarks.Measurement(title: "Memory", unit: "MiB", higherIsBetter: false,
    ranked: false, values: ["terminal": 1, "kitty": 2])
  #expect(Benchmarks.standing(row) == nil)
}
