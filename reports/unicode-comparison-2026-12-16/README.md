# Unicode width against the reference terminals, 2026-12-16

`just compare-unicode reports/unicode-comparison-2026-12-16` at source `59c7deb`.
The recipe built the development bundle; app executable SHA-256
`3e4de7d53c052842bc37fe92253d4862cae7e04d04616a7e4c8476c01b0fe3d7`.
ucs-detect 2.3.13 ran through `uvx`, testing Unicode 18.0.0. macOS 15.6 (24G84),
Apple M2 Max. Other projects' builds kept the load average between 20 and 45
throughout. This affects only the time column.

| Terminal | WIDE | NARROW | ZWJ | VS16 | VS15 | SRI | SFZ | RI | LANG | Time (s) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| This terminal 0.7.2 | 98.0 | 99.95 | 100 | 100 | 94.9 | 0 | 0 | 100 | 98.8 | 1.1 |
| Ghostty 1.4.0 | 99.9 | 99.9 | 100 | 100 | 100 | 100 | 100 | 100 | 99.9 | 2.9 |
| Kitty 0.51.1 | 35.8 | 99.6 | 100 | 97.9 | 100 | 100 | 0 | 100 | 68.2 | 67.4 |
| iTerm2 3.7.10 | 36.1 | 99.7 | 100 | 100 | 0 | 100 | 100 | 100 | 92.1 | 743.6 |
| WezTerm 20240203-110809-5046fc22 | 20.8 | 99.8 | 100 | 50.0 | 0 | 0 | 100 | 100 | 86.8 | 189.3 |
| Alacritty 0.17.0 | 34.5 | 99.6 | 0.7 | 50.0 | 0 | 0 | 100 | 100 | 92.6 | 4.6 |
| Apple Terminal 2.14 (455.1) | 34.0 | 98.6 | 0 | 50.0 | 0 | 0 | 100 | 98.9 | 90.2 | 10.9 |

Each score is the percent of tested strings the terminal advanced by the width
the wcwidth specification gives. LANG is the geometric mean over 85 languages.
Time is ucs-detect's own elapsed time, which includes each terminal's reply
latency. Every terminal completed with its feature probes, and none was skipped.

**Two earlier runs that day:**
- The first measured a 0.7.2 development bundle built before this commit
  (SHA-256 `b88e3b7d…4e2bc`), with Kitty 0.45.0 and iTerm2 3.7.3. Its scores
  matched these, except iTerm2 3.7.3's ZWJ (17.2) and Kitty 0.45.0's LANG
  (68.1).
- WezTerm missed a cursor report in the earlier runs. With ucs-detect's default
  three-second wait it failed both with and without the feature probes. With a
  ten-second wait it failed once with the probes, and without them it completed
  with the scores above. The command now waits up to ten seconds for every
  terminal, and retries a failed terminal without the probes.

**Not measured:** the spillover, bidi and color scores on ucs-detect's published
pages, which come from window screenshots.

**Our gaps, mostly from width tables that follow Rust's `unicode-width` rather
than wcwidth:**
- WIDE: 31 failures, all of them lone regional indicators and skin-tone
  modifiers ([#23](https://github.com/HelgeSverre/terminal/issues/23)).
- LANG: 238 graphemes in seven Brahmic scripts and Khmer
  ([#24](https://github.com/HelgeSverre/terminal/issues/24)).
- VS15 and NARROW: contested cases
  ([#25](https://github.com/HelgeSverre/terminal/issues/25)).

The feature gaps are tracked in
[#34](https://github.com/HelgeSverre/terminal/issues/34).

`unicode.json` holds the scores, versions and load. The per-terminal reports
(0.6 MiB each) were not kept; rerun the recipe to get them.
