# Parsing text styles and measuring PTY throughput

Measured on 11 December 2026 on an Apple M2 Max, macOS 15.6 (24G84), on AC power. The only production change is how the emulator handles complete SGR sequences. It recognizes the two common reset forms directly and scans the other fields one at a time. Split sequences, overlong values and colon syntax still go through the streaming parser.

## Effect on the app

The two builds ran from frozen copies. ANSI truecolor throughput rose **6.2%**. The medians were 183.9 → 195.1 MiB/s when the base ran first and 183.5 → 195.0 when the candidate ran first. The other three results changed by at most 1.1% on average.

| Workload | Candidate MiB/s | Base MiB/s | Change |
| --- | ---: | ---: | ---: |
| Short ASCII lines | 275.3 | 274.9 | +0.2% |
| Long ASCII lines | 322.7 | 319.2 | +1.1% |
| ANSI truecolor | 195.1 | 183.7 | +6.2% |
| Mixed Unicode | 146.3 | 146.3 | 0.0% |

Each number is the mean of two trial medians. Each trial used 15 samples of 16 MiB per workload. The apps ran sequentially, first base then candidate, then in reverse.

## Comparison with Ghostty and Kitty

The candidate led Ghostty on long ASCII lines in both launch orders. Its two medians were 320.6 and 314.2 MiB/s, against Ghostty's 272.2 and 308.2. The short ASCII winner changed with launch order. Ghostty led both truecolor and mixed Unicode in both orders. The parser change only touches SGR, so the long ASCII lead cannot be credited to this patch.

| Workload | Candidate MiB/s | Ghostty 1.4.0 | Kitty 0.45.0 | Candidate vs Ghostty |
| --- | ---: | ---: | ---: | ---: |
| Short ASCII lines | 268.4 | 274.0 | 110.4 | -2.1% |
| Long ASCII lines | 317.4 | 290.2 | 112.3 | +9.4% |
| ANSI truecolor | 188.7 | 201.5 | 78.1 | -6.4% |
| Mixed Unicode | 145.2 | 186.4 | 115.5 | -22.1% |

The earlier three-app run on the base had substantial variation, including Ghostty short ASCII medians of 245.5 and 179.9 MiB/s. Use the paired results above to estimate the patch's effect.

| Workload | Base MiB/s | Ghostty 1.4.0 | Kitty 0.45.0 | Base vs Ghostty |
| --- | ---: | ---: | ---: | ---: |
| Short ASCII lines | 256.7 | 212.7 | 109.5 | +20.7% |
| Long ASCII lines | 268.4 | 194.0 | 113.3 | +38.3% |
| ANSI truecolor | 176.1 | 184.4 | 60.3 | -4.5% |
| Mixed Unicode | 138.1 | 179.0 | 114.9 | -22.8% |

Each three-app run used ten 16 MiB samples per workload, first Terminal, Ghostty, Kitty and then the reverse order. The tables average the two medians. The one-minute load averages were 3.34 and 4.32 for the base run, 2.77 and 3.40 for the candidate run and 3.13–3.49 across the paired runs. All 16 app launches exited naturally. The runner found no surviving child processes.

The [benchmark](../../docs/benchmarking.md) measures alternate-screen PTY throughput up to an ordered cursor reply. It excludes scrollback retention. Display smoothness and keyboard latency need separate measurements. All apps used 100 × 30 cells and Obel Mono 14, with native pixel extents of 900 × 630 for Terminal, 800 × 540 for Ghostty and 900 × 540 for Kitty.

## Reproduction

For each commit, build the optimized diagnostic app in an isolated checkout. Set `label` to `baseline` or `candidate`. Run the commands sequentially with the same power and display settings.

```sh
just diagnostic-build
ditto dist/Terminal.app "target/$label.app"
BENCH_BYTES=16777216 BENCH_RUNS=10 target/native/dev compare-terminals "reports/throughput-2026-12-11/$label"
```

With both frozen bundles available, run the two direct comparisons.

```sh
BENCH_FIRST=baseline BENCH_BYTES=16777216 BENCH_RUNS=15 target/native/dev compare-terminal-apps reports/throughput-2026-12-11/pair1 target/baseline.app target/candidate.app
BENCH_FIRST=candidate BENCH_BYTES=16777216 BENCH_RUNS=15 target/native/dev compare-terminal-apps reports/throughput-2026-12-11/pair2 target/baseline.app target/candidate.app
```

| Build or source | Executable SHA-256 |
| --- | --- |
| Base `5834631bb3e4fd9692ec5029f19dd25cf83dddaf` | `6786ece96a789e2adeb20e02e82dd0e4ada3a2bd57e6b96008248ae8e0dce6ae` |
| Candidate `5b09d095d7e225a3b496a379886b3484ab23bb90` | `bc86de56b35c67506dc3966bf623b8b3cb8ad90a6223079ad7a095e496062f01` |
| Ghostty 1.4.0 | `4b30ac9b049cdf9eb75b6d8c7764856c2b882de97c688dce8a1b80916b55271b` |
| Kitty 0.45.0 | `0b85adb20794ce8f9c2393d21bd2459af49c0f624824a53e2ae536399c3f1f37` |
| Three-app driver | `fea221df7dc59de890e2d1849958d3386c2c32185ee2f4087fefe37d678d7f9e` |

## Headless parser check

A temporary Swift Testing case fed an alternate screen with 250 different RGB and indexed colors, row numbers and status strings. Each sample fed just under 32 MiB in repeated batches. These are median input MiB/s over seven samples. The same test ran on the base and on the parser source used in the candidate, before removing the measurement case. The whole-app benchmark above is repeatable using the repository tools.

| Sequence following each span | Base | Reset change only | Both changes |
| --- | ---: | ---: | ---: |
| `CSI 0 m` | 154.4 | 162.5 | 168.4 |
| `CSI m` | 148.1 | 157.0 | 162.3 |
| `CSI 39 m` | 158.4 | 159.1 | 165.7 |
| `CSI 0;1 m` | 161.9 | 161.6 | 167.6 |

An initial test fixture stopped at a pending repeat command. I corrected it to drain pending work before taking these measurements. The headless command was `just unit-test --filter sgrCompatibility --filter csiScratchReuseEquivalence --filter reviewThroughput`. The three temporary test executables had these SHA-256 hashes in table order.

```text
610dd082c44bfe6b30bee3799a786844f55696485cec26a369753a5e52dd9d9e
b837a8cf9c739de695295ae4fcfe2de7eec7e0bf03ee05bbe9e4a7f07ae3282a
a5c9489c5cb429c934a0d50238ddecead244324c8b70d788b4945abeb2313581
```

## Correctness checks

All 64 selected tests passed on `5b09d09` with `just unit-test --filter EmulatorTests --filter TerminalSemanticRegressionTests --filter TerminalBoundaryRegressionTests --filter TerminalPromptClearOracleTests --filter TerminalFuzzTests`. These cover the shortcut and streaming parser on both sides of the field-length, parameter-count and total-length limits, plus the previous glyph's style after a reset.

`just test` passed on the same commit. It reported 129 developer tests, 593 app tests, and 1 and 19 tests in the two graphics checks. Four optional app tests were skipped, covering the Codex mouse probe, key latency, native tabs and a large reflow measurement. The PTY checks passed.
