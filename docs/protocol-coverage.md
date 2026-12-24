# Terminal protocol coverage

Current source coverage was reconciled on 2026-11-17. This updates the earlier
audit starting at `3ad91fe`; its dated validation record below remains
historical. Tests named in the current tables are regressions under
`Tests/TerminalTests`; [gap implementation status](archive/gap-implementation-status.md)
records the revisions the full gate passed at. Kitty graphics, SIXEL and iTerm2 images do not
claim complete conformance. See the [gap inventory](archive/gap-inventory.md),
[implementation plan](archive/gap-implementation-plan.md) and [qualification matrix](qualification.md).

## Graphics

| Feature | Implementation and evidence | Limits or remaining work |
| --- | --- | --- |
| Kitty RGB, RGBA, PNG, indexed `f=8/16`; zlib; chunks | `KittyGraphicsStore.consume`, bounded transport/decode; `TerminalGraphicsOracleTests`, `GraphicsGapTests` (`indexedSamplesFollowPaletteAndDefaultColors`, `indexedAnimationFramesPlayAndRebakeOnPaletteUpdate`, `indexedComposeOverwritePreservesPaletteAndAlphaBlendBakesRGBA`, `indexedDeleteRootPromotesIndexedFrameAndAccountsBytes`) and `GraphicsRenderedGapTests.kittyIndexedAnimatedFramesAdvanceAndFollowPalettePixels` | Indexed samples follow palette/default-color changes across root and animation frames, composition (`a=c`), playback (`a=a`), and frame deletion (`a=d,d=f/F`). 16 MiB per decoded image, 64 MiB live store, 64 images, 256 placements, 4096 pixels per side |
| File, temporary-file, shared-memory transport; image numbers | `KittyTransport`, extension transport/number tests; `GraphicsGapTests` covers shared-memory offset/unlink, blocked-reader cancellation and timeout | Host transport yields asynchronously with bounded completion/cancellation; the C/headless path retains synchronous transport. Broader filesystem/PTY integration remains separate |
| Placement, crop, offset, layering, cursor movement | `layout`, `visible`, `applyReflow`, `scrollRectangle`; graphics gap tests cover ordinary/relative/placeholder reflow, clipping, line feed and deferred-wrap scroll | Mapping and wide-cell anchor regressions exist; broader live-client and session-to-Metal conformance remains unqualified |
| Unicode placeholders | `KittyPlaceholder`, `placeholderSlice`; extension tests verify slices, color IDs and unmarked continuation; real Neovim/Snacks images and splits checked directly and through tmux | Unpatched upstream Snacks needs `SNACKS_KITTY=true`; with the repository's pinned detection patch no override is needed (direct path verified, tmux/SSH not). No exhaustive Metal pixel oracle |
| Relative placements | `origin`, `pruneOrphans`; extension tests cover ordinary and virtual parents, movement, scrollback, screen changes, deletion, cycles and depth | Maximum depth 8; virtual parents cache at most 256 extrema pairs (512 row IDs plus a tail), scan appended history and the live grid, and rebuild on eviction/reflow/prototype changes |
| Animation frames and playback | `addFrame`, `control`, `playback`; extension tests cover frames, composition, loops, loading, gap edits and frame deletion | Up to 1000 frames within shared storage budget; broader UI scheduling coverage remains separate |
| Image/placement deletion | `delete`, `deleteFrame`; extension selectors, resolved relative origins, root promotion, resource accounting and oracle cross-screen/cache tests | Positional deletion leaves virtual prototypes intact; manipulate their placeholder text instead |
| Queries and quiet replies | `consume`, `featureReply`, `outcome`; action-specific non-default keys, ignored payload and pending-upload preservation tests | Advertises implemented formats/actions only, not full protocol conformance |
| SIXEL | `SixelDecoder`, DCS parser; `TerminalImageTests`, `GraphicsGapTests.sixelBackgroundAspectPaletteAndDisplayModes`, `GraphicsRenderedGapTests.sixelPaletteAspectBackgroundAndTransparentHolesPixels` | Bounded decode handles P2=0/2 color-register-0 backgrounds, P2=1 transparent holes, aspect scaling, shared/private palette registers (mode 1070, shared by default), DECSDM 80 and mode 8452. See [SIXEL conformance research](sixel-conformance-research.md); wider client/pixel compatibility still needs qualification |
| iTerm2 inline images | `InlineImageDecoder`, `showInlineImage`; original sizing tests plus graphics gap multipart atomicity/cancellation, clock-driven GIF frames, ReportCellSize and capability replies; `GraphicsRenderedGapTests` | Bounded inline and multipart display; an animation over 16 MiB decoded or 1000 frames, or a file whose images differ in size, shows its first image; a file sent without `inline=1` is offered as a bounded download that needs an explicit Save and a chosen destination. Broader animation/stretch/alpha client behavior remains a validation gate |
| Shared image lifetime and rendering | `KittyGraphicsStore.show`, immutable image generations, session `ImageKey` cache and renderer textures | Engine/ABI checks exist; session-to-Metal pixel correctness for animation, crop, alpha and z order remains unverified |

