// swift-tools-version: 6.0
import PackageDescription

// Three hosts built only from the package's public interface: an AppKit window
// with a login shell, an AppKit replay window using a transport, and a SwiftUI
// window exercising TerminalView and TerminalFontPack. See docs/embedding.md.
// Unused targets and Sparkle are pruned by SwiftPM from consumer dependency
// graphs. Optional URL/revision exercise the same public hosts.
let terminal: Package.Dependency = {
  if let url = Context.environment["TERMINAL_EMBEDDING_URL"],
     let revision = Context.environment["TERMINAL_EMBEDDING_REVISION"] {
    return .package(name: "Terminal", url: url, revision: revision)
  }
  return .package(name: "Terminal", path: "../..")
}()
let package = Package(
  name: "EmbeddingExample",
  platforms: [.macOS(.v14)],
  dependencies: [terminal],
  targets: [
    .executableTarget(
      name: "EmbeddingExample",
      dependencies: [
        .product(name: "TerminalUI", package: "Terminal"),
        .product(name: "TerminalHost", package: "Terminal"),
      ],
      swiftSettings: [.swiftLanguageMode(.v6)]),
    // A terminal with no process: a transport replays a recording into it.
    .executableTarget(
      name: "ReplayExample",
      dependencies: [
        .product(name: "TerminalUI", package: "Terminal"),
        .product(name: "TerminalHost", package: "Terminal"),
      ],
      swiftSettings: [.swiftLanguageMode(.v6)]),
    // A SwiftUI terminal exercising TerminalView modifiers and TerminalFontPack.
    .executableTarget(
      name: "SwiftUIExample",
      dependencies: [
        .product(name: "TerminalUI", package: "Terminal"),
        .product(name: "TerminalHost", package: "Terminal"),
        .product(name: "TerminalFonts", package: "Terminal"),
      ],
      swiftSettings: [.swiftLanguageMode(.v6)]),
  ])
