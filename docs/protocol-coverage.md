# Terminal protocol coverage

Reconciled against source and tests on 2026-12-29. Named tests live under
`Tests/TerminalTests`.

## Graphics

| Feature | Implementation and tests | Limits |
| --- | --- | --- |
| Kitty RGB, RGBA, PNG, indexed `f=8/16`; zlib; chunks | `KittyGraphicsStore.consume`; `TerminalGraphicsOracleTests`, `GraphicsGapTests` (`indexedSamplesFollowPaletteAndDefaultColors`, `indexedAnimationFramesPlayAndRebakeOnPaletteUpdate`, `indexedComposeOverwritePreservesPaletteAndAlphaBlendBakesRGBA`, `indexedDeleteRootPromotesIndexedFrameAndAccountsBytes`), `GraphicsRenderedGapTests.kittyIndexedAnimatedFramesAdvanceAndFollowPalettePixels` | Indexed samples follow palette/default-color changes across root and animation frames, composition (`a=c`), playback (`a=a`), and frame deletion (`a=d,d=f/F`). Limits: 16 MiB per decoded image, 64 MiB live store, 64 images, 256 placements, 4096 px per side |
| File, temporary-file, shared-memory transport; image numbers | `KittyTransport`; `KittyGraphicsExtensionTests`, `GraphicsGapTests` (shared-memory offset/unlink, blocked-reader cancellation and timeout) | Host transport runs asynchronously with bounded timeout and cancellation; the C/headless path uses synchronous reads |
| Placement, crop, offset, layering, cursor movement | `layout`, `visible`, `applyReflow`, `scrollRectangle`; `GraphicsGapTests` (ordinary, relative, and placeholder reflow, clipping, line feed, deferred-wrap scroll), `GraphicsRenderedGapTests` (`cropAlphaZOrderRelativeAndPlaceholderPixels`, `kittyCropAlphaOverCellBackgroundAndZOrderRelativeToText`) | Live third-party client testing has covered `kitten icat` and Neovim/Snacks (direct path) |
| Unicode placeholders | `KittyPlaceholder`, `placeholderSlice`; `KittyGraphicsExtensionTests`, `GraphicsRenderedGapTests.cropAlphaZOrderRelativeAndPlaceholderPixels`; tested with Neovim/Snacks directly and through tmux | Unpatched upstream Snacks needs `SNACKS_KITTY=true`; with the repository's pinned detection patch no override is needed (direct path verified; tmux/SSH variants not re-tested) |
| Relative placements | `origin`, `pruneOrphans`; `KittyGraphicsExtensionTests` (ordinary and virtual parents, movement, scrollback, screen changes, deletion, cycles, depth) | Maximum depth 8; virtual parents cache at most 256 extrema pairs (512 row IDs plus a tail) and rebuild on eviction, reflow, or prototype changes |
| Animation frames and playback | `addFrame`, `control`, `playback`; `KittyGraphicsExtensionTests`, `GraphicsRenderedGapTests.kittyAnimatedFramesAdvanceAndCompositeOnClockTick` | Up to 1,000 frames within the shared 64 MiB store budget |
| Image and placement deletion | `delete`, `deleteFrame`; `KittyGraphicsExtensionTests`, `TerminalGraphicsOracleTests` | Positional deletion leaves virtual prototypes intact; manipulate their placeholder text instead |
| Queries and quiet replies | `consume`, `featureReply`, `outcome`; `KittyGraphicsExtensionTests` | Advertises implemented formats and actions only |
| SIXEL | `SixelDecoder`, DCS parser; `TerminalImageTests`, `GraphicsGapTests.sixelBackgroundAspectPaletteAndDisplayModes`, `GraphicsRenderedGapTests.sixelPaletteAspectBackgroundAndTransparentHolesPixels` | Handles `P2=0/2` color-register-0 backgrounds, `P2=1` transparent holes, aspect scaling, shared/private palette registers (mode 1070, shared by default), DECSDM 80, and mode 8452. `XTSMGRAPHICS` is not implemented; see [SIXEL conformance research](sixel-conformance-research.md) |
| iTerm2 inline images | `InlineImageDecoder`, `showInlineImage`; `TerminalImageTests`, `GraphicsGapTests` (multipart atomicity/cancellation, clock-driven GIF frames, `ReportCellSize`, capability replies), `GraphicsRenderedGapTests.cropAlphaZOrderRelativeAndPlaceholderPixels` | Animations over 16 MiB decoded or 1,000 frames, or files with mismatched frame sizes, display their first frame. Files without `inline=1` are offered as bounded downloads (explicit Save required; at most 4 files / 32 MiB) |
| Image lifetime and Metal rendering | `KittyGraphicsStore.show`, immutable image generations, session `ImageKey` cache, `TerminalRendering`; `GraphicsRenderedGapTests` (crop, alpha over SGR backgrounds, all z-order bands, relative/placeholder, SIXEL, Kitty and indexed animations, and end-to-end `TerminalSession` `imageCache` populate/refresh/evict pixels in `sessionImageCachePopulatesRefreshesAndEvictsThroughMetal`) | Shared-heap Metal suites run locally (`just glyph-rendering-tests`) and are skipped on hosted Apple Paravirtual CI |

