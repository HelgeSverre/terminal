# Appearance and Lifecycle

Configure fonts, ligatures, colors, cursor style, session lifetime, view
detachment, hard resets, and offscreen snapshots.

## Overview

``TerminalViewConfiguration`` and `TerminalSessionConfiguration` both conform
to `Equatable` and `Sendable`. SwiftUI only calls
``TerminalCanvasView/apply(_:)`` when the configuration value changes.

## Fonts and Ligatures

Without `TerminalFonts` registered, ``TerminalCanvasView`` renders cleanly
with system Menlo (including bold and italic faces). To opt into the five
bundled monospace families (`Obel Mono`, `JetBrains Mono`, `Fira Code`, `Hack`,
and `IBM Plex Mono`) plus Symbols Nerd Font Mono, add the `TerminalFonts`
product and register it at launch:

```swift
import TerminalUI
import func TerminalFonts.register

register()
```

> Note: Because `TerminalUI` declares ``TerminalFonts``, importing both modules
> in the same file shadows the `TerminalFonts` module name. Use
> `import func TerminalFonts.register` there, or call `TerminalFonts.register()`
> from a file that imports only `TerminalFonts`.

Enable ``TerminalViewConfiguration/ligatures`` to join punctuation runs such
as `->`, `=>`, `!=`, `===`, and `|>` when the active font provides them (among
the bundled families, JetBrains Mono and Fira Code include ligatures).

## Color Schemes

Pass a `TerminalColorScheme` on `configuration.session.colors`. Built-in presets
include `TerminalColorScheme.standard` and `TerminalColorScheme.light`:

```swift
var configuration = TerminalViewConfiguration()
configuration.session.colors = TerminalColorScheme(
  foreground: 0x586e75,
  background: 0xfdf6e3,
  cursor: 0x268bd2,
  selectionBackground: 0xeee8d5,
  selectionForeground: 0x586e75)
view.apply(configuration)
```

The view sets its backing layer background (macOS) or view background (iOS) to
`configuration.session.colors.background` on initialization and on
``TerminalCanvasView/apply(_:)``, preventing an uncolored flash before the
first frame.

## Zoom and Live Configuration Updates

On macOS, ``TerminalCanvasView/increaseFont(_:)``,
``TerminalCanvasView/decreaseFont(_:)``, and
``TerminalCanvasView/resetFont(_:)`` adjust the live
``TerminalCanvasView/fontSize`` without mutating
`configuration.fontSize`. Color-only calls to ``TerminalCanvasView/apply(_:)``
preserve the active zoom level.

## Session Ownership, Detaching, and Resets

A `TerminalSession` serves one view at a time. Creating a second view for the
same session triggers a precondition failure unless the previous view has
released it first:

- Call ``TerminalCanvasView/detach()`` before replacing a view or tearing down
  a tab. `detach()` is idempotent and prevents delayed deallocation of an old
  view from detaching a newer view on the same session.
- Reparenting the same ``TerminalCanvasView`` into another `NSWindow` keeps the
  live session and refreshes visibility and rendering automatically.
- Attaching a new view to a live idle session requests a snapshot immediately.
- On macOS, ``TerminalCanvasView/resetTerminal(_:)`` triggers a hard terminal
  reset (`RIS`-equivalent), restoring modes, alternate screen, palette, margins,
  and Kitty keyboard flags while keeping the view and Metal surface attached.

## Offscreen Snapshots

Capture the current screen without Screen Recording permission using
``TerminalCanvasView/takeSnapshotImage()`` (`CGImage?`) or
``TerminalCanvasView/takeSnapshot()`` (`NSImage?` on macOS, `UIImage?` on iOS).
Both also offer `@MainActor` completion-handler overloads and leave
`layer.framebufferOnly = true`.

## Concurrency Contract

Perform renderer setup, view configuration, callback assignment, and session
lifecycle calls on `MainActor`. Commands posted to a session run serially on
its private owner queue, and UI callbacks fire on `MainActor`.
