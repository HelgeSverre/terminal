# Unicode width in this terminal, 2026-12-17

ucs-detect 2.3.13 run in this terminal alone, at source `593cc43` on `main`.
That commit is after the fixes for #23–#33, merged as stack #46. The reference
terminals were not measured again; their scores are in
[2026-12-16](../unicode-comparison-2026-12-16/README.md).

- Build: `just build` in a clean detached worktree, then a frozen copy of
  `dist/Terminal.app`. The bundle version still reads 0.7.2. Executable SHA-256:
  `ba53cd5f633622afaafe73681f5a4f107508c6dc0565175140ba0d1fa1498420`.
- Run: the app was launched with `--background --exit-after-command --execute`
  on `uvx --from ucs-detect==2.3.13 ucs-detect --save-json … --stream stdout
  --timeout-cps 10`, with `TERM_PROGRAM`, `TERM_PROGRAM_VERSION` and `COLORTERM`
  unset, as `just compare-unicode` runs it.
- System: macOS 15.6, Apple M2 Max, load average about 10 from other projects'
  builds.

| Terminal | WIDE | NARROW | ZWJ | VS16 | VS15 | SRI | SFZ | RI | LANG | Time (s) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| This terminal at `593cc43` | 100 | 100 | 100 | 100 | 100 | 100 | 100 | 100 | 100 | 17.7 |

Counts: WIDE 1529/1529, NARROW 6589/6589, ZWJ 1445/1445, VS16 426/426, VS15
158/158, SRI 26/26, SFZ 5/5, RI 262/262. LANG is the geometric mean over 85
languages.

The time rose from 1.1 s because ucs-detect runs its tofu test only in a
terminal that answers glyph coverage queries. The test asks about all 18,921
Unicode 18 code points, and 8,698 of them are drawable with the default font
and its fallbacks.

Features detected:
- OSC 52 clipboard: DA1 extension 52 and XTGETTCAP `Ms`.
- Styled and colored underlines.
- DEC modes 2048 and 5522.
- Kitty notifications, pointer shapes and clipboard.
- Text sizing: width yes, scale no.
- Tofu detection through the mintty protocol.
- DECRQCRA: no.

An earlier run, in a development bundle of `4a2cde5`, scored the same. That
commit's file tree is identical to `593cc43`'s.
