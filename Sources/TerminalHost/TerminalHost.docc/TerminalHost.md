# ``TerminalHost``

Live terminal session management over local PTY child processes or custom
byte transports, including lifecycle hooks, shell integration resources,
history search, command navigation, and bounded file downloads.

## Overview

``TerminalSession`` owns a single terminal emulator on a private serial queue
and exposes `@MainActor`-isolated callbacks for snapshots, lifecycle events, and
protocol hooks (while ``TerminalSession/onOutput`` and ``TerminalSession/onInput``
are lock-protected `@Sendable` stream taps delivered off `MainActor`).
On macOS, launch a local child process with ``LaunchSpec``. On macOS or iOS,
connect a session to an SSH channel, serial port, or recording via
``TerminalTransport`` and ``TerminalConnection``.

`TerminalHost` re-exports `TerminalEngine`, bringing ``TerminalColorScheme``,
``TerminalIdentity``, ``TerminalKey``, ``TerminalKeyModifiers``,
``TerminalSearchOptions``, ``TerminalCommandEvent``, ``TerminalOSCEvent``, and
``TerminalNotificationRequest`` into scope automatically.

```swift
import TerminalHost

let session = TerminalSession(
  launch: .loginShell(cwd: NSHomeDirectory()),
  startsAtFirstGrid: true)
session.onCommandEvent = { event in
  // React to shell-reported OSC 133 prompt and command transitions.
}
session.onEnd = { end in
  print("Exited cleanly:", end.exitedCleanly)
}
```

## Topics

### Guides

- <doc:CustomTransports>
- <doc:SessionHooksAndShellIntegration>

### Sessions & Configuration

- ``TerminalSession``
- ``TerminalSessionConfiguration``

### Process Launching & Shell Integration

- ``LaunchSpec``
- ``SessionEnd``
- ``SessionLaunchFailure``
- ``TerminalShellIntegration``

### Custom Transports

- ``TerminalTransport``
- ``TerminalConnection``

### History Search & Downloads

- ``HistorySearchOutcome``
- ``HistorySearchPosition``
- ``TerminalDownloadRequest``
