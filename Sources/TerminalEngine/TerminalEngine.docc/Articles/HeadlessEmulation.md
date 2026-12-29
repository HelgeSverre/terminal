# Headless Emulation

Parse terminal byte streams, inspect screen cells and scrollback, encode
keyboard input, and drive selection, search, and event queues without AppKit,
UIKit, Metal, or PTY processes.

## Overview

``HeadlessTerminal`` owns one emulator instance with no platform UI or process
dependencies. Confine each instance to a single thread or actor at a time.

```swift
import TerminalEngine

let terminal = HeadlessTerminal(columns: 80, rows: 24)!
terminal.setColors(.standard)
terminal.feed("\u{1b}[1;32mready\u{1b}[0m\r\n")

let replies = terminal.takeReplies()
// Write `replies` back to your transport when non-empty.

if let screen = terminal.screen() {
  print(screen.text)
  print("cursor:", screen.cursorRow, screen.cursorColumn)
}
```

## Reading Screens and History

``HeadlessTerminal/screen(scrolledBack:)`` returns `nil` while a program holds
the display back (for example, inside synchronized output). Pass a positive
`scrolledBack` row offset to read scrollback history without changing the live
viewport. Each ``HeadlessTerminal/Screen`` includes:

- `rows` and `text`: strings trimmed of trailing spaces.
- `cells`: per-cell text, continuation flag for wide characters, resolved
  `0xRRGGBB` foreground and background colors, text attributes, and hyperlinks.
- `images`: decoded inline or protocol image placements; call
  ``HeadlessTerminal/pixels(of:)`` to fetch raw pixels.
- `cursorRow`, `cursorColumn`, `title`, `isAlternateScreen`,
  `workingDirectory`, and `historyRows`.

Call ``HeadlessTerminal/resize(columns:rows:)`` to resize and reflow history,
and ``HeadlessTerminal/setCellSize(width:height:)`` when programs query pixel
dimensions.

## Keyboard Input and Protocol Configuration

``HeadlessTerminal/encode(_:modifiers:)`` encodes a ``TerminalKey`` and
``TerminalKeyModifiers`` set according to the terminal's active input modes
(application cursor keys, Kitty keyboard protocol, and modifiers).

Configure emulation defaults with:

- ``HeadlessTerminal/setColors(_:)`` for OSC 4, OSC 10, and OSC 11 color queries.
- ``HeadlessTerminal/setGraphemeClustering(_:)`` for initial mode 2027 state.
- ``HeadlessTerminal/setRectangleChecksums(_:)`` to enable DECRQCRA screen
  checksum queries (off by default; used by conformance suites).

## Selection and Incremental Search

Selection and search operate in bounded steps so large scrollback buffers never
stall the host:

- Capture opaque ``HeadlessTerminal/SelectionPoint`` values from
  ``HeadlessTerminal/Screen/selectionPoint(row:column:)``, call
  ``HeadlessTerminal/select(from:to:rectangular:)``, advance with
  ``HeadlessTerminal/advanceSelection()``, validate/copy via
  ``HeadlessTerminal/copySelection(_:)``, and reset with
  ``HeadlessTerminal/clearSelection()``.
- Call ``HeadlessTerminal/beginSearch(_:options:)`` with
  ``TerminalSearchOptions``, loop ``HeadlessTerminal/advanceSearch()`` while
  pending, step matches with ``HeadlessTerminal/navigateSearch(older:)``, and
  read the updated viewport with ``HeadlessTerminal/currentScreen()``. Finish
  with ``HeadlessTerminal/cancelSearch()`` or ``HeadlessTerminal/clearSearch()``.

## Draining Events and Downloads

Drain bounded queues after feeding bytes:

- ``HeadlessTerminal/takeCommandEvents()`` returns OSC 133
  ``TerminalCommandEvent`` values.
- Call ``HeadlessTerminal/observeOSC(codes:)`` to opt into custom numeric OSC
  codes (clipboard codes `52` and `5522` are excluded) and drain them with
  ``HeadlessTerminal/takeOSCEvents()``.
- ``HeadlessTerminal/takeDownloads()`` transfers completed OSC 1337
  ``TerminalDownload`` values (`suggestedFilename` and `data`).
## Painting changed rows

```swift
let terminal = HeadlessTerminal(columns: 160, rows: 48)!
var painted = terminal.renderFrame()
terminal.feed("hello")
if let next = terminal.renderFrame(since: painted) {
    for row in next.changedRows { print(row, next.rows[row]) }
    painted = next
}
```

Keep the last painted screen. Passing nil requests a full frame. During synchronized
output a nil result leaves the old frame valid. Screens own immutable rows and
can skip intermediate updates. Composite cursor, search, selection and images
each time, even when changedRows is empty. Load image pixels on the terminal's
queue while the image generation is live. Cache by ID and generation per terminal.
