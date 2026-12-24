import Foundation
import Testing
@testable import dev

@Suite struct TestPipelineTests {
  @Test func lanesOverlapButEachLaneRemainsSerial() throws {
    final class State: @unchecked Sendable {
      let lock = NSLock(), aStarted = DispatchSemaphore(value: 0), bStarted = DispatchSemaphore(value: 0)
      var order: [String] = []
      var metOtherLane = 0
      func record(_ value: String) { lock.lock(); order.append(value); lock.unlock() }
    }
    let state = State()
    let lanes = [["a1", "a2"], ["b1", "b2"]].map { $0.map { TestPipeline.Phase(name: $0, arguments: []) } }
    try TestPipeline.run(lanes: lanes) { phase in
      state.record(phase.name + "-start")
      if phase.name.hasSuffix("1") {
        // A serial implementation times out, rather than hanging the suite.
        let own = phase.name == "a1" ? state.aStarted : state.bStarted
        let other = phase.name == "a1" ? state.bStarted : state.aStarted
        own.signal()
        let met = other.wait(timeout: .now() + 20) == .success
        state.lock.lock(); state.metOtherLane += met ? 1 : 0; state.lock.unlock()
      }
      state.record(phase.name + "-end")
    }
    #expect(state.metOtherLane == 2)
    for prefix in ["a", "b"] {
      #expect(state.order.firstIndex(of: prefix + "1-end")! < state.order.firstIndex(of: prefix + "2-start")!)
    }
  }

  @Test func aFailedLaneStopsAndTheOtherLaneIsJoined() throws {
    final class State: @unchecked Sendable {
      let lock = NSLock()
      var events: [String] = []
      func record(_ value: String) { lock.lock(); events.append(value); lock.unlock() }
    }
    let state = State()
    let lanes = [["failed", "must-not-run"], ["other", "joined"]]
      .map { $0.map { TestPipeline.Phase(name: $0, arguments: []) } }
    let error = try #require(throws: Failure.self) {
      try TestPipeline.run(lanes: lanes) { phase in
        if phase.name == "failed" { throw Failure("fixture failed") }
        state.record(phase.name)
      }
    }
    #expect(error.message.contains("fixture failed"))
    #expect(state.events == ["other", "joined"])
    #expect(throws: Failure.self) { try TestPipeline.run(lanes: []) { _ in } }
    #expect(throws: Failure.self) { try TestPipeline.run(lanes: [[], [], []]) { _ in } }
  }

  @Test func aReportCutShortFailsItsPhase() throws {
    try withTemporaryDirectory("test-report-") { root in
      let phase = TestPipeline.Phase(name: "app-tests", arguments: [], report: root + "/app.xml")
      #expect(throws: Failure.self, "missing") { try TestPipeline.requireCompleteReport(phase) }
      // What a process that exits early leaves behind.
      let opening = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<testsuites>\n"
      try Data(opening.utf8).write(to: URL(fileURLWithPath: phase.report!))
      #expect(throws: Failure.self, "cut short") { try TestPipeline.requireCompleteReport(phase) }
      let rest = "<testsuite tests=\"1\">\n<testcase name=\"a()\" />\n</testsuite>\n</testsuites>\n"
      try Data((opening + rest).utf8).write(to: URL(fileURLWithPath: phase.report!))
      try TestPipeline.requireCompleteReport(phase)
      try TestPipeline.requireCompleteReport(TestPipeline.Phase(name: "bundle", arguments: []))
    }
  }

  @Test func prebuiltRunnerKeepsFiltersRuntimeOverridesAndFailures() throws {
    try withTemporaryDirectory("prebuilt-tests-") { root in
      let helper = root + "/toolchain/usr/libexec/swift/pm/swiftpm-testing-helper"
      let bundle = root + "/products/DevTests.xctest/Contents/MacOS/DevTests"
      for file in [helper, bundle] {
        try FileManager.default.createDirectory(atPath: URL(fileURLWithPath: file).deletingLastPathComponent().path,
                                                withIntermediateDirectories: true)
      }
      try Data().write(to: URL(fileURLWithPath: bundle))
      try writeScript("printf '%s\\n' \"$@\"; printf '%s\\n' \"$NO_COLOR\"; exit 7", to: helper)
      let runner = try PrebuiltTests.runner(products: root + "/products", target: "DevTests", swift: root + "/toolchain/usr/bin/swift",
                                            platform: root + "/platform", environment: ["DYLD_FRAMEWORK_PATH": "/override"])
      let result = try runCommand(runner.arguments(["--filter", "DevTests", "--xunit-output", root + "/developer.xml"]),
                                 adding: runner.environment)
      #expect(result.status == 7)
      let arguments = result.output.split(separator: "\n").map(String.init)
      #expect(arguments.contains(bundle))
      #expect(arguments.contains("--no-parallel") && arguments.contains("swift-testing"))
      #expect(arguments.contains("DevTests") && arguments.contains(root + "/developer.xml"))
      // macOS strips DYLD_* when an interpreter is a protected system binary;
      // inspect the native helper's launch environment rather than a shell's.
      #expect(runner.environment["DYLD_FRAMEWORK_PATH"] == "/override:" + root + "/platform/Developer/Library/Frameworks")
      #expect(arguments.last == "1")
      try FileManager.default.removeItem(atPath: bundle)
      #expect(throws: Failure.self) {
        try PrebuiltTests.runner(products: root + "/products", target: "DevTests", swift: root + "/toolchain/usr/bin/swift",
                                 platform: root + "/platform", environment: [:])
      }
    }
  }
}
