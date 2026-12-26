import Foundation
import Testing
@testable import dev

@Suite struct XCFrameworkTests {
  @Test("xcframework: options accept separate and attached values and reject invalid arguments")
  func optionParsing() throws {
    #expect(try XCFramework.parseOptions([]) == XCFramework.Configuration(output: nil, signIdentity: nil))
    #expect(
      try XCFramework.parseOptions(["--output", "out/sdk.zip", "--sign", "Developer ID Application: Test"])
        == XCFramework.Configuration(output: "out/sdk.zip", signIdentity: "Developer ID Application: Test"))
    #expect(
      try XCFramework.parseOptions(["--output=out/sdk.zip", "--sign=-"])
        == XCFramework.Configuration(output: "out/sdk.zip", signIdentity: "-"))

    #expect(throws: Failure.self) { _ = try XCFramework.parseOptions(["positional"]) }
    #expect(throws: Failure.self) { _ = try XCFramework.parseOptions(["--unknown", "value"]) }
    #expect(throws: Failure.self) { _ = try XCFramework.parseOptions(["--output"]) }
    #expect(throws: Failure.self) { _ = try XCFramework.parseOptions(["--sign"]) }
    #expect(throws: Failure.self) { _ = try XCFramework.parseOptions(["--output", "  "]) }
    #expect(throws: Failure.self) { _ = try XCFramework.parseOptions(["--sign", ""]) }
  }

  @Test("xcframework: output path resolves default under dist/release or caller-relative override")
  func outputPathResolution() throws {
    #expect(
      XCFramework.defaultOutputPath(version: "0.7.6", root: "/repo")
        == "/repo/dist/release/HelgeTerminal-SDK-0.7.6.xcframework.zip")
    #expect(
      XCFramework.resolveOutputPath(nil, version: "0.7.6", root: "/repo", currentDirectory: "/work")
        == "/repo/dist/release/HelgeTerminal-SDK-0.7.6.xcframework.zip")
    #expect(
      XCFramework.resolveOutputPath("custom/sdk.xcframework.zip", version: "0.7.6", root: "/repo", currentDirectory: "/work")
        == "/work/custom/sdk.xcframework.zip")
    #expect(
      XCFramework.resolveOutputPath("/tmp/sdk.xcframework.zip", version: "0.7.6", root: "/repo", currentDirectory: "/work")
        == "/tmp/sdk.xcframework.zip")
  }

  @Test("xcframework: bundle version reads Info.plist and rejects malformed versions")
  func bundleVersionReading() throws {
    try withTemporaryDirectory("dev-xcframework-version-") { root in
      let plistDirectory = root + "/Resources/Terminal"
      try FileManager.default.createDirectory(atPath: plistDirectory, withIntermediateDirectories: true)
      let plistPath = plistDirectory + "/Info.plist"

      try """
        <plist version="1.0"><dict>
          <key>CFBundleShortVersionString</key><string>1.4.2</string>
          <key>CFBundleVersion</key><string>99</string>
        </dict></plist>
        """.write(toFile: plistPath, atomically: true, encoding: .utf8)
      #expect(
        try XCFramework.readBundleVersion(root: root)
          == XCFramework.BundleVersion(shortVersion: "1.4.2", buildVersion: "99"))

      try """
        <plist version="1.0"><dict>
          <key>CFBundleShortVersionString</key><string>1.4</string>
        </dict></plist>
        """.write(toFile: plistPath, atomically: true, encoding: .utf8)
      #expect(throws: Failure.self) { _ = try XCFramework.readBundleVersion(root: root) }
    }
  }

  @Test("xcframework: swiftinterface sanitization strips internal TerminalInterop import and rejects leaked symbols")
  func swiftInterfaceSanitization() throws {
    let raw = """
      // swift-interface-format-version: 1.0
      import Foundation
      import TerminalInterop
      import Swift
      public struct Example : Swift::Sendable {}
      """
    let cleaned = try XCFramework.sanitizeSwiftInterface(raw, moduleName: "TerminalEngine")
    #expect(!cleaned.contains("TerminalInterop"))
    #expect(cleaned.contains("import Foundation"))
    #expect(cleaned.contains("public struct Example"))

    let leaked = """
      import Foundation
      import TerminalInterop
      public func leak() -> TerminalInterop::TerminalProcess
      """
    #expect(throws: Failure.self) {
      _ = try XCFramework.sanitizeSwiftInterface(leaked, moduleName: "TerminalHost")
    }
  }

  @Test("xcframework: codesign uses ad-hoc by default and hardened runtime with timestamp for Developer ID")
  func codesignArguments() {
    #expect(
      XCFramework.codesignArguments(path: "/tmp/A.framework", identity: nil)
        == ["/usr/bin/codesign", "--force", "--sign", "-", "/tmp/A.framework"])
    #expect(
      XCFramework.codesignArguments(path: "/tmp/A.framework", identity: "-")
        == ["/usr/bin/codesign", "--force", "--sign", "-", "/tmp/A.framework"])
    #expect(
      XCFramework.codesignArguments(path: "/tmp/A.framework", identity: "Developer ID Application: Example")
        == [
          "/usr/bin/codesign", "--force", "--options", "runtime", "--timestamp",
          "--sign", "Developer ID Application: Example", "/tmp/A.framework",
        ])
  }

  @Test("xcframework: framework Info.plist encodes valid macOS framework metadata")
  func frameworkInfoPlist() throws {
    let data = try XCFramework.frameworkInfoPlist(
      moduleName: "TerminalUI",
      version: XCFramework.BundleVersion(shortVersion: "0.7.6", buildVersion: "36"),
      minimumSystem: "14.0")
    let plist = try #require(
      PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    #expect(plist["CFBundleExecutable"] as? String == "TerminalUI")
    #expect(plist["CFBundleIdentifier"] as? String == "no.helgesverre.terminal.TerminalUI")
    #expect(plist["CFBundlePackageType"] as? String == "FMWK")
    #expect(plist["CFBundleShortVersionString"] as? String == "0.7.6")
    #expect(plist["CFBundleVersion"] as? String == "36")
    #expect(plist["LSMinimumSystemVersion"] as? String == "14.0")
    #expect(plist["CFBundleSupportedPlatforms"] as? [String] == ["MacOSX"])
  }

  @Test("xcframework: library module graph matches AppBundle dependency order")
  func moduleGraphMatchesAppBundle() {
    #expect(XCFramework.modules.map(\.name) == AppBundle.libraryModules)
  }
}
