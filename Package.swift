// swift-tools-version: 6.1
import PackageDescription

// The package exports libraries and a launcher helper (see docs/embedding.md)
// alongside the repository's app, developer tool and test targets. Unused
// targets and Sparkle are pruned by SwiftPM from consumer dependency graphs.
//
// Internal test instrumentation is gated behind the opt-in `TestHooks` trait
// (disabled by default for both consumers and app builds).
let testHooks: [SwiftSetting] = [
  .define("SESSION_IO_TESTING", .when(traits: ["TestHooks"])),
  .define("GLYPH_RESIDENCY_TESTING", .when(traits: ["TestHooks"])),
  .define("SNAPSHOT_ABI_DIAGNOSTICS", .when(traits: ["TestHooks"])),
]

let libraries: [Target] = [
  // The C declarations of the emulator's interface, and the PTY spawn.
  .target(name: "TerminalInterop", path: "Sources/TerminalInterop"),
  // The emulator: parser, document, reflow, selection, search and text
  // width. No window system, no process handling.
  .target(
    name: "TerminalEngine", dependencies: ["TerminalInterop"], path: "Sources/TerminalEngine",
    swiftSettings: testHooks),
  // A terminal with a child process on a PTY: reading, writing, resizing
  // and the order of everything that touches the emulator.
  .target(
    name: "TerminalHost", dependencies: ["TerminalEngine", "TerminalInterop"], path: "Sources/TerminalHost",
    resources: [
      .embedInCode("Resources/ShellIntegration/zsh/.zshenv"),
      .embedInCode("Resources/ShellIntegration/zsh/.zprofile"),
      .embedInCode("Resources/ShellIntegration/zsh/.zshrc"),
      .embedInCode("Resources/ShellIntegration/zsh/hooks.zsh"),
      .embedInCode("Resources/ShellIntegration/zsh/restore.zsh"),
      .embedInCode("Resources/ShellIntegration/zsh/save.zsh"),
      .embedInCode("Resources/ShellIntegration/bash/rc.bash"),
      .embedInCode("Resources/ShellIntegration/bash/hooks.bash"),
      .embedInCode("Resources/ShellIntegration/fish/hooks.fish"),
    ],
    swiftSettings: testHooks),
  // The AppKit/UIKit view of a session: Metal drawing, keyboard and mouse
  // input, selection, find and accessibility.
  .target(
    name: "TerminalUI", dependencies: ["TerminalHost", "TerminalEngine"], path: "Sources/TerminalUI",
    // The shader source is embedded in code; the app bundle carries a
    // precompiled Terminal.metallib.
    resources: [.embedInCode("Resources/Terminal.metal")],
    swiftSettings: testHooks),
  // Optional bundled monospace families and Nerd Font symbols (~7.4 MB).
  .target(
    name: "TerminalFonts", dependencies: ["TerminalUI"], path: "Sources/TerminalFonts",
    resources: [.copy("Resources/Fonts")]),
  // The helper every PTY child is started through.
  .executableTarget(name: "TerminalLauncher", path: "Sources/TerminalLauncher"),
]

