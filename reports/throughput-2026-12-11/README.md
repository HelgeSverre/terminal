# Parsing text styles: PTY throughput

Measured on 11 December 2026 on an Apple M2 Max, macOS 15.6 (24G84), on AC power. The only production change is how the emulator handles complete SGR sequences: it recognizes the two common reset forms directly and scans the other fields one at a time. Split sequences, overlong values and colon syntax still go through the streaming parser.

## Result

ANSI truecolor throughput rose **6.2%**. The other three workloads changed by at most 1.1%.

| Workload | Base MiB/s | Candidate MiB/s | Change |
| --- | ---: | ---: | ---: |
| Short ASCII lines | 274.9 | 275.3 | +0.2% |
| Long ASCII lines | 319.2 | 322.7 | +1.1% |
| ANSI truecolor | 183.7 | 195.1 | +6.2% |
| Mixed Unicode | 146.3 | 146.3 | 0.0% |

Each number is the mean of two trial medians, one with the base launched first and one with the candidate first. Each trial used 15 samples of 16 MiB per workload. One-minute load averages were 3.13–3.49. The [benchmark](../../docs/benchmarking.md) measures alternate-screen PTY throughput at 100 × 30 cells, Obel Mono 14; it excludes scrollback retention.

## Reproduction

Build each commit with `just diagnostic-build` in an isolated checkout, then freeze it with `ditto dist/Terminal.app target/<label>.app`.

```sh
BENCH_FIRST=baseline BENCH_BYTES=16777216 BENCH_RUNS=15 target/native/dev compare-terminal-apps reports/throughput-2026-12-11/pair1 target/baseline.app target/candidate.app
BENCH_FIRST=candidate BENCH_BYTES=16777216 BENCH_RUNS=15 target/native/dev compare-terminal-apps reports/throughput-2026-12-11/pair2 target/baseline.app target/candidate.app
```

| Build | Executable SHA-256 |
| --- | --- |
| Base `5834631` | `6786ece96a789e2adeb20e02e82dd0e4ada3a2bd57e6b96008248ae8e0dce6ae` |
| Candidate `5b09d09` (PR #22 head) | `bc86de56b35c67506dc3966bf623b8b3cb8ad90a6223079ad7a095e496062f01` |

## Correctness

`just test` passed on `5b09d09`: 129 developer tests, 593 app tests, and 1 and 19 tests in the two graphics checks; four optional app tests were skipped (Codex mouse probe, key latency, native tabs, large reflow measurement). The parser's limit cases are covered by `EmulatorTests`, `TerminalSemanticRegressionTests`, `TerminalBoundaryRegressionTests`, `TerminalPromptClearOracleTests` and `TerminalFuzzTests`.
