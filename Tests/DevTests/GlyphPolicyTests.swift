import Foundation
import Testing
@testable import dev

/// Tests the justfile's `_glyph-rendering-tests` recipe: when the shared-heap
/// GPU suites run, and when a hosted runner's exact driver fault may skip them.
///
/// The recipe itself is run by `just`, in a temporary directory, so its shell
/// logic and exit status are what is tested. The compiler, the probe and the
/// nested recipes are replaced by scripts; nothing touches Metal or a window.
@Suite struct GlyphPolicyTests {
  struct Scenario {
    let name: String
    /// What the stand-in upload probe prints and how it exits.
    let probeStatus: Int
    let knownDevice: Bool
    let completedUpload: Bool
    /// The value of `TERMINAL_CI_GPU_POLICY`.
    let policy: String
    let cpuStatus: Int
    /// What the recipe must do.
    let expectedStatus: Int
    let runsGPUGate: Bool
    let writesSkip: Bool
  }

  static let scenarios = [
    Scenario(name: "known-driver-fault", probeStatus: 139, knownDevice: true, completedUpload: false, policy: "paravirtual",
             cpuStatus: 0, expectedStatus: 0, runsGPUGate: false, writesSkip: true),
    Scenario(name: "unknown-fault", probeStatus: 139, knownDevice: false, completedUpload: false, policy: "paravirtual",
             cpuStatus: 0, expectedStatus: 139, runsGPUGate: false, writesSkip: false),
    Scenario(name: "different-error", probeStatus: 1, knownDevice: true, completedUpload: false, policy: "paravirtual",
             cpuStatus: 0, expectedStatus: 1, runsGPUGate: false, writesSkip: false),
    Scenario(name: "probe-success", probeStatus: 0, knownDevice: true, completedUpload: true, policy: "paravirtual",
             cpuStatus: 0, expectedStatus: 0, runsGPUGate: true, writesSkip: false),
    Scenario(name: "later-driver-fault", probeStatus: 139, knownDevice: true, completedUpload: true, policy: "paravirtual",
             cpuStatus: 0, expectedStatus: 139, runsGPUGate: false, writesSkip: false),
    Scenario(name: "local-default", probeStatus: 139, knownDevice: true, completedUpload: false, policy: "",
             cpuStatus: 0, expectedStatus: 0, runsGPUGate: true, writesSkip: false),
    Scenario(name: "cpu-failure", probeStatus: 139, knownDevice: true, completedUpload: false, policy: "paravirtual",
             cpuStatus: 7, expectedStatus: 7, runsGPUGate: false, writesSkip: false),
  ]

  @Test("glyph policy: known-driver-fault") func knownDriverFault() throws { try check(Self.scenarios[0]) }
  @Test("glyph policy: unknown-fault") func unknownFault() throws { try check(Self.scenarios[1]) }
  @Test("glyph policy: different-error") func differentError() throws { try check(Self.scenarios[2]) }
  @Test("glyph policy: probe-success") func probeSuccess() throws { try check(Self.scenarios[3]) }
  @Test("glyph policy: later-driver-fault") func laterDriverFault() throws { try check(Self.scenarios[4]) }
  @Test("glyph policy: local-default") func localDefault() throws { try check(Self.scenarios[5]) }
  @Test("glyph policy: cpu-failure") func cpuFailure() throws { try check(Self.scenarios[6]) }

  /// The recipe's lines, from its name to the end of its indented body.
  func recipe(_ name: String = "_glyph-rendering-tests") throws -> String {
    let lines = try String(contentsOfFile: Repository.path("justfile"), encoding: .utf8)
      .split(separator: "\n", omittingEmptySubsequences: false)
    guard let start = lines.firstIndex(where: { $0.hasPrefix(name + ":") || $0.hasPrefix("@" + name + ":") }) else {
      throw Failure("missing GPU recipe \(name)")
    }
    let body = lines[(start + 1)...].prefix { $0.hasPrefix("    ") || $0.allSatisfy(\.isWhitespace) }
    return ([lines[start]] + body).joined(separator: "\n") + "\n"
  }

