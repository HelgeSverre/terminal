# Getting Started

Embed a Metal-rendered terminal view in an AppKit, UIKit, or SwiftUI app using
Swift Package Manager or prebuilt XCFrameworks.

## Overview

All four library targets compile in the Swift 6 language mode and target
macOS 14+ and iOS 17+. SwiftPM prunes the desktop app, developer tools, tests,
and Sparkle updater from consumer dependency graphs automatically.

## Choose Products

| Use case | Products |
| --- | --- |
| Tests, replay analyzers, or custom renderer | `TerminalEngine` |
| Local PTY or custom transport without UI | `TerminalHost` (re-exports `TerminalEngine`) |
| Embedded view in AppKit, UIKit, or SwiftUI (system Menlo) | `TerminalUI` + `TerminalHost` |
| Embedded view with bundled monospace fonts and Nerd Font icons | `TerminalUI` + `TerminalHost` + `TerminalFonts` |
| Separate child-process launcher helper inside a macOS bundle | Add `TerminalLauncher` |

## Add with Swift Package Manager

Pin a SemVer release tag (`from: "0.8.0"`) or a reviewed commit:

```swift
// Package.swift
dependencies: [
  .package(url: "https://github.com/HelgeSverre/terminal", from: "0.8.0"),
],
targets: [
  .executableTarget(
    name: "MyApp",
    dependencies: [
      .product(name: "TerminalUI", package: "terminal"),
      .product(name: "TerminalHost", package: "terminal"),
      // Optional: ~7.4 MB of bundled monospace fonts + Nerd Font symbols.
      // .product(name: "TerminalFonts", package: "terminal"),
    ]),
]
```

Each GitHub release also attaches `HelgeTerminal-SDK-<version>.xcframework.zip`,
containing module-stable universal macOS XCFrameworks (`TerminalEngine`,
`TerminalHost`, `TerminalUI`, and `TerminalFonts`) with precompiled
`Terminal.metallib`, `ShellIntegration/`, and `Fonts/` resources.

## AppKit Quickstart

Create one ``TerminalRendering`` instance for the application and one
`TerminalSession` per ``TerminalCanvasView``:

```swift
import AppKit
import TerminalHost
import TerminalUI

let rendering = try TerminalRendering()
let clipboard = ClipboardAccess(writingTo: .general)

let session = TerminalSession(
  launch: .loginShell(cwd: NSHomeDirectory()),
  startsAtFirstGrid: true)
let view = TerminalCanvasView(
  frame: .zero,
  session: session,
  rendering: rendering,
  clipboard: clipboard,
  configuration: TerminalViewConfiguration(fontSize: 13))

window.contentView = view
window.makeFirstResponder(view)

view.onTitle = { title in window.title = title }
session.onEnd = { _ in window.close() }
```

Passing `startsAtFirstGrid: true` delays spawning the child process until the
view reports its first layout size, avoiding an initial prompt wrapped to the
wrong width. Use ``TerminalCanvasView/contentSize(columns:rows:)`` to size a
window before displaying it.

> Important: Non-sandboxed macOS apps can launch local shells directly. A
> sandboxed app can display a terminal view over a custom `TerminalTransport`,
> but cannot usefully spawn login shells.

## SwiftUI Quickstart

``TerminalView`` wraps ``TerminalCanvasView`` on both macOS and iOS:

```swift
import SwiftUI
import TerminalHost
import TerminalUI

struct ContentView: View {
  let session: TerminalSession
  let rendering: TerminalRendering
  @State private var title = ""

  var body: some View {
    TerminalView(session: session, rendering: rendering)
      .onTerminalTitle { title = $0 }
      .navigationTitle(title)
  }
}
```

On macOS, ``TerminalView/init(session:rendering:configuration:)`` defaults to
``ClipboardAccess/general``. Pass `clipboard:` to supply a custom policy or
`clipboard: nil` to disable Copy and OSC 52. Cross-platform modifiers include
``TerminalView/onTerminalTitle(_:)``, ``TerminalView/onOpenLink(_:)``,
``TerminalView/onCommandEvent(_:)``, ``TerminalView/onOSCEvent(_:)``,
``TerminalView/observedOSCCodes(_:)``, and
``TerminalView/onTerminalResize(_:)``. macOS adds
``TerminalView/onContextMenu(_:)``, ``TerminalView/onActivated(_:)``,
``TerminalView/onFocused(_:)``, ``TerminalView/onHoverLink(_:)``,
``TerminalView/showsLinkTargetPreview(_:)``,
``TerminalView/shouldHandleKeyEquivalent(_:)``, and
``TerminalView/findBar(_:)``.

## iOS and UIKit

On iOS, ``TerminalCanvasView`` is a `UIView` implementing `UITextInput` and
initialized with `TerminalCanvasView(frame:session:rendering:configuration:)`
(without a `clipboard:` parameter). Because iOS cannot launch local child
processes, attach a `TerminalTransport` to the `TerminalSession`; `LaunchSpec`
fails with `.spawn(errno: ENOTSUP)`. Call `showFind()` and `hideFind()` for
inline search, or build custom controls over `session.search(_:options:completion:)`.

## See Also

- <doc:AppearanceAndLifecycle>
- <doc:MenusClipboardAndResources>
