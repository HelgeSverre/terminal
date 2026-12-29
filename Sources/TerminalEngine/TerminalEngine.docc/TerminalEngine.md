# ``TerminalEngine``

Pure-Swift terminal emulator: escape-sequence parsing, screen and scrollback
reflow, Unicode width and grapheme clustering, bounded selection, incremental
search, and terminal protocol encoding with no window system or process
dependencies.

## Overview

Use ``HeadlessTerminal`` when you want terminal emulation on its own — for
tests, replay tools, remote-transport hosts, or custom renderers. Each
``HeadlessTerminal`` instance is used from one thread or actor at a time.

```swift
import TerminalEngine

let terminal = HeadlessTerminal(columns: 80, rows: 24)!
terminal.feed("\u{1b}[1mhello\u{1b}[0m\r\n")
let replies = terminal.takeReplies()
if let screen = terminal.screen() {
  print(screen.text, screen.cursorRow, screen.cursorColumn)
}
```

## Topics

### Guides

- <doc:HeadlessEmulation>

### Headless Emulation

- ``HeadlessTerminal``
- ``TerminalHistoryUsage``

### Configuration & Appearance

- ``TerminalColorScheme``
- ``TerminalIdentity``

### Keyboard Input

- ``TerminalKey``
- ``TerminalKeyModifiers``

### Search

- ``TerminalSearchOptions``

### Shell Integration, OSC & Notifications

- ``TerminalCommandEvent``
- ``TerminalCommandRecord``
- ``TerminalOSCEvent``
- ``TerminalNotificationRequest``
- ``TerminalDownload``
