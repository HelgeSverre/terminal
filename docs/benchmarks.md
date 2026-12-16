<!-- Written by `just benchmarks` from reports/benchmarks-2026-12-16. Do not edit it: run the command again. -->
# Benchmarks

Measured on 16 December 2026 at commit `5c09b13`, against the latest release of each reference terminal. In 22 measurements Helge Terminal is ahead of every other terminal in 10, tied with the best of them in 3 and behind the best in 9.

| Measured | Measurement | Helge Terminal | Best other terminal | Standing |
| --- | --- | ---: | ---: | --- |
| PTY throughput | Short ASCII lines | 251 MiB/s | Ghostty, 284 MiB/s | Behind, 0.88× |
| PTY throughput | Long ASCII lines | 273 MiB/s | Ghostty, 298 MiB/s | Behind, 0.92× |
| PTY throughput | ANSI truecolor | 190 MiB/s | Ghostty, 201 MiB/s | Behind, 0.95× |
| PTY throughput | Mixed Unicode | 174 MiB/s | Ghostty, 188 MiB/s | Behind, 0.92× |
| Scrollback, redraw load and memory | Scrollback flood | 125 MiB/s | Ghostty, 111 MiB/s | Ahead, 1.13× |
| Scrollback, redraw load and memory | Processor use at 60 redraws a second | 0.67 % of one core | Alacritty, 0.17 % of one core | Behind, 0.25× |
| Scrollback, redraw load and memory | Memory, idle | 74.3 MiB | Alacritty, 77.6 MiB | Tied, 1.05× |
| Scrollback, redraw load and memory | Memory, 50000 lines of history | 95.4 MiB | WezTerm, 135 MiB | Ahead, 1.41× |
| Scrollback, redraw load and memory | Memory, after clearing the history | 95.6 MiB | Ghostty, 115 MiB | Ahead, 1.20× |
| Startup | Launch to a window on screen | 157 ms | Ghostty, 188 ms | Ahead, 1.20× |
| Startup | Launch to the first reply to a program | 137 ms | Ghostty, 151 ms | Ahead, 1.10× |
| Quitting | Quit to the window gone | 14.4 ms | Ghostty, 7.84 ms | Behind, 0.54× |
| Quitting | Quit to the process gone | 16.1 ms | Ghostty, 20.6 ms | Ahead, 1.29× |
| Key to program | Idle, median | 0.73 ms | Kitty, 0.68 ms | Behind, 0.93× |
| Key to program | Idle, 95th percentile | 2.70 ms | Kitty, 2.98 ms | Ahead, 1.10× |
| Key to program | During an output flood, median | 0.55 ms | Ghostty, 0.61 ms | Ahead, 1.11× |
| Key to program | During an output flood, 95th percentile | 2.71 ms | Ghostty, 3.14 ms | Ahead, 1.16× |
| Key to screen, scrolling and resizing | Key to screen, median | 7.54 ms | Alacritty, 7.89 ms | Tied, 1.05× |
| Key to screen, scrolling and resizing | Key to screen, 95th percentile | 15.5 ms | Alacritty, 12.0 ms | Behind, 0.77× |
| Key to screen, scrolling and resizing | Distinct frames while scrolling | 117 frames/s | Ghostty, 120 frames/s | Tied, 0.98× |
| Key to screen, scrolling and resizing | Frame interval while scrolling, 95th percentile | 12.9 ms | Ghostty, 10.3 ms | Behind, 0.80× |
| Key to screen, scrolling and resizing | Resize with 50,000 wrapped lines, median | 23.0 ms | Alacritty, 36.1 ms | Ahead, 1.57× |

The factor is how many times better Helge Terminal does than the best other terminal in that row: more throughput or frames, or less time, processor use or memory. A factor within 5% of 1 is a tie. Every measurement of the run is on this page; each section says what its numbers leave out and how busy the machine was.

## PTY throughput

A program inside each terminal writes 16.0 MiB of one kind of text to an alternate screen of 100 × 30 cells and waits for the reply to a cursor-position query, which arrives once the terminal has parsed all of it. Each number is the mean of two trial medians over 10 samples, one trial per launch order (`dev compare-terminals`). The alternate screen keeps no history, and frames shown per second are not measured.

| Measurement | Helge Terminal | Ghostty | Kitty |
| --- | ---: | ---: | ---: |
| Short ASCII lines (MiB/s) | 251 | **284** | 133 |
| Long ASCII lines (MiB/s) | 273 | **298** | 150 |
| ANSI truecolor (MiB/s) | 190 | **201** | 106 |
| Mixed Unicode (MiB/s) | 174 | **188** | 120 |

The best number in each row is bold. The one-minute load average was 3.32 before these measurements and 4.38 after them.

## Scrollback, redraw load and memory

One program per terminal, on a 160 × 48 primary screen with 50000 lines of history (`dev compare-workloads`). It floods styled, mixed-script lines into the scrollback five times, redraws parts of the screen 60 times a second for six seconds, then prints 50000 lines and clears them. Processor time and resident memory are those of the terminal's main process as `ps` reports them; helper processes and memory on the GPU are not counted.

| Measurement | Helge Terminal | Ghostty | Kitty | Alacritty | WezTerm | iTerm2 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Scrollback flood (MiB/s) | **125** | 111 | 83.1 | 104 | 37.3 | 3.21 |
| Processor use at 60 redraws a second (% of one core) | 0.67 | 2.83 | 0.33 | **0.17** | 7.99 | 21.3 |
| Memory, idle (MiB) | **74.3** | 109 | 126 | 77.6 | 90.7 | 188 |
| Memory, 50000 lines of history (MiB) | **95.4** | 188 | 375 | 284 | 135 | 298 |
| Memory, after clearing the history (MiB) | **95.6** | 115 | 131 | 196 | 151 | 299 |

