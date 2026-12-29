# Conformance and fuzzing

On every push to `main`, CI runs `just esctest`, `just embedding-check`, and
`just docc-check` alongside the headless test and release-build jobs.
The [protocol coverage audit](protocol-coverage.md) maps image, input and related
protocol features to implementation, regression tests and known limitations.

## esctest

[esctest2](https://github.com/ThomasDickey/esctest2), Thomas Dickey's
conformance suite for xterm-compatible terminals, runs against the emulator
with `just esctest`. esctest runs on a PTY whose other end is the emulator;
it reads the screen back through DECRQCRA, one cell at a time. The harness
turns DECRQCRA on; the app and a `HeadlessTerminal` do not answer it unless
asked to, because it lets any program read text it did not write (ucs-detect
counts it against a terminal, and Ghostty and Kitty do not implement it). It is
GPL-2.0, so it is not kept in this repository: the recipe fetches it at a
fixed commit (`esctest_commit` in the `justfile`) into `target/esctest2`.

`Tests/Conformance/esctest-known-good.txt` lists the cases that pass. The run
fails when one of them stops passing, and names cases that newly pass;
`just esctest-update` rewrites the list after an improvement.

| Measured | Value (cases) |
| --- | --- |
| Run | 567 |
| Pass | 461 |
| Reported failures | 65 |
| Marked by esctest as known xterm deviations | 41 |

Measured at source `35d681d` (2026-11-25), esctest2 `2798f12`, with
`--expected-terminal=xterm --xterm-checksum=334 --xterm-reverse-wrap=383`.
These are the harness defaults; the modern reverse-wrap profile matches
the implemented mode 45/1045 behavior.
The known-good gate now protects all 461 passes: adding `DECRQSS` support for
`DECSNLS`/`DECSLPP` at `35d681d` brought the count from 460 to 461. Earlier
checkpoints passed 447 at `b945624`, 460 at `556aa51` (DECDSR absent-hardware
reports, DECID, DECNKM, and DECSASD/DECSSDT status strings), and 473 at
`25d3add` (DECRQM permanently-reset replies for twelve ECMA-48 modes and
DECHCCM).

At `c9b2eca` the title reports `CSI 20 t` and `CSI 21 t` were removed on
purpose: a title is set by output, so reporting it lets output place text in
the input stream. Thirteen cases that read a title back no longer pass: the
two label reports, eight title-stack cases, two title-mode cases and
`RIS_ResetTitleMode`. The title stack itself still works and is covered by
`TerminalProtocolDiscoveryTests`.

The 65 reported failures include two correct ISO-protection results that
upstream's known-bug decorators reject as unexpected passes. The remainder
are unsupported color spellings (21), DECRQM modes that are not recognized
(9), title reports that are intentionally not answered (11), window changes
that are intentionally prohibited (9), xterm identity
expectations for DA and DA2 (4), status strings outside the bounded subset
(3), and conformance-level and 80/132-column switching (3 each). See the exact
[protocol dispositions](archive/protocol-discovery.md) and
[VT dispositions](archive/gap-vt-conformance.md). A run writes each case to
`reports/esctest.json`, which is not kept in the repository.
The earlier 2026-11-15 baseline was 320 passes, 206 failures and 41 known
xterm deviations with the legacy reverse-wrap profile.

## Unicode width: ucs-detect

[ucs-detect](https://github.com/jquast/ucs-detect), Jeff Quast's Unicode test
for terminals, prints a code point or grapheme cluster, asks the terminal
where the cursor went, and compares that with the width the
[wcwidth specification](https://wcwidth.readthedocs.io/en/latest/specs.html)
gives. Its [published results](https://ucs-detect.readthedocs.io/results.html)
compare dozens of terminals. Run the same comparison here with:

```shell
just compare-unicode reports/unicode-comparison-YYYY-MM-DD
```

The recipe builds the app and runs `dev compare-unicode`. It runs one pinned
ucs-detect release (`CompareUnicode.release`, through `uvx`, so it needs
[uv](https://docs.astral.sh/uv/)) once in a fresh instance of this app and of
every installed reference terminal: Ghostty, Kitty, WezTerm, Alacritty, iTerm2
and Apple Terminal. iTerm2 and Apple Terminal are skipped while they are
already open. Each terminal's full report is kept as `NAME.json`, and its
progress and errors as `NAME.json.log`. `unicode.json` has the scores, and the table is
printed at the end. It opens windows but does not need focus. It is not a CI
gate.

A score is the share of tested strings the terminal advanced by the expected
width, per category, as the published results compute it for ucs-detect's
default test set:

| Category | What is printed |
| --- | --- |
| WIDE, NARROW | Code points whose East Asian or zero width terminals disagree on |
| ZWJ | Emoji zero-width-joiner sequences |
| VS16, VS15 | Emoji and text variation selectors |
| SRI, SFZ, RI | A lone regional indicator, a lone skin-tone modifier, flags |
| LANG | Graphemes from 85 languages, combined by geometric mean |

ucs-detect also probes terminal features: DEC modes, XTGETTCAP, graphics,
clipboard. Those results are in each report but not scored here. The published
pages also score spillover, bidi and colors from window screenshots, which
this comparison does not take.

Measured on 2026-12-16 at `59c7deb` with ucs-detect 2.3.13, on macOS 15.6 (M2
Max) under other projects' builds. The first row was measured again on
2026-12-17 at `593cc43`, after the fixes below. Percent of tested strings, except time:

| Terminal | WIDE | NARROW | ZWJ | VS16 | VS15 | SRI | SFZ | RI | LANG | Time (s) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| This terminal at `593cc43` | 100 | 100 | 100 | 100 | 100 | 100 | 100 | 100 | 100 | 17.7 |
| This terminal 0.7.2 | 98.0 | 99.95 | 100 | 100 | 94.9 | 0 | 0 | 100 | 98.8 | 1.1 |
| Ghostty 1.4.0 | 99.9 | 99.9 | 100 | 100 | 100 | 100 | 100 | 100 | 99.9 | 2.9 |
| Kitty 0.51.1 | 35.8 | 99.6 | 100 | 97.9 | 100 | 100 | 0 | 100 | 68.2 | 67.4 |
| iTerm2 3.7.10 | 36.1 | 99.7 | 100 | 100 | 0 | 100 | 100 | 100 | 92.1 | 743.6 |
| WezTerm 20240203 | 20.8 | 99.8 | 100 | 50.0 | 0 | 0 | 100 | 100 | 86.8 | 189.3 |
| Alacritty 0.17.0 | 34.5 | 99.6 | 0.7 | 50.0 | 0 | 0 | 100 | 100 | 92.6 | 4.6 |
| Apple Terminal 2.14 | 34.0 | 98.6 | 0 | 50.0 | 0 | 0 | 100 | 98.9 | 90.2 | 10.9 |

WezTerm sometimes answers a cursor report after more than ucs-detect's default
three seconds, so the command waits up to ten. In earlier runs it also
stopped answering after one of ucs-detect's feature probes. When a run fails,
the command measures that terminal again without the probes, which the width
tests don't use, and says so.

Our width tables follow Rust's `unicode-width`, and ucs-detect measures the
wcwidth specification, which Ghostty follows. Where the two disagree we now
follow wcwidth ([decisions](decisions.md)): standalone regional indicators and
skin-tone modifiers ([#23](https://github.com/HelgeSverre/terminal/issues/23)),
Brahmic spacing vowel signs and Khmer subscripts
([#24](https://github.com/HelgeSverre/terminal/issues/24)), and the VS15, soft
hyphen and Khmer cases ([#25](https://github.com/HelgeSverre/terminal/issues/25)).
With those, every category scores 100. The run now takes about 17 s because
ucs-detect's tofu test, which asks about all 18,921 Unicode 18 code points,
runs only in a terminal that answers glyph coverage queries
([#33](https://github.com/HelgeSverre/terminal/issues/33)). Scaled text
(OSC 66 `s=`), the one capability ucs-detect probed for and did not find in
those runs, was added afterwards
([#32](https://github.com/HelgeSverre/terminal/issues/32)): run alone in this
terminal on 2026-12-25, ucs-detect 2.3.13 reports `text_sizing` with both
`width` and `scale` true. The summaries are in
[reports/unicode-comparison-2026-12-16](../reports/unicode-comparison-2026-12-16/README.md)
and [reports/unicode-comparison-2026-12-17](../reports/unicode-comparison-2026-12-17/README.md).

## Fuzzing

`Tests/TerminalTests/TerminalFuzzer.swift` makes seeded cases from the
escape-code grammar: text in every script, CSI with odd parameters, private
modes (including 2026, 2027, 2048, and 5522), OSC (including OSC 66 partial
blocks, OSC 5522 clipboard, OSC 9/777/99 notifications, OSC 22 pointer shapes,
OSC 7771 glyph coverage, and iTerm2 single-shot and multipart transfers), Sixel
and other DCS, APC `25a1;` glyph queries, Kitty graphics (including indexed
`f=8`/`f=16` and animation/compose flows), repeats and damaged bytes, with
resizes, snapshots and history limits between them. Host capabilities
(notifications, pointer shapes, and glyph coverage) are enabled on seven of
every eight seeds and disabled on the eighth. After each step the emulator's
invariants (including pointer-shape stack bounds, text-sizing coordinates,
queue caps, and graphics byte accounting) must hold and the step must make
progress.

| Where | What runs |
| --- | --- |
| The test suite | 150 fixed cases |
| `just fuzz SECONDS` | Local ASan fuzzing for as long as asked |

`just fuzz` builds the emulator with Address Sanitizer and exclusivity
checks. A failure prints its seed; `just fuzz-replay SEED` runs it again and
writes its bytes to `reports/fuzz-SEED.bin`. A crash leaves the seed in
`reports/fuzz-current-seed`.

The first ten-minute run, on 2026-11-15, passed 3,834 cases and 22 MiB of
input.