let application: [Target] = [
  .executableTarget(
    name: "TerminalApp",
    dependencies: ["TerminalFonts", "TerminalUI", "TerminalHost", "TerminalEngine", "TerminalInterop", .product(name: "Sparkle", package: "Sparkle")],
    path: "Sources/Terminal",
    swiftSettings: [
      .define("TERMINAL_DIAGNOSTICS", .when(configuration: .debug)),
      .define("TERMINAL_DIAGNOSTICS", .when(traits: ["TestHooks"])),
    ] + testHooks,
    // Where the bundle keeps the frameworks it carries.
    linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
  // The developer tool, built here for its tests; `just` builds the one it runs.
  .executableTarget(
    name: "dev", path: "tools/Dev", exclude: ["KeyEcho.c", "Stamp.c"]),
  .executableTarget(
    name: "UpdatePreview", dependencies: [.product(name: "Sparkle", package: "Sparkle")],
    path: "tools/UpdatePreview",
    linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
  .testTarget(
    name: "DevTests", dependencies: ["dev"], path: "Tests/DevTests"),
  // Keeps the test process alive when AppKit stops its main run loop.
  .target(name: "MainRunLoop", path: "Tests/MainRunLoop"),
  .testTarget(
    name: "TerminalTests",
    dependencies: ["MainRunLoop", "TerminalApp", "TerminalFonts", "TerminalUI", "TerminalHost", "TerminalEngine", "TerminalInterop", "TerminalLauncher"],
    path: "Tests/TerminalTests", exclude: ["differential-fixtures.json"],
    swiftSettings: testHooks),
]

// Existing integration probes share the package's emulator instead of compiling
// its sources again in each just recipe. They remain separate processes.
let testPrograms = ["MetalUploadProbe.swift", "TerminfoProbe.swift", "pty.c", "Fuzz.swift", "EscTest.swift"]
let testTools: [Target] = [
  .executableTarget(name: "TerminfoProbe", dependencies: ["TerminalEngine", "TerminalInterop"],
    path: "Tests/Programs", exclude: testPrograms.filter { $0 != "TerminfoProbe.swift" },
    sources: ["TerminfoProbe.swift"]),
  .executableTarget(name: "PTYTests", dependencies: ["TerminalEngine", "TerminalInterop"],
    path: "Tests/Programs", exclude: testPrograms.filter { $0 != "pty.c" }, sources: ["pty.c"]),
  .executableTarget(name: "TUIStressDriver", path: "tools/tui_stress", exclude: ["README.md"],
    sources: ["Driver.swift"]),
  .executableTarget(name: "RenderingCapture", path: "tools/rendering_proof", exclude: ["Driver.swift", "README.md"],
    sources: ["Capture.swift"]),
  .executableTarget(name: "RenderingDriver", path: "tools/rendering_proof", exclude: ["Capture.swift", "README.md"],
    sources: ["Driver.swift"]),
  .executableTarget(
    name: "TerminalWasm",
    dependencies: ["TerminalEngine"],
    path: "Sources/TerminalWasm",
    linkerSettings: [
      .unsafeFlags([
        "-Xclang-linker", "-mexec-model=reactor",
        "-Xlinker", "--export=tw_alloc",
        "-Xlinker", "--export=tw_free",
        "-Xlinker", "--export=tw_output_ptr",
        "-Xlinker", "--export=tw_output_len",
        "-Xlinker", "--export=tw_create",
        "-Xlinker", "--export=tw_destroy",
        "-Xlinker", "--export=tw_hard_reset",
        "-Xlinker", "--export=tw_feed",
        "-Xlinker", "--export=tw_resize",
        "-Xlinker", "--export=tw_scroll",
        "-Xlinker", "--export=tw_follow_tail",
        "-Xlinker", "--export=tw_clear_display",
        "-Xlinker", "--export=tw_set_theme",
        "-Xlinker", "--export=tw_snapshot",
        "-Xlinker", "--export=tw_next_frame_delay",
        "-Xlinker", "--export=tw_image_rgba",
        "-Xlinker", "--export=tw_take_replies",
        "-Xlinker", "--export=tw_encode_key",
        "-Xlinker", "--export=tw_encode_paste",
        "-Xlinker", "--export=tw_encode_focus",
        "-Xlinker", "--export=tw_encode_mouse",
        "-Xlinker", "--export=tw_select_begin",
        "-Xlinker", "--export=tw_select_extend",
        "-Xlinker", "--export=tw_select_range",
        "-Xlinker", "--export=tw_select_commit",
        "-Xlinker", "--export=tw_select_clear",
        "-Xlinker", "--export=tw_select_copy",
        "-Xlinker", "--export=tw_search",
        "-Xlinker", "--export=tw_search_navigate",
        "-Xlinker", "--export=tw_search_position",
        "-Xlinker", "--export=tw_search_total",
        "-Xlinker", "--export=tw_search_clear",
        "-Xlinker", "--export=tw_take_events_json",
        "-Xlinker", "--export=tw_history_bytes",
      ], .when(platforms: [.wasi])),
    ]),
]

let package = Package(
  name: "Terminal",
  platforms: [.macOS(.v14), .iOS(.v17)],
  products: [
    // What another app embeds.
    .library(name: "TerminalUI", targets: ["TerminalUI"]),
    .library(name: "TerminalHost", targets: ["TerminalHost"]),
    // The emulator alone: bytes in, screen text and replies out.
    .library(name: "TerminalEngine", targets: ["TerminalEngine"]),
    // Optional bundled terminal fonts and Nerd Font symbols.
    .library(name: "TerminalFonts", targets: ["TerminalFonts"]),
    // The helper every session starts its child through; an embedding app
    // carries it in its bundle.
    .executable(name: "TerminalLauncher", targets: ["TerminalLauncher"]),
  ],
  traits: [
    .trait(name: "TestHooks", description: "Internal test instrumentation hooks for the terminal test suite."),
    .default(enabledTraits: []),
  ],
  dependencies: [
    // The updater. Pinned exactly: it installs software on the user's machine.
    .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
  ],
  targets: libraries + application + testTools,
  swiftLanguageModes: [.v6])