## Input and other terminal protocols

| Feature | Implementation and tests | Limits |
| --- | --- | --- |
| Kitty keyboard | All five flags, set/query/push/pop, independent main/alternate stacks; `TerminalInputEncoderTests`, `EmulatorTests` | — |
| xterm modifyOtherKeys | Levels 1/2, dispatch/query/reset, keyboard-protocol precedence; `TerminalInputCompatibilityTests` | — |
| Mouse, focus, paste | X10, 1000/1002/1003, UTF-8 1005, SGR 1006, urxvt 1015, pixel-SGR 1016; focus 1004, paste 2004; `TerminalMouseEncoder`, `TerminalInputCompatibilityTests`, `TerminalInputEncoderTests` | Highlight mouse tracking (mode 1001) is unsupported |
| Synchronized output (mode 2026) | `TerminalSchedulerOracleTests.synchronizedOutputUsesABIClockDeadline` and session scheduling | Holds publication up to a bounded deadline so stalled programs cannot freeze the display |
| OSC 8 hyperlinks | URI and bounded `id` storage; cell payload, headless screen, reflow, and activation proofs preserve anchor identity; `TerminalHyperlinkIdentityTests`, `VisibleLinkProjectionTests` | Unrecognized parameters are ignored; links open only HTTP, HTTPS, and mailto URLs |
| OSC 52 clipboard | Strict bounded streaming decoder; `OSC52ProtocolTests`, `ClipboardAccessTests` | Selection `c` writes only (1 MiB cap, allowed without prompting); reads deliberately return empty. See [clipboard policy](osc52-clipboard.md) |
| Kitty clipboard (OSC 5522, mode 5522) | Chunked writes of any MIME type with aliases through `ClipboardAccess` (64 MiB total, `EFBIG` beyond it, `DONE`/`EPERM` replies; MIME types with no macOS pasteboard type are dropped). Listing MIME types (`.`) needs no prompt; data reads are queued one at a time (at most 4 pending) and presented in a non-blocking bar on the requesting pane (`Deny`, `Allow Once`, `Always Allow`), with `Deny` silencing that session's later prompts and session close dismissing active/queued reads. Mode 5522 paste events grant a one-time read password valid for 30 s. `loc=primary` answers `ENOSYS`. `KittyClipboardTests` | 64 MiB write budget including aliases, 1 MiB read budget. Optional per-session `approveProgram` grants separate read and write access. |
| OSC 133 shell markers | A/B/C/D state, command exit metadata, prompt clearing; `TerminalPromptClearOracleTests`, `ShellIntegrationTests`; bundled zsh, Bash, and fish hooks | Retains up to 512 command boundaries; Bash login shells need explicit sourcing or a non-login profile (see [shell integration](shell-integration.md)) |
| Discovery, status, colors, titles | Host-supplied XTVERSION, bounded XTGETTCAP/DECRQSS, DECDSR reports for absent hardware, DECID, OSC 10/11/12 and attribute colors, color-scheme 996/2031, geometry queries, title stacks; `TerminalProtocolDiscoveryTests` | Child window movement/resizing and title readback (`CSI 20/21 t`) are intentionally disabled |
| Font glyph coverage (OSC 7771, APC 25a1) | Answers mintty `OSC 7771 ; ? ; cp;… ST` positionally and Glyph Protocol `s` / `q ; cp=HEX` queries from configured font, bundled symbols, and CoreText fallback (character-map lookup, LastResort treated as uncovered). Refuses `r` (`out_of_namespace` / `unsupported_format`) and handles `c` clearing the empty glossary; `GlyphCoverageTests` | Read-only coverage queries (no glyph registration); up to 256 code points per OSC 7771 query; unanswered without a view (`HeadlessTerminal`) |
| In-band resize (mode 2048) | `CSI ? 2048 h` reports `CSI 48 ; rows ; columns ; height ; width t` immediately and after each PTY resize (`TIOCSWINSZ`), surviving session handoff; `TerminalProtocolDiscoveryTests.inBandResizeReportsTheSize`, `SessionTests.inBandResizeReportsFollowThePTYSize` | Pixel dimensions report the text area, matching XTWINOPS 14 |
| Desktop notifications (OSC 9, OSC 777, OSC 99) | iTerm2 `OSC 9 ; text` (ignoring ConEmu numeric `9;…` forms), urxvt `OSC 777 ; notify ; title ; body`, and Kitty OSC 99 (chunks `d`, replacement `i`, `p=close`, `e=1`, `a=focus,report`, `o=always,unfocused,invisible`, `u=0,1,2`, `p=?`). Delivered via Notification Center; clicking focuses the pane and sends `a=report` when requested; `ProgramNotificationTests`, `SessionTests.aProgramsNotificationReachesTheHost` | Up to four buttons, silent or default sound, expiry up to a day, `p=alive` and `untracked` close reports. Bounded icon bytes for opt-in hosts only. Configurable in Settings → Appearance (Off, background panes only, or every pane) |
| Mouse pointer shapes (OSC 22) | Kitty pointer shapes: set (`=` or none), push (`>`, stack depth 16), pop (`<`), and `?__current__`, `?__default__`, `?__grabbed__`, `?names` queries; separate main/alternate stacks; `PointerShapeTests` | Supports CSS names with public macOS cursors (17 on macOS 14, plus zooms and diagonal resizes on macOS 15; `wait`, `progress`, `help`, `cell`, and `move` have none). Unanswered without a view (`HeadlessTerminal`) |
| Text sizing (OSC 66) | Width (`w=1`–`7`), scale (`s=2`–`7`), fractional sizing (`n=`/`d=`), alignment (`v=`/`h=`), and partial blocks (`x`, `y`, `c`, `r`). Blocks wrap, scroll, rewrap in bands on resize, join trailing combining characters, and survive session handoff and crash recovery; copy, search, accessibility, links, underline/strikethrough/overline, and cursor cover the whole block; `TextSizingTests`, `PresentationMetalTests` (`scaledTextIsDrawnAcrossItsRows`, `scaledTextIsHighlightedWholeAndShrinksToFit`, `partialScaledBlocksMatchCompleteRender`). Demo: [text-sizing-demo.sh](examples/text-sizing-demo.sh) | Rows mixing ordinary text beside a tall block's later rows, or blocks wider than the screen, keep their columns and hide overflow whole blocks until widened (selection and find still include hidden blocks) |
| VT cursor, erase, rectangles, saved state | `TerminalVTSemanticsTests`, `EmulatorTests`, [esctest baseline](conformance.md). DECRQCRA is off by default and enabled only by the host (`HeadlessTerminal.setRectangleChecksums`) | 461 of 526 non-deviation esctest2 cases pass; the 65 remaining failures are dispositioned in [conformance](conformance.md) |
| Underline, blink, fractional presentation | `UnderlineGeometry`, `TerminalBlinkPresentation`, viewport geometry; `PresentationTests`, `PresentationMetalTests` | Shared-heap Metal pixel tests run locally (`just glyph-rendering-tests`) and are skipped on hosted Apple Paravirtual CI |
| String framing | APC/OSC/DCS cancellation, termination, and bounded discard paths; graphics partition and `OSC52ProtocolTests` | Raw 8-bit C1 controls are excluded by design (`docs/spec.md`) |