## Input and other terminal protocols

| Feature | Coverage | Limits |
| --- | --- | --- |
| Kitty keyboard | All five flags, set/query/push/pop and independent main/alternate stacks; `TerminalInputEncoderTests`, `EmulatorTests` | Host key metadata/IME edge cases are not exhaustive |
| xterm modifyOtherKeys | Levels 1/2, dispatch/query/reset, keyboard-protocol precedence; `TerminalInputCompatibilityTests` | Physical layout/Option/dead-key behavior and current interactive client combinations require native evidence |
| Mouse, focus, paste | X10, 1000/1002/1003, UTF-8 1005, SGR 1006, urxvt 1015 and pixel-SGR 1016; focus 1004 and paste 2004; shared `TerminalMouseEncoder`, compatibility/encoder tests | Mode 1001 remains unsupported; pixel coordinates depend on native presentation geometry and require client validation |
| Synchronized output 2026 | `TerminalSchedulerOracleTests.synchronizedOutputUsesABIClockDeadline` and session scheduling | A bounded timeout is intentional |
| OSC 8 hyperlinks | URI and bounded `id` storage; cell payload, headless screen, reflow and activation proofs preserve anchor identity; visible-link tests | Other unrecognized parameters are ignored; client/browser interaction still needs current-tip evidence |
| OSC 52 clipboard | Strict bounded streaming decoder; `OSC52ProtocolTests`; application permission/cache tests | Selection `c` writes only; reads deliberately return empty; see [clipboard policy](osc52-clipboard.md) |
| Kitty clipboard (OSC 5522, mode 5522) | Writes of any MIME types in chunks, with aliases, through the same `ClipboardAccess` as OSC 52 (allowed without asking, 1 MiB in all, `EFBIG` beyond it), answered `DONE` or `EPERM`; a MIME type macOS has no pasteboard type for is dropped. Reads: listing the types (`.`) needs no permission; data needs the user's, by a sheet per request (Deny, Allow Once, Always Allow; Always Allow is saved and turned off in Settings), unless the request carries the password of the session's latest paste event, which reads once within 30 s. Mode 5522 (DECSET, DECRQM, reset by DECSTR and RIS): a paste announces the MIME types with that password instead of sending text. `loc=primary` answers `ENOSYS`. `KittyClipboardTests` | The protocol asks terminals to accept 64 MB writes; this one keeps OSC 52's 1 MiB. No stored passwords: a program's own `pw`/`name` still prompts |
| OSC 133 shell markers | A/B/C/D state, command exit metadata and prompt clearing; `TerminalPromptClearOracleTests`, `ShellIntegrationTests`; bundled zsh/Bash/fish hooks | Arbitrary shell configurations, prompt frameworks and remote hooks are not certified by protocol state tests |
| Discovery/status/colors/titles | Host-supplied XTVERSION, bounded XTGETTCAP/DECRQSS, DECDSR reports for absent hardware, DECID, OSC 10/11/12 and attribute colors, scheme 996/2031, geometry queries and title stacks (titles are never reported back); `TerminalProtocolDiscoveryTests` | Replies advertise selected implemented capabilities; child window movement/resizing remains excluded |
| Font glyph coverage (OSC 7771, APC 25a1) | mintty's `OSC 7771 ; ? ; cp;… ST` is answered positionally (`! ;` each code point, empty where uncovered); the Glyph Protocol's `s` probe is answered with no registration formats, and `q ; cp=HEX` with `status=system` or empty; a query it cannot answer gets `reason=unsupported` (a `grapheme=` cluster) or `reason=malformed_query`, as §5.4 of the protocol asks. With no formats advertised, `r` is refused (`out_of_namespace` outside U+100000–U+1003FF, `unsupported_format` inside) and `c` clears the empty glossary, both following `reply=`. The view answers from its configured font, the bundled symbols and CoreText's fallback, by character-map lookup cached per code point, never by rasterizing; LastResort counts as uncovered. At most 256 code points per OSC 7771 query. Without a view (a `HeadlessTerminal`) nothing is answered. `GlyphCoverageTests` | No glyph registration: `r` is always refused; one font size and face is asked about |
| In-band resize (mode 2048) | `CSI ? 2048 h` reports `CSI 48 ; rows ; columns ; height ; width t` at once and after each resize that reaches the PTY, written after `TIOCSWINSZ`; a drag is coalesced as the PTY size is. DECRQM, DECSTR and RIS cover the mode, and it survives a session handoff; `TerminalProtocolDiscoveryTests.inBandResizeReportsTheSize`, `SessionTests.inBandResizeReportsFollowThePTYSize` | Pixel sizes are the text area as XTWINOPS 14 reports it |
| Desktop notifications (OSC 9, OSC 777, OSC 99) | iTerm2 `OSC 9 ; text` (ConEmu's numeric `9;…` forms are ignored), urxvt `OSC 777 ; notify ; title ; body`, and Kitty's OSC 99: chunks (`d`), identifiers that replace (`i`), `p=close`, `e=1`, `a=focus,report`, `o=always,unfocused,invisible`, `u=0,1,2` and the `p=?` reply. Posted through Notification Center with the pane title as subtitle; clicking focuses the pane and, with `a=report`, sends `OSC 99 ; i=… ; ST`. `ProgramNotificationTests`, `SessionTests.aProgramsNotificationReachesTheHost` | No icons, buttons, sounds other than the default, close events (`c`) or expiry (`w`). Off, background panes only (the default) or every pane, in Settings → Appearance; Off also stops the terminal accepting or answering them |
| Mouse pointer shapes (OSC 22) | Kitty's protocol: set (`=` or none), push (`>`, at most 16, evicting the oldest), pop (`<`), and the `?__current__`, `?__default__`, `?__grabbed__` and `?names` queries. Main and alternate screens keep separate stacks; RIS empties both, and a new alternate screen starts empty. The pane shows the shape while the pointer is over it; link hover and split dividers keep their own pointers. `PointerShapeTests` A name the view cannot show stands for the pane's own pointer, so a push and its pop still match; the shapes go when the program's output ends | The view offers the CSS names with a public macOS cursor: 17 on macOS 14, plus the zooms and the diagonal resizes on macOS 15. `wait`, `progress`, `help`, `cell` and `move` have none. Without a view (a `HeadlessTerminal`) the protocol is not answered |
| Text sizing (OSC 66) | Width: `w=1`–`7` gives the text exactly that many cells, whatever its Unicode width, so a program's layout cannot drift from ours. At scale 1 each character keeps its own cells when they all fit, and blanks fill the rest; one character, or text too wide for its cells, is one block of that width. Scale: `s=2`–`7` draws the text that many times larger in a block of `s·w` by `s` cells, one block per character when `w=0`. `n=`/`d=` draw it at that fraction of the block's size inside the same cells, placed by `v=` and `h=`. A block that does not fit the line goes to the next one (back to fit without auto-wrap), the screen scrolls to make room below, and a block larger than the screen is dropped. Text printed in a block's first row replaces the block; in a later row it goes after the block's cells. Erasing, inserting or deleting through any cell erases the whole block, as does a scroll that would cut it; a block that leaves at the top or bottom of the screen keeps its other rows, in history too. The text is read once, from the block's top left cell, by copy, search, accessibility and links; a selection that begins in a later row of a block copies it from there. A combining character that follows a block at once joins its text. The cursor covers the whole block. Session handoff and crash recovery both bring blocks back at their size, text given a width alone included. `TextSizingTests`, `PresentationMetalTests.scaledTextIsDrawnAcrossItsRows` | Drawing part of a block (`x`, `y`, `c`, `r`) is not implemented, and its probe reports so. On a width change a block moves whole. A band of tall blocks rewraps with all its rows: the blocks with no room go under the others, and return when the screen widens. Rows where ordinary text sits beside a block's later rows, or whose block is wider than the screen, keep their columns instead: what has no room is hidden, whole blocks at a time, and returns with the width unless the row was edited meanwhile; a selection to the end of such a row still copies it, and find looks in it too, showing the match in the last cell before the cut. Underline, strikethrough and overline are drawn once for the block, at its size, as are the hover underline of a link and the selection and find highlights, which cover every row of a block they touch. Text too long for the cells it was given is drawn narrower to fit. Insert mode makes room in the cursor's row for a block of any height. A screenful to try it on: [text-sizing-demo.sh](examples/text-sizing-demo.sh). |
| VT cursor, erase, rectangles and saved state | `TerminalVTSemanticsTests`, `EmulatorTests`, [esctest baseline](conformance.md). DECRQCRA is answered only where the host turns it on (the esctest harness, `HeadlessTerminal.setRectangleChecksums`); the app does not, so a program cannot read back text it did not write | 461 esctest cases pass and are protected; the 65 remaining failures are dispositioned in [conformance](conformance.md) |
| Underline, blink and fractional presentation | `UnderlineGeometry`, `TerminalBlinkPresentation`, viewport geometry; `PresentationTests` includes geometry/clock and Metal pixel oracles | Authored pixel oracles are distinct from a completed real-GPU/compositor/native-input qualification |
| String framing | APC/OSC/DCS cancellation, termination and discard paths; graphics partition and OSC52 tests | Raw eight-bit C1 controls are intentionally excluded by `docs/spec.md` |

Primary specifications: [Kitty graphics](https://sw.kovidgoyal.net/kitty/graphics-protocol/),
[Kitty keyboard](https://sw.kovidgoyal.net/kitty/keyboard-protocol/),
[DEC SIXEL](https://vt100.net/docs/vt3xx-gp/chapter14.html),
[iTerm2 images](https://iterm2.com/documentation-images.html), and
[xterm control sequences](https://invisible-island.net/xterm/ctlseqs/ctlseqs.html).
Capability statements above come from this repository's implementation and tests.

## Correctness issues and disposition

| ID | Behavior at baseline | Disposition and acceptance |
| --- | --- | --- |
| G1 | Kitty `a=c` uses lowercase source offsets and uppercase destination offsets; same-frame overlap succeeds; missing frames return EINVAL | Fixed in `814f7b8`: wire offsets, full-image defaults, overlap and error validation before mutation; red/green regressions pass |
| G2 | SIXEL semicolons grow an unbounded parameter array; digits outside a command leak into the next repeat | Fixed in `814f7b8`: five retained fields maximum, command-scoped digits and saturated vertical position; whole/bytewise recovery regressions pass |
| G3 | `a=d,d=f/F` acknowledges without deleting any frame | Fixed: root promotion, frame renumbering, stable image-number ordering, playback state, storage release and last-frame semantics; extension regressions |
| G4 | Relative child of a virtual placement has no resolved origin | Fixed: derive independent minimum coordinates from actual placeholder text, including scrollback and active-screen changes; bounded cached origins and snapshot regressions |
| G5 | Coordinate deletion checks a relative placement's stored cursor anchor rather than its resolved parent origin | Fixed: rendering and deletion share origin resolution; all positional selectors tested, including text movement without an intervening snapshot |
| G6 | Feature query replies echo `I` and use one key list for all actions | Fixed: action-specific supported non-default keys; ignored payload, unsupported actions and in-progress upload preservation covered |
| G7 | `Animation.firstGap=0` passes through the generic 40 ms default, so the root frame is displayed instead of initially gapless | Fixed: gapless root default, explicit root-gap edits, ignored zero-gap updates and bounded playback preserving elapsed time/completed loops |
| G8 | The tested `kitten icat` renders blank at baseline: its 128 KiB chunks, unpadded base64 and repeated action on continuations exceed older transport assumptions | Bounded compatibility with the examined client framing; canonical decoding and total decoded-image limits retained |

G3–G8 were repaired in the 2026-11-17 follow-up. G8 was found in real-client testing;
the [Kitty client examined in that run](https://github.com/kovidgoyal/kitty/blob/master/tools/tui/graphics/command.go)
uses 128 KiB chunks and unpadded base64. The parser envelope is limited to
128 KiB plus 4 KiB of header space. Relative graphics may perform indexed
history lookups for bounded parent IDs; viewport FollowTail still avoids its
own retained-history anchor resolution. The G1–G8 dispositions and validation
below describe that earlier repair batch. New source coverage is listed in the
current tables above; complete VT or graphics conformance remains unclaimed.

The [2026-11-17 real-client report](../reports/kitty-real-world-2026-11-17/README.md)
records that run's tests, frozen app identity, visible PNG/GIF/placeholder results
and native checks. Its recorded integration caveats: Snacks needs its terminal
allowlist override; interactive `icat --hold` under default tmux ignored exit
keys even though its image rendered. That historical failure's cause is not
isolated. A truthful Helge discovery fixture passed a current-client rerun on
the frozen `306a592` app (direct path); upstream Snacks acceptance and the
tmux and SSH variants remain external gates.

## Earlier state and ownership review

| Machine and owner | Transition and invariant | Evidence or disposition |
| --- | --- | --- |
| Chunk upload, `KittyGraphicsStore` | Idle → collecting → committed; malformed/cancel/timeout drops pending work. Completed query must not store or move cursor | Oracle atomic chunks, upload lifecycle and detection tests; retained |
| Frames, `KittyGraphicsStore` | Stopped/loading/running; compose validates before assigning pixels and generation; playback snapshots retain the selected generation | G1/G3/G7 repairs; extension playback/deletion tests |
| Placements, `KittyGraphicsStore` | Anchored/virtual/relative; removal prunes descendants; screen and row identity govern visibility | Hierarchy/screen tests; G4/G5 repairs and large-history validation |
| SIXEL command, `SixelDecoder` | No command → repeat/raster/color → draw; each command owns bounded numeric state; CAN/SUB discards the decoder | G2 repair and image tests |
| Inline image, `InlineImageDecoder` | Header → bounded payload → decode/admit, or failed; cancellation discards all partial work | Image tests; retained |
| Parser/input/clipboard | Owner-serialized negotiation and framing; independent keyboard screen stacks, bounded clipboard payload | Input/OSC52/scheduler tests; retained |
| Session snapshots/Metal textures | Retain resources by image ID plus immutable generation until consumers release them | Source inspection and engine tests; pixel integration test deferred |

## Earlier module decisions

The graphics store earns its shared ownership: deleting it would distribute
budgets, placement lifetimes and generations across three image decoders and
the parser. Keep it. Keep SIXEL and inline-image decoders separate because their
wire state differs; do not add a generic protocol abstraction. Keep transport
separate from placement state. Parser, input encoder, clipboard decoder, session
cache and renderer retain their existing responsibilities and public interfaces.

The targeted cleanup removes unused private `blend` source-offset inputs and
unused SIXEL overflow/redundant numeric state. Both blend callers supply a
complete source rectangle; the decoder finishes numeric fields before drawing.
These were private baseline interfaces; no public embedding interface changes.

## Historical validation and review

Baseline `3ad91fe`, clean main checkout; work performed in a detached scratch
worktree. Swift 6.2.4, arm64 macOS 15.6 (24G84), repository development bundle plus optimized
Swift Testing with test hooks. One heavy job at a time.

- Baseline `just test` at `3ad91fe`: passed (117 developer, 357 terminal,
  13 glyph tests, plus tooling/terminfo/PTY checks). Development executable
  SHA-256 `41a265d2fdf75f10809f900d22328e4acd289ec47641954efa205264476e59e2`.
- G1/G2 red run: updated tests against unchanged baseline implementation failed
  in three cases with 11 assertions (composition offsets/rejection and SIXEL
  command isolation). Green at `814f7b8`: `just unit-test --filter
  KittyGraphicsExtensionTests --filter TerminalImageTests --filter
  TerminalGraphicsOracleTests`, 39 tests in 3 suites passed.
- Private cleanup at `95c8aba`: the same 39 focused tests passed again.
- Final `just test` at `95c8aba`: passed (117 developer, 359 terminal and
  13 glyph tests, plus tooling/terminfo/PTY checks). `just verify` passed.
  `swift build --package-path Examples/Embedding` built both example hosts.
  Development app executable SHA-256:
  `36e15619c80c6a7e9146c5b4db02432c4b040989e43a5ead46443ca0226ecd04`.
  Optimized `TerminalPackageTests.xctest/Contents/MacOS/TerminalPackageTests` SHA-256:
  `bf5f8a9ec31f371cdfb6036e9d2ec35251e43e9bbb1acdff78cff8af80eb64e8`.
- `just esctest` at `95c8aba`: known-good gate passed at pinned `2798f12`;
  320 passed, 206 failed, 41 known deviations, 0 skipped of 567 cases. This
  preserves the documented conformance baseline; it is not a full conformance pass.
- Review: three read-only Discover reviewers covered graphics/SIXEL state,
  adjacent protocols/consumers, and report retention/renderer integration.
  Sweep A Challenge and Verify passed for `814f7b8` with rotated behavior,
  consumer and evidence lenses. The baseline missing-frame EINVAL was also
  confirmed by the red run (distinct from a missing-image ENOENT).
  Sweep B Discover retained the store/transport/decoder/snapshot/cache owners
  and selected only unused private inputs/state for removal. Three rotated
  Challenge and Verify reviewers passed that delta (source patch SHA-256
  `e3d3c6b177f763800c2daf767c7bd210e9f329c4751cea9d49fa81290677be1c`, committed
  as `95c8aba`); no substantive code changes followed. Report retention and
  archive links were reviewed; no tracked report was a test fixture.
- Locally verified. CI, GUI graphics pixel checks, iOS and sanitizer fuzzing
  are not part of this local verification. Final audit bookkeeping changes
  only Markdown; source/test/build inputs remain those of `95c8aba`.

Raw local logs are ignored; retain final commands, source revisions and artifact
identity here instead of adding another report directory to Git.
