# SIXEL conformance research

Date: 2026-12-02
Baseline: `2869690` (`main`), with the SIXEL changes in this worktree.

This note compares the emulator's SIXEL behavior with primary sources: the
DEC specification, upstream source trees, and upstream documentation. It is a
compatibility review, not a claim of complete conformance.

## Summary

- **Kitty and Ghostty do not currently contain SIXEL implementations.** Their
  current source trees have no `sixel` matches; Kitty documents its own
  graphics protocol. They are useful rendering references, but not SIXEL
  references.
- **DECSDM (mode 80) has contradictory DEC documentation.** The VT330/VT340
  manual says set enables scrolling; the VT382 material and modern xterm use
  set for non-scrolling display mode. This emulator follows modern xterm:
  set places the picture at the top-left without moving the text cursor,
  reset starts at the text cursor and scrolls.
- **Mode 1070 is now implemented.** Private color registers are selected with
  `CSI ? 1070 h`; shared registers with `CSI ? 1070 l`. The default remains
  shared, matching WezTerm and the VT340's persistent palette and preserving
  this terminal's existing behavior. xterm, foot, and VTE default to private.
- **P2=0/2 now uses SIXEL color register 0 for the background**, matching
  xterm, foot, WezTerm, and Windows Terminal. P2=1 remains transparent. This
  replaces the previous use of the OSC 11 default background.
- **A pending `!` repeat is now cancelled by an intervening control**, matching
  xterm. Previously `!5-@` repeated across the band break.
- The default 16-color palette already matches the VT340/foot table; it was not
  changed.

## Comparison matrix

| Reference | SIXEL support | DECSDM 80 set | Mode 8452 | Mode 1070 | P2=0/2 background |
| --- | --- | --- | --- | --- | --- |
| DEC VT330/VT340 manual | Yes | Manual §14.4.3 says scrolling enabled; see note below | Not in manual | Not in manual | "Current background color"; see note below |
| xterm | Yes | Non-scrolling, top-left; reset scrolls | Supported, reset by default | Private by default | Color register 0 |
| foot | Yes | Disables scrolling; reset enables it | Supported | Private by default | Palette entry 0 |
| WezTerm | Yes | Top-left, text cursor unchanged | Supported | Shared by default | `color_map[0]` |
| mlterm | Yes | Disables scrolling; reset enables it | Supported | Not found in source | Not fully traced |
| Windows Terminal | Yes | Clamps at bottom; reset scrolls | Not found in source | Not found in source | Color table index 0 |
| Kitty | No SIXEL implementation found | N/A | N/A | N/A | N/A |
| Ghostty | No SIXEL implementation found | N/A | N/A | N/A | N/A |
| **Helge Terminal after these changes** | Yes | Non-scrolling, top-left; reset scrolls | Supported | **Shared by default; set/reset supported** | **Color register 0** |

## Evidence

### DECSDM (mode 80)