Primary specifications: [Kitty graphics](https://sw.kovidgoyal.net/kitty/graphics-protocol/),
[Kitty keyboard](https://sw.kovidgoyal.net/kitty/keyboard-protocol/),
[DEC SIXEL](https://vt100.net/docs/vt3xx-gp/chapter14.html),
[iTerm2 images](https://iterm2.com/documentation-images.html), and
[xterm control sequences](https://invisible-island.net/xterm/ctlseqs/ctlseqs.html).

## Real-client notes and earlier audit history

The [2026-11-17 real-client report](../reports/kitty-real-world-2026-11-17/README.md)
records a frozen-app run with `kitten icat` (PNG, GIF, 128 KiB unpadded-base64
chunks) and Neovim/Snacks Unicode placeholders. Known caveats from that run:
unpatched Snacks needs `SNACKS_KITTY=true` (fixed on the direct path by our
pinned fixture patch; tmux/SSH untested), and interactive `icat --hold` under
default tmux ignored exit keys even though the image rendered.

Earlier gap inventories and baseline audit records (G1–G8 fixes and the
pre-cleanup `3ad91fe` → `95c8aba` review) live in
[docs/archive/](archive/README.md).

### Kitty file transfer (OSC 5113)

One explicitly selected regular file per transfer in either direction.
The session handles status, progress, cancel and finish. See the
[embedding guide](embedding.md#moving-one-file-over-the-terminal) for limits.

### Kitty drag and drop (OSC 72)

An attached macOS canvas answers queries and routes registration, movement,
leave, copy acceptance, drops and indexed reads per pane. Incoming content is
limited to 1 MiB of plain text and file URL lists. A registered client receives
no fallback paste. A local left-button drag lets a client offer pre-sent plain
text up to 64 MiB. The view never opens a client-supplied file URL. Remote
file traversal, thumbnails, delayed providers, move and delete are unsupported.
