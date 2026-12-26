# Custom Transports

Connect a ``TerminalSession`` to an SSH channel, serial console, multiplexer
bridge, or recording player without spawning a local child process.

## Overview

Implement ``TerminalTransport`` and pass it to
``TerminalSession/init(transport:startsAtFirstGrid:initialColumns:initialRows:)``.
On iOS, transports are the only way to run a live session because launching
local processes is unsupported.

```swift
import Foundation
import TerminalHost

final class Channel: TerminalTransport {
  var connection: TerminalConnection?

  func start(_ connection: TerminalConnection, columns: Int, rows: Int) {
    self.connection = connection
    // Open the remote channel at (columns, rows).
  }

  func send(_ bytes: Data) {
    // Write keystrokes, pastes, and terminal replies to the far end.
  }

  func resize(columns: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) {
    // Forward window size changes to the remote peer.
  }

  func close() {
    connection = nil
  }
}

let session = TerminalSession(transport: Channel(), startsAtFirstGrid: true)
```

`resize(columns:rows:pixelWidth:pixelHeight:)` and `close()` have default no-op
implementations when a transport does not need them.

## Threading and Ordering

- Every ``TerminalTransport`` method runs on one private serial queue, never on
  the main thread, and never concurrently.
- ``TerminalConnection`` is thread-safe: call
  ``TerminalConnection/receive(_:)`` and ``TerminalConnection/end(error:)`` from
  any thread.
- Bytes passed to ``TerminalConnection/receive(_:)`` are rendered in FIFO order.
  Everything received before ``TerminalConnection/end(error:)`` is processed
  before ``TerminalSession/onEnd`` fires.
- ``TerminalTransport/close()`` runs once after
  ``TerminalTransport/start(_:columns:rows:)`` when the session closes, is
  released, or finishes.

## Flow Control and Resizing

``TerminalConnection/receive(_:)`` returns immediately and queues bytes until
the terminal consumes them. For fast sources such as local file playback, poll
``TerminalConnection/bufferedByteCount`` and pause while it stays large so
memory remains bounded.

Transports can also ask the host to resize the grid by calling
``TerminalConnection/requestResize(columns:rows:)``. The session delivers those
hints on `MainActor` through ``TerminalSession/onTransportResizeRequest``.
Values outside `1...4096`, grids exceeding `1_048_576` cells, and requests made
after the connection ends are ignored.

## Ending a Session

Call `connection.end()` to finish cleanly (``SessionEnd/exitedCleanly`` is
`true`, ``SessionEnd/transportError`` is `nil`), or `connection.end(error:)`
for an unclean disconnect (``SessionEnd/exitedCleanly`` is `false` and the
error is reported in ``SessionEnd/transportError``). ``SessionEnd/exitCode``
and ``TerminalSession/processIdentifier`` remain `nil` for transport-backed
sessions.
