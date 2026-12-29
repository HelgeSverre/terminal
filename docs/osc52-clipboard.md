# OSC 52 clipboard policy

The terminal supports a deliberately narrow OSC 52 surface:

- `OSC 52 ; c ; <RFC 4648 base64> ST` is a request to write the macOS general
  pasteboard. Accepted decoded payloads are capped at 1 MiB, with at most four outstanding
  requests per session. Only valid UTF-8 is accepted for the text pasteboard.
- Writes are allowed without asking, in every pane. This is a personal
  terminal; an Allow / Deny sheet for every write was removed in 0.4.2.
  `ClipboardAccess` is the only object that writes `NSPasteboard`.
- Selection `c` is the only supported target. Primary, secondary, select, and
  cut-buffer targets are not aliased to the general pasteboard.
- `OSC 52 ; … ; ?` never reads the pasteboard. It returns the defined empty
  `OSC 52 ; c ; ST` reply without asking the host. Malformed, oversized, or
  unsupported writes are ignored.

Xterm defines OSC 52 data as RFC 4648 base64, including `?` as the read form,
and describes the selection target set in its [control-sequence reference](https://invisible-island.net/xterm/ctlseqs/ctlseqs.html#h2-Operating-System-Commands).
AppKit owns the write through [NSPasteboard](https://developer.apple.com/documentation/appkit/nspasteboard).

The core drains these requests independently of the replaceable render-snapshot
mailbox. Every request has a core-owned ID and a session UUID; resolution is
sent back to the owner queue, and a closed/stale session cannot write after a
late decision. The native owner handles one request at a time and accepts only
four total pending requests, so output floods neither block the PTY nor queue
unbounded payloads. Session close or PTY input EOF rejects a pending write's
late callback and advances another session's pending request.

Verification uses named private `NSPasteboard` fixtures only. It covers the
default allow, an injected deny, stale-session suppression, request bounds, malformed and oversized core
input, and a real PTY query/reply proving that OSC 52 reads receive the empty
denial response without consulting a pasteboard.

The parser recognizes selection `c` before streaming base64 payload chunks to a
decoder with four bytes of carry. Encoded input is capped at 1,398,104 bytes and
decoded output at 1 MiB, with fallible growth and canonical RFC 4648 padding.
Parser callbacks are individually bounded to 64 KiB even for larger caller
slices. Truncated, aborted and oversized requests never become host writes.
When the outstanding-request cap is full, decoding retains no output payload.

## Kitty clipboard protocol (OSC 5522)

OSC 5522 writes go through the same `ClipboardAccess` queue and
ordering as OSC 52 writes, carrying every MIME type the program sent; each
becomes its pasteboard type (`text/plain` is the string type, others go
through `UTType`). Unlike OSC 52, OSC 5522 can read. Listing the MIME types on
the clipboard is allowed without asking, as the protocol intends; reading data
uses the same single-prompt-at-a-time queue and four-request cap as writes,
unless the request carries the one-time password the terminal sent with a paste
event (mode 5522), which is scoped to the session, used up by one read and
expires after 30 seconds.

In the app, each queued data read is presented as a non-blocking bar over the
top of the requesting pane (`Deny`, `Allow Once`, or `Always Allow`) so other
split panes remain interactive; detached panes and standalone `TerminalUI`
hosts fall back to a cancellable window sheet. `Deny` refuses the request and
silences further unauthenticated read prompts for that session (mode 5522 paste
passwords still work). `Always Allow` is saved and satisfies waiting reads
immediately; later reads are not asked about until "Programs read the clipboard
without asking" is turned off in Settings → General (the
`allowsClipboardReads` key of the desktop configuration). Closing a session
dismisses its active prompt, refuses its queued reads, clears any pending paste
password, and advances to the next waiting session. Reads return at most
1 MiB in all.

OSC 5522 accepts up to 64 MiB in one assembly, including alias representations,
and 64 MiB in completed writes awaiting a decision. Up to 32 MIME types and
aliases share each transfer. A read skips representations exceeding the remaining
1 MiB allowance. Replies are encoded in 4096-byte chunks within the session
input budget. OSC 52 retains its separate 1 MiB limit.

Hosts can set `ClipboardAccess.approveProgram` to ask the user to authorize a
program for the current session and direction. The name is untrusted.
Only approve after explicit consent. Returning false keeps the host's normal
policy, including any unconditional write permission. A grant requires the same
name and password and expires on session cancellation. At most 32 grants are
kept per session. Replacing the callback clears grants. The password stays in
memory and is never passed to the prompt. Paste passwords still work once for 30 seconds.