The best number in each row is bold. The one-minute load average was 4.38 before these measurements and 18.2 after them.

## Startup

A new instance of each terminal is launched from its executable 10 times, in rotating order; the first launch of each is left out and the median of the rest is shown (`dev compare-startup`). The reply is the answer to a cursor-position query asked by a program the terminal was told to run, so it is measured only for terminals that take a command. The first launch after a restart is not measured.

| Measurement | Helge Terminal | Ghostty | Kitty | iTerm2 | Apple Terminal |
| --- | ---: | ---: | ---: | ---: | ---: |
| Launch to a window on screen (ms) | **157** | 188 | 539 | 582 | 211 |
| Launch to the first reply to a program (ms) | **137** | 151 | 534 | not measured | not measured |

The best number in each row is bold. The one-minute load average was 18.2 before these measurements and 15.5 after them.

## Quitting

Each terminal runs its default shell for 1.5 seconds and is then asked to quit the way Command-Q does. The median of 5 quits is shown (`dev compare-shutdown`).

| Measurement | Helge Terminal | Ghostty | Kitty | iTerm2 | Apple Terminal |
| --- | ---: | ---: | ---: | ---: | ---: |
| Quit to the window gone (ms) | 14.4 | **7.84** | 45.7 | 42.6 | 108 |
| Quit to the process gone (ms) | **16.1** | 20.6 | 48.9 | 54.7 | 111 |

The best number in each row is bold. The one-minute load average was 15.5 before these measurements and 13.2 after them.

## Key to program

A key event is posted to the terminal and timed until a program inside it reads the byte, over 100 keys: with the program idle, and while it floods the terminal with output (`dev compare-input-latency`). The keyboard and the display are not part of it.

| Measurement | Helge Terminal | Ghostty | Kitty | iTerm2 | Apple Terminal |
| --- | ---: | ---: | ---: | ---: | ---: |
| Idle, median (ms) | 0.73 | 1.51 | **0.68** | 1.74 | 1.00 |
| Idle, 95th percentile (ms) | **2.70** | 4.55 | 2.98 | 4.84 | 4.29 |
| During an output flood, median (ms) | **0.55** | 0.61 | not measured | 35.0 | 12.8 |
| During an output flood, 95th percentile (ms) | **2.71** | 3.14 | not measured | 99.0 | 47.2 |

The best number in each row is bold. Not measured: Kitty (kitty dropped 101 posted keys and took 0). The one-minute load average was 13.2 before these measurements and 13.4 after them.

## Key to screen, scrolling and resizing

A key event is posted and timed until a screen capture at 240 frames a second shows the change; 50,000 lines are scrolled with the wheel while distinct frames are counted; and a window holding 50,000 wrapped lines is resized and timed until the terminal answers again (`dev compare-interactive`). The capture adds its own delay to every terminal alike.

| Measurement | Helge Terminal | Ghostty | Kitty | Alacritty | WezTerm | iTerm2 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Key to screen, median (ms) | **7.54** | 10.3 | 14.1 | 7.89 | not measured | 16.7 |
| Key to screen, 95th percentile (ms) | 15.5 | 25.5 | 44.6 | **12.0** | not measured | 126 |
| Distinct frames while scrolling (frames/s) | 117 | **120** | 87.8 | 115 | 29.8 | 70.0 |
| Frame interval while scrolling, 95th percentile (ms) | 12.9 | **10.3** | 19.1 | 11.1 | 35.5 | 16.5 |
| Resize with 50,000 wrapped lines, median (ms) | **23.0** | 51.7 | 133 | 36.1 | 186 | not measured |

The best number in each row is bold. The one-minute load average was 13.4 before these measurements and 13.3 after them.

## Versions and machine

| Terminal | Version measured | Latest release |
| --- | --- | --- |
| Helge Terminal | commit `5c09b13`, diagnostic build | the commit this page was written at |
| Ghostty | 1.4.0 | 1.4.0 |
| Kitty | 0.51.1 | 0.51.1 |
| Alacritty | 0.17.0 | 0.17.0 |
| WezTerm | 20240203-110809-5046fc22 | 20240203-110809-5046fc22 |
| iTerm2 | 3.7.10 | 3.7.10 |
| Apple Terminal | 2.14 | comes with macOS |

The latest release is the version in [Homebrew's cask index](https://formulae.brew.sh/cask/) when the run started; the run stops before measuring when an installed terminal is older. The executable measured has SHA-256 `ce69889823d3186965b970a9f076e060fcce2fccc506691cc241c89cd3ebac95`.

Apple M2 Max, Version 15.6 (Build 24G84). Now drawing from 'AC Power'. Every terminal is started as a separate instance with settings written for the run; instances and settings the user has are left alone. The result files are in [reports/benchmarks-2026-12-16](../reports/benchmarks-2026-12-16).

## Measuring again

```shell
just benchmarks
```

This builds the diagnostic bundle, checks the versions, runs every comparison and rewrites this page. It opens and closes terminal windows for about a quarter of an hour and wants a machine doing nothing else. [Performance measurements](benchmarking.md) describes each runner and its limits at length, and holds the earlier reports.
