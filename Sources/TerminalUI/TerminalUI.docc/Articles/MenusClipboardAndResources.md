# Menus, Clipboard Policy, and Resources

Wire up the Edit menu, find bar, OSC 52/5522 clipboard policy, and embedded or
bundled runtime resources on macOS.

## Edit Menu and Key Equivalents

``TerminalEditMenu/make()`` builds a standard macOS Edit menu wired to
``TerminalCanvasView`` responder actions (`copy(_:)`, `paste(_:)`,
`selectAll(_:)`, `find(_:)`, `findNext(_:)`, `findPrevious(_:)`, and
`cancelPaste(_:)`):

```swift
let edit = NSMenuItem()
edit.submenu = TerminalEditMenu.make()
NSApp.mainMenu?.addItem(edit)
```

Because a menu claims key equivalents even when an item is disabled,
``TerminalCanvasView/shouldHandleKeyEquivalent`` defaults to
``TerminalEditMenu/isTextOnlyKey(_:)``, forwarding `⌘Z`, `⇧⌘Z`, and `⌘X` to the
terminal program instead of the menu.

## Find Bar Framing

Attach a ``TerminalFindBar`` above the terminal view to handle Find actions. In
a flipped container (`isFlipped == true`), place the bar at `y: 0`:

```swift
let findBar = TerminalFindBar()
findBar.frame = NSRect(x: 0, y: 0, width: view.frame.width, height: TerminalFindBar.height)
findBar.autoresizingMask = [.width]
container.addSubview(findBar)
view.attach(findBar: findBar)
```

In a non-flipped container (`isFlipped == false`), place the bar at
`y: container.bounds.height - TerminalFindBar.height` with
`autoresizingMask = [.width, .minYMargin]`. Inspect find state through
``TerminalCanvasView/isFindVisible``, ``TerminalCanvasView/hasFindMatches``,
``TerminalCanvasView/canFindNext``, and
``TerminalCanvasView/canFindPrevious``, or dismiss programmatically with
``TerminalCanvasView/dismissFind()``.

## Clipboard Policy (OSC 52 and OSC 5522)

``ClipboardAccess`` governs program-initiated clipboard writes (OSC 52) and
reads (OSC 5522). Passing `clipboard: nil` disables Copy as well as OSC 52 and
OSC 5522.

- `ClipboardAccess(writingTo: .general)` allows OSC 52 writes without asking
  and presents an `NSAlert` sheet before OSC 5522 reads (`Deny`, `Allow Once`,
  or `Always Allow`).
- Set ``ClipboardAccess/allowsReads`` from saved user preferences at launch and
  handle ``ClipboardAccess/onAlwaysAllowReads`` to persist that choice.
- Supply custom handlers to filter writes, reads, or both:

```swift
let policy = ClipboardAccess(
  writingTo: .general,
  deciding: { text, decide in
    decide(text.utf8.count < 10_000)
  },
  decidingReads: { types, window, answer in
    answer(.deny)
  })
```

All write and read decision closures run on the main thread, one prompt at a
time (at most four pending). Explicit Copy from the Edit menu is user-initiated
and never prompts. Listing MIME types under OSC 5522 does not require approval,
and pastes under mode 5522 grant a one-time read password valid for 30 seconds.
The built-in read sheet dismisses when its session closes and silences that
session after Deny; custom `decidingReads` closures are asked per read.

## Shaders and Font Resources

Under SwiftPM, `TerminalUI` embeds its Metal shader source (`Terminal.metal`)
directly in code, so script-built `.app` bundles do not need to copy
`Terminal_TerminalUI.bundle`. Prebuilt `TerminalUI.xcframework` releases ship
a precompiled `Terminal.metallib` inside their `Resources/` directory to avoid
first-launch shader compilation.

If you opt into `TerminalFonts` in a script-built `.app` bundle, copy
`Terminal_TerminalFonts.bundle` into `Contents/Resources/` (or copy `Fonts/`
into `Contents/Resources/Fonts/` and set ``TerminalResources/bundle`` to
`.main`). When ``TerminalRendering`` fails to initialize, it throws
``TerminalRendering/RendererError`` (`.noDevice`, `.noShaders`, or `.noMemory`).

## Scoped clipboard grants and drops

Use ``ClipboardAccess/approveProgram`` to ask for permission by session, program
name and direction. Only return true for an explicit grant. False continues the
ordinary host policy. Replacing the callback clears existing grants.

On macOS a canvas negotiates OSC 72 copies for registered terminal programs.
It offers plain text and file URLs from local drops. It can start a native text
drag only during a mouse gesture. Other shells keep the usual paste behavior.