  @Test func sharedHeapRecipeRunsEveryMetalSuiteAndPropagatesFailure() throws {
    try withTemporaryDirectory("dev-metal-suites-") { directory in
      let runner = directory + "/runner"
      try writeScript("printf '%s\\n' \"$@\" > arguments; exit 7", to: runner)
      try ("swift_test := \"\(runner)\"\n" + recipe("_glyph-residency-tests"))
        .write(toFile: directory + "/justfile", atomically: true, encoding: .utf8)
      let result = try runCommand(["just", "--justfile", directory + "/justfile", "_glyph-residency-tests"],
                                 directory: directory)
      #expect(result.status == 7)
      let options = try String(contentsOfFile: directory + "/arguments", encoding: .utf8).split(separator: "\n").map(String.init)
      #expect(options == ["--skip-build", "--filter", "GlyphResidency", "--filter", "PresentationMetalTests",
                          "--filter", "GraphicsRenderedGapTests", "--filter", "RendererOffscreenSnapshotTests",
                          "--filter", "CanvasSnapshotAndPasteTests", "--filter", "ConcurrencySnapshotMetalTests"])
      for suite in ["GlyphResidency", "PresentationMetalTests", "GraphicsRenderedGapTests",
                    "RendererOffscreenSnapshotTests", "CanvasSnapshotAndPasteTests",
                    "ConcurrencySnapshotMetalTests"] {
        #expect(TestPipeline.applicationTestOptions.contains(suite), "the app lane must defer \(suite) to the probe gate")
      }
      #expect(!TestPipeline.applicationTestOptions.contains("PresentationTests"), "CPU geometry remains in the app gate")
    }
  }

  private func check(_ scenario: Scenario) throws {
    let just = try executablePath("just")
    try withTemporaryDirectory("dev-glyph-policy-") { directory in
      try FileManager.default.createDirectory(atPath: directory + "/bin", withIntermediateDirectories: true)
      try recipe().write(toFile: directory + "/justfile", atomically: true, encoding: .utf8)
      // Nested recipes only record that they were asked for; the CPU gate also exits as told.
      try writeScript("""
        printf '%s\\n' "$1" >> invoked
        if [[ "$1" == _glyph-raster-tests ]]; then exit "${CPU_STATUS:-0}"; fi
        """, to: directory + "/bin/just", interpreter: "/bin/bash")
      // `xcrun swift` prints a source list; `xcrun swiftc` installs the stand-in probe as the build product.
      try writeScript("""
        if [[ "$1" == swift ]]; then
          echo tests/MetalUploadProbe.swift
        else
          cp "$PROBE_SOURCE" target/native/metal-upload-probe
          chmod +x target/native/metal-upload-probe
        fi
        """, to: directory + "/bin/xcrun", interpreter: "/bin/bash")
      var markers = scenario.knownDevice ? """
        echo 'METAL_UPLOAD_DEVICE=name=Apple Paravirtual registry=1'
        echo 'METAL_UPLOAD_PROBE=after_shared_texture_replace'
        echo 'METAL_UPLOAD_PROBE=before_shared_heap_texture_replace'

        """ : "echo unknown\n"
      if scenario.completedUpload { markers += "echo 'METAL_UPLOAD_PROBE=after_shared_heap_texture_replace'\n" }
      try writeScript("\(markers)exit \(scenario.probeStatus)", to: directory + "/probe", interpreter: "/bin/bash")
      // A skip left by an earlier run must never survive a local pass or a failed run.
      let result = directory + "/reports/gpu-policy/glyph-residency.json"
      try FileManager.default.createDirectory(atPath: directory + "/reports/gpu-policy", withIntermediateDirectories: true)
      try #"{"status":"stale"}"#.write(toFile: result, atomically: true, encoding: .utf8)

      let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
      let finished = try runCommand(
        [just, "--justfile", directory + "/justfile", "_glyph-rendering-tests"],
        adding: ["PATH": "\(directory)/bin:\(path)", "PROBE_SOURCE": directory + "/probe",
                 "TERMINAL_CI_GPU_POLICY": scenario.policy, "CPU_STATUS": String(scenario.cpuStatus)],
        directory: directory)
      let calls = ((try? String(contentsOfFile: directory + "/invoked", encoding: .utf8)) ?? "").split(separator: "\n")
      #expect(!finished.signalled && Int(finished.code) == scenario.expectedStatus,
                 "status \(finished.exitStatus), expected \(scenario.expectedStatus)\n\(finished.output)")
      #expect(calls.first == "_glyph-raster-tests", "missing CPU gate")
      #expect(calls.contains("_glyph-residency-tests") == scenario.runsGPUGate, "wrong GPU gate")
      #expect(FileManager.default.fileExists(atPath: result) == scenario.writesSkip, "wrong skip report")
      if scenario.writesSkip {
        let receipt = try JSONValue(parsingFile: result)
        #expect(receipt["status"]?.text == "skipped", "invalid skip report")
        #expect(receipt["suites"]?.elements?.compactMap(\.text) == [
          "GlyphResidency", "PresentationMetalTests", "GraphicsRenderedGapTests",
          "RendererOffscreenSnapshotTests", "CanvasSnapshotAndPasteTests",
          "ConcurrencySnapshotMetalTests"
        ])
      }
    }
  }
}