The VT330/VT340 manual, [chapter 14, §14.4.3](https://vt100.net/docs/vt3xx-gp/chapter14.html),
says that setting sixel display mode enables scrolling. xterm's own
[control-sequence notes](https://github.com/ThomasDickey/xterm-snapshots/blob/517713af0e45745f7405d8d3154e00fcc625c6b2/ctlseqs.txt#L3489-L3516)
quote the conflicting VT382 wording and explain why xterm follows the VT382
interpretation. Modern xterm implements set as "no scroll":
`charproc.c` calls it ["sixel display mode (no scrolling)"](https://github.com/ThomasDickey/xterm-snapshots/blob/517713af0e45745f7405d8d3154e00fcc625c6b2/charproc.c#L7884-L7888).

Other implementations agree with modern xterm:

- foot sets `term->sixel.scrolling = !enable` in
  [`csi.c`](https://codeberg.org/dnkl/foot/src/commit/7b91cd92c30563be153f82769a9a6681bc554785/csi.c#L391)
  and defaults scrolling to true in
  [`terminal.c`](https://codeberg.org/dnkl/foot/src/commit/7b91cd92c30563be153f82769a9a6681bc554785/terminal.c#L2248-L2250).
- WezTerm places the image at the top-left and restores the text cursor when
  `sixel_display_mode` is set in
  [`sixel.rs`](https://github.com/wezterm/wezterm/blob/b65608c35ff43c8cc746945b48f1f6d96472e116/term/src/terminalstate/sixel.rs#L124-L131).
- mlterm sets `sixel_scrolling = (flag ? 0 : 1)` in
  [`vt_parser.c`](https://github.com/arakiken/mlterm/blob/bf982471f64d8e035ca842e874425d93037608b9/vtemu/vt_parser.c#L4251-L4257).
- Windows Terminal describes the set state as clamped at the bottom and the
  reset state as scrolling in
  [`SixelParser.cpp`](https://github.com/microsoft/terminal/blob/69c0cf8e1402938bec81ee57ff922596dc7e10f0/src/terminal/adapter/SixelParser.cpp#L70-L80).

**Decision:** keep modern xterm polarity and document it in the code. This is
a deliberate compatibility choice, not an accidental inversion.

### Mode 1070: private color registers

xterm's `privateColorRegisters` resource defaults to true in
[`charproc.c`](https://github.com/ThomasDickey/xterm-snapshots/blob/517713af0e45745f7405d8d3154e00fcc625c6b2/charproc.c#L754-L763).
foot also defaults `use_private_palette` to true in
[`terminal.c`](https://codeberg.org/dnkl/foot/src/commit/7b91cd92c30563be153f82769a9a6681bc554785/terminal.c#L2248-L2255)
and switches it in
[`csi.c`](https://codeberg.org/dnkl/foot/src/commit/7b91cd92c30563be153f82769a9a6681bc554785/csi.c#L547-L548).

WezTerm implements set/reset/query for mode 1070 in
[`mod.rs`](https://github.com/wezterm/wezterm/blob/b65608c35ff43c8cc746945b48f1f6d96472e116/term/src/terminalstate/mod.rs#L1677-L1695),
but initializes `use_private_color_registers_for_each_graphic` to **false**
in the same file's
[constructor](https://github.com/wezterm/wezterm/blob/b65608c35ff43c8cc746945b48f1f6d96472e116/term/src/terminalstate/mod.rs#L549-L551).
Its renderer selects either a fresh `default_color_map()` or the shared
`color_map` in
[`sixel.rs`](https://github.com/wezterm/wezterm/blob/b65608c35ff43c8cc746945b48f1f6d96472e116/term/src/terminalstate/sixel.rs#L18-L24).

Windows Terminal has no mode 1070 in its adapter; it builds an image-local
color map in
[`SixelParser.cpp`](https://github.com/microsoft/terminal/blob/69c0cf8e1402938bec81ee57ff922596dc7e10f0/src/terminal/adapter/SixelParser.cpp#L480-L527).
mlterm has no 1070 mode in its parser mode table.

**Decision:** implement 1070 in both directions, including DECRQM and handoff,
but keep shared registers as the default. That matches WezTerm and the VT340
persistent-palette model and avoids changing existing behavior. Callers that
need xterm's private-by-default behavior can request it explicitly with
`CSI ? 1070 h`.

### P2=0/2 background source

The DEC manual calls this the "current background color", but the reference
implementations do not all use the terminal's OSC 11 background:

- xterm sets `s_context.background = 0` for P2=0/2 in
  [`graphics_sixel.c`](https://github.com/ThomasDickey/xterm-snapshots/blob/517713af0e45745f7405d8d3154e00fcc625c6b2/graphics_sixel.c#L435-L443),
  i.e. color register 0. P2=1 uses `COLOR_HOLE`.
- foot uses `term->sixel.palette[0]` for opaque backgrounds in
  [`sixel.c`](https://codeberg.org/dnkl/foot/src/commit/7b91cd92c30563be153f82769a9a6681bc554785/sixel.c#L1470-L1472).
- WezTerm initializes opaque images from `color_map.get(&0)` in
  [`sixel.rs`](https://github.com/wezterm/wezterm/blob/b65608c35ff43c8cc746945b48f1f6d96472e116/term/src/terminalstate/sixel.rs#L26-L35).
- Windows Terminal prefills with color index 0 in
  [`SixelParser.cpp`](https://github.com/microsoft/terminal/blob/69c0cf8e1402938bec81ee57ff922596dc7e10f0/src/terminal/adapter/SixelParser.cpp#L685-L718);
  its color-map setup maps the background to table entry 0 in the same file's
  [`_initColorMap`](https://github.com/microsoft/terminal/blob/69c0cf8e1402938bec81ee57ff922596dc7e10f0/src/terminal/adapter/SixelParser.cpp#L502-L518).

**Decision:** P2=0/2 now resolves to SIXEL color register 0 when the picture
finishes, so a `#0;...` definition applies to the whole background. P2=1 stays
transparent. This is a visible behavior change from the previous OSC 11
background fill, and the decoder and Metal tests now cover it.

### Repeat cancellation

xterm treats a repeat as applying only to an immediately following SIXEL data
byte. In
[`graphics_sixel.c`](https://github.com/ThomasDickey/xterm-snapshots/blob/517713af0e45745f7405d8d3154e00fcc625c6b2/graphics_sixel.c#L558-L590),
a non-sixel byte while repeating logs an error, clears `s_repeating`, and then
processes the control. The decoder now does the same, so `!5-@` paints one
pixel in the next band rather than five.

### Default palette

The 16 default colors in `SixelDecoder` match foot's documented defaults
(`000000`, `3333cc`, `cc2121`, `33cc33`, `cc33cc`, `33cccc`, `cccc33`,
`878787`, `424242`, `545499`, `994242`, `549954`, `995499`, `549999`,
`999954`, `cccccc`) in
[`foot.ini`](https://codeberg.org/dnkl/foot/src/commit/7b91cd92c30563be153f82769a9a6681bc554785/foot.ini#L151-L167).
No change was needed.

## Remaining gaps and cautions

- **XTSMGRAPHICS is not implemented.** xterm's color-register and graphics
  geometry query/set interface (`CSI ? Pi ; Pa ; Pv S`) is a separate, larger
  feature. Implementing only the read half would risk overclaiming.
- **8-bit C1 DCS/ST is intentionally unsupported.** The parser accepts the
  7-bit `ESC P ... ESC \` form; this is documented in
  [protocol coverage](protocol-coverage.md).
- **Late palette redefinition is only partially indexed.** The P2 background
  resolves register 0 at finish, but pixels already drawn with an earlier
  color-0 value keep that baked RGBA value. xterm stores palette indices and
  can update more of the image. Redefining register 0 mid-picture is uncommon,
  but it is a real semantic difference.
- **Default color selection differs among references.** xterm initializes its
  current register to 3 (with a FIXME), Windows Terminal uses index 15, and
  this decoder uses register 0. Pictures that draw without selecting a color
  may differ.
- **Real-client qualification remains limited.** The decoder has strong unit,
  fuzz, and Metal pixel coverage, plus an ImageMagick-generated stream check.
  That is not a matrix over `img2sixel`, `chafa`, `lsix`, mpv/libsixel, tmux,
  and SSH.

## References

Primary source snapshots used for this review:

- [DEC VT330/VT340 Programmer Reference Manual, chapter 14](https://vt100.net/docs/vt3xx-gp/chapter14.html)
- xterm: [`517713af0e45745f7405d8d3154e00fcc625c6b2`](https://github.com/ThomasDickey/xterm-snapshots/tree/517713af0e45745f7405d8d3154e00fcc625c6b2)
- foot: [`7b91cd92c30563be153f82769a9a6681bc554785`](https://codeberg.org/dnkl/foot/src/commit/7b91cd92c30563be153f82769a9a6681bc554785)
- WezTerm: [`b65608c35ff43c8cc746945b48f1f6d96472e116`](https://github.com/wezterm/wezterm/tree/b65608c35ff43c8cc746945b48f1f6d96472e116)
- mlterm: [`bf982471f64d8e035ca842e874425d93037608b9`](https://github.com/arakiken/mlterm/tree/bf982471f64d8e035ca842e874425d93037608b9)
- Windows Terminal: [`69c0cf8e1402938bec81ee57ff922596dc7e10f0`](https://github.com/microsoft/terminal/tree/69c0cf8e1402938bec81ee57ff922596dc7e10f0)
- Kitty: [`4b5ed67d5856c31dabafe6c9bb3407d32aa16bfe`](https://github.com/kovidgoyal/kitty/tree/4b5ed67d5856c31dabafe6c9bb3407d32aa16bfe)
  (no `sixel` matches in the tree; see its
  [graphics protocol documentation](https://github.com/kovidgoyal/kitty/blob/4b5ed67d5856c31dabafe6c9bb3407d32aa16bfe/docs/graphics-protocol.rst))
- Ghostty: [`69722b9e8db99056eb19cbd707b8b0ca73ce834d`](https://github.com/ghostty-org/ghostty/tree/69722b9e8db99056eb19cbd707b8b0ca73ce834d)
  (no `sixel` matches in the tree)
- libsixel: [`72ed7d6b4a2252a6245567908c32c4e8e8c226ea`](https://github.com/saitoha/libsixel/tree/72ed7d6b4a2252a6245567908c32c4e8e8c226ea)
