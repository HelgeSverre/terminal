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

## Sizing scrollback

`TerminalSessionConfiguration(historyRows: 10_000, historyBytes: 128 * 1024 * 1024)`
allows 128 MiB. At 160 columns the base charge for 10,000 full rows is
102,720,000 bytes. Leave room for text and links. Check actual retention with
`session.historyUsage { print($0 as Any) }` or `terminal.historyUsage` on a
HeadlessTerminal. Both start with 50,000 rows and 64 MiB. The first cap reached
evicts the oldest rows. Rows clamp to 0...50,000 and bytes to 0...Int.max.
Zero for either disables history. Apply new limits using session configuration
or `terminal.setHistoryLimits(rows:bytes:)`. Increasing a limit cannot recover
evicted rows. Checkpoint I/O and images have independent limits. The app accepts
`--history-limit` and `--history-byte-limit` for reproducible runs.
