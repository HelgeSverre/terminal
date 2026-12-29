# Session Hooks and Shell Integration

Observe command boundaries, custom OSC payloads, raw byte streams, working
directory updates, notifications, and file downloads on a ``TerminalSession``.

## Shell Integration Resources

``TerminalHost`` ships shell integration hooks for zsh, Bash, and fish under
``TerminalShellIntegration/directory``. Under SwiftPM, the nine hook scripts
are embedded directly in code and materialized atomically on demand into a
content-hashed directory under the system temporary directory, so script-built
`.app` bundles do not need to copy a resource bundle. Manually linked
XCFramework builds read `ShellIntegration/` from
`TerminalHost.framework/Resources/`.

When launching a child process, ``LaunchSpec`` searches for hooks in this order:

1. ``LaunchSpec/shellIntegrationDirectory`` when explicitly set.
2. `../Resources/ShellIntegration` relative to ``LaunchSpec/launcher``.
3. ``TerminalShellIntegration/directory``.

Shell hooks report working directory changes (OSC 7) as well as prompt and
command boundaries (OSC 133). Bash login shells keep native login semantics
because Bash offers no post-login hook for `--rcfile`; nonlogin Bash,
interactive zsh, and fish load hooks automatically.

## Command Boundaries (OSC 133)

Assign the `@MainActor`-isolated ``TerminalSession/onCommandEvent`` property to
receive push updates for
`.promptStarted`, `.promptInputReady`, `.commandStarted`, and
`.commandFinished`. Use ``TerminalSession/navigateCommand(older:)`` to jump
between retained boundaries and ``TerminalSession/commandHistory(_:)`` to fetch
up to 512 retained records.

## Custom OSC Observation

Opt into specific numeric OSC codes with
``TerminalSession/setObservedOSCCodes(_:)`` and handle them on
``TerminalSession/onOSCEvent`` (assigned and delivered on `MainActor`). Payloads
are capped at 8 KiB and queued events
at 256 per batch, supporting unrecognized codes and ConEmu `OSC 9;4` progress
updates even when desktop notifications are disabled. Clipboard codes `52` and
`5522` are always excluded so built-in clipboard policy cannot be bypassed.

## Raw Stream Taps

For logging, recording, or diagnostics, ``TerminalSession/onOutput`` and
``TerminalSession/onInput`` are lock-protected nonisolated `@Sendable` taps that
deliver `(Data, UInt64)` chunks with monotonic
uptime timestamps (nanoseconds) off `MainActor`. ``TerminalSession/onInput`` is
`nil` by default so keystrokes are never passively captured unless a host opts
in.

## Sizing, Lifecycle, and Shutdown

- Pass `initialColumns:` and `initialRows:` to ``TerminalSession`` initializers
  (both in `1...4096`, at most `1_048_576` cells total) to start headless
  sessions immediately at a known size without waiting for layout.
- Call ``TerminalSession/resize(columns:rows:cellWidth:cellHeight:)`` to resize
  programmatically (`cellWidth` defaults to `8`, `cellHeight` to `16`; out-of-range
  values are ignored), and observe committed grid changes on
  ``TerminalSession/onResize``.
- ``TerminalSession/onWorkingDirectory`` fires when OSC 7 changes to a new local
  file `URL?`.
- ``TerminalSession/onNotification`` receives OSC 9, 777, and 99 requests once
  ``TerminalSession/setNotificationsAvailable(_:actions:icons:)`` enables them.
  Enable actions only when the host can answer alive queries, expire requests
  and report activation to the same live session. Icon data is optional.
- ``TerminalSession/onDownload`` receives completed OSC 1337 file offers as
  ``TerminalDownloadRequest`` instances; call
  ``TerminalDownloadRequest/takeData(_:)`` only after the user picks a
  destination, or ``TerminalDownloadRequest/dismiss()`` to drop the offer.
- Set ``TerminalSession/onFileTransfer`` to offer one regular file over OSC 5113.
  Present a fresh picker and answer with the user-selected URL or nil for denial.
  Save requests require an unused destination. Open requests share the basename
  and contents of the selected file. Use ``TerminalSession/onFileProgress`` for
  byte counts and ``TerminalSession/cancelFileTransfer()`` to stop.
- Call ``TerminalSession/close()`` to terminate a session explicitly, and use
  ``TerminalSession/whenNoChildrenRemain(_:)`` or
  ``TerminalSession/waitForChildrenToExit()`` during app shutdown.
