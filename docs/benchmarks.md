<!-- Written by `just benchmarks` from reports/benchmarks-2026-12-29. Do not edit it: run the command again. -->
# Benchmarks

Measured on 29 December 2026 at commit `29fe836`, against the latest release of each reference terminal. In 22 measurements Helge Terminal is ahead of every other terminal in 6, tied with the best of them in 6 and behind the best in 10.

| Measured | Measurement | Helge Terminal | Best other terminal | Standing |
| --- | --- | ---: | ---: | --- |
| PTY throughput | Short ASCII lines | 258 MiB/s | Ghostty, 285 MiB/s | Behind, 0.91× |
| PTY throughput | Long ASCII lines | 304 MiB/s | Ghostty, 305 MiB/s | Tied, 1.00× |
| PTY throughput | ANSI truecolor | 194 MiB/s | Ghostty, 201 MiB/s | Tied, 0.97× |
| PTY throughput | Mixed Unicode | 174 MiB/s | Ghostty, 185 MiB/s | Behind, 0.94× |
| Scrollback, redraw load and memory | Scrollback flood | 127 MiB/s | Ghostty, 117 MiB/s | Ahead, 1.08× |
| Scrollback, redraw load and memory | Processor use at 60 redraws a second | 4.33 % of one core | Ghostty, 2.83 % of one core | Behind, 0.65× |
| Scrollback, redraw load and memory | Memory, idle | 75.5 MiB | Alacritty, 78.4 MiB | Tied, 1.04× |
| Scrollback, redraw load and memory | Memory, 50000 lines of history | 96.1 MiB | WezTerm, 135 MiB | Ahead, 1.41× |
| Scrollback, redraw load and memory | Memory, after clearing the history | 97.2 MiB | Ghostty, 117 MiB | Ahead, 1.20× |
| Startup | Launch to a window on screen | 172 ms | Alacritty, 192 ms | Ahead, 1.12× |
| Startup | Launch to the first reply to a program | 154 ms | Ghostty, 144 ms | Behind, 0.93× |
| Quitting | Quit to the window gone | 42.8 ms | Ghostty, 6.34 ms | Behind, 0.15× |
| Quitting | Quit to the process gone | 50.9 ms | WezTerm, 17.2 ms | Behind, 0.34× |
| Key to program | Idle, median | 1.09 ms | Apple Terminal, 1.24 ms | Ahead, 1.13× |
| Key to program | Idle, 95th percentile | 4.26 ms | WezTerm, 3.93 ms | Behind, 0.92× |
| Key to program | During an output flood, median | 1.72 ms | Ghostty, 0.55 ms | Behind, 0.32× |
| Key to program | During an output flood, 95th percentile | 3.34 ms | Alacritty, 3.23 ms | Tied, 0.96× |
| Key to screen, scrolling and resizing | Key to screen, median | 11.5 ms | Kitty, 9.98 ms | Behind, 0.87× |
| Key to screen, scrolling and resizing | Key to screen, 95th percentile | 21.1 ms | Ghostty, 16.2 ms | Behind, 0.76× |
| Key to screen, scrolling and resizing | Distinct frames while scrolling | 120 frames/s | Ghostty, 120 frames/s | Tied, 1.00× |
| Key to screen, scrolling and resizing | Frame interval while scrolling, 95th percentile | 9.63 ms | Alacritty, 9.82 ms | Tied, 1.02× |
| Key to screen, scrolling and resizing | Resize with 50,000 wrapped lines, median | 24.6 ms | Ghostty, 41.7 ms | Ahead, 1.69× |

The factor is how many times better Helge Terminal does than the best other terminal in that row: more throughput or frames, or less time, processor use or memory. A factor within 5% of 1 is a tie. Every measurement of the run is on this page; each section says what its numbers leave out and how busy the machine was.

## PTY throughput

A program inside each terminal writes 16.0 MiB of one kind of text to an alternate screen of 100 × 30 cells and waits for the reply to a cursor-position query, which arrives once the terminal has parsed all of it. Each number is the mean of two trial medians over 10 samples, one trial per launch order (`dev compare-terminals`). The alternate screen keeps no history, and frames shown per second are not measured.

| Measurement | Helge Terminal | Ghostty | Kitty |
| --- | ---: | ---: | ---: |
| Short ASCII lines (MiB/s) | 258 | **285** | 141 |
| Long ASCII lines (MiB/s) | 304 | **305** | 155 |
| ANSI truecolor (MiB/s) | 194 | **201** | 108 |
| Mixed Unicode (MiB/s) | 174 | **185** | 120 |

The best number in each row is bold. The one-minute load average was 5.05 before these measurements and 3.89 after them.

## Scrollback, redraw load and memory

One program per terminal, on a 160 × 48 primary screen with 50000 lines of history (`dev compare-workloads`). It floods styled, mixed-script lines into the scrollback five times, redraws parts of the screen 60 times a second for six seconds, then prints 50000 lines and clears them. Processor time and resident memory are those of the terminal's main process as `ps` reports them; helper processes and memory on the GPU are not counted.

| Measurement | Helge Terminal | Ghostty | Kitty | Alacritty | WezTerm | iTerm2 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Scrollback flood (MiB/s) | **127** | 117 | 92.0 | 102 | 37.7 | 3.95 |
| Processor use at 60 redraws a second (% of one core) | 4.33 | **2.83** | 3.33 | 4.00 | 5.50 | 20.6 |
| Memory, idle (MiB) | **75.5** | 107 | 125 | 78.4 | 94.1 | 180 |
| Memory, 50000 lines of history (MiB) | **96.1** | 190 | 376 | 287 | 135 | 284 |
| Memory, after clearing the history (MiB) | **97.2** | 117 | 132 | 177 | 150 | 286 |

The best number in each row is bold. The one-minute load average was 3.89 before these measurements and 4.35 after them.

## Startup

A new instance of each terminal is launched from its executable 10 times, in rotating order; the first launch of each is left out and the median of the rest is shown (`dev compare-startup`). The reply is the answer to a cursor-position query asked by a program the terminal was told to run, so it is measured only for terminals that take a command. The first launch after a restart is not measured.

| Measurement | Helge Terminal | Ghostty | Kitty | Alacritty | WezTerm | iTerm2 | Apple Terminal |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Launch to a window on screen (ms) | **172** | 202 | 543 | 192 | 211 | 574 | 237 |
| Launch to the first reply to a program (ms) | 154 | **144** | 536 | 189 | 145 | not measured | not measured |

The best number in each row is bold. The one-minute load average was 4.35 before these measurements and 4.43 after them.

## Quitting

Each terminal runs its default shell for 1.5 seconds and is then asked to quit the way Command-Q does. The median of 5 quits is shown (`dev compare-shutdown`).

| Measurement | Helge Terminal | Ghostty | Kitty | Alacritty | WezTerm | iTerm2 | Apple Terminal |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Quit to the window gone (ms) | 42.8 | **6.34** | 49.1 | 21.3 | 12.2 | 63.5 | 107 |
| Quit to the process gone (ms) | 50.9 | 19.2 | 56.7 | 28.3 | **17.2** | 67.1 | 110 |

The best number in each row is bold. The one-minute load average was 4.43 before these measurements and 3.68 after them.

## Key to program

A key event is posted to the terminal and timed until a program inside it reads the byte, over 100 keys: with the program idle, and while it floods the terminal with output (`dev compare-input-latency`). The keyboard and the display are not part of it.

| Measurement | Helge Terminal | Ghostty | Kitty | Alacritty | WezTerm | iTerm2 | Apple Terminal |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Idle, median (ms) | **1.09** | 1.52 | 1.32 | 1.54 | 1.35 | 2.58 | 1.24 |
| Idle, 95th percentile (ms) | 4.26 | 4.48 | 4.17 | 4.44 | **3.93** | 5.37 | 4.46 |
| During an output flood, median (ms) | 1.72 | **0.55** | 2.80 | 1.04 | 1.84 | 62.9 | 53.6 |
| During an output flood, 95th percentile (ms) | 3.34 | 3.33 | 10.9 | **3.23** | 4.00 | 98.3 | 62.4 |

The best number in each row is bold. The one-minute load average was 3.68 before these measurements and 3.15 after them.

## Key to screen, scrolling and resizing

A key event is posted and timed until a screen capture at 240 frames a second shows the change; 50,000 lines are scrolled with the wheel while distinct frames are counted; and a window holding 50,000 wrapped lines is resized and timed until the terminal answers again (`dev compare-interactive`). The capture adds its own delay to every terminal alike.

| Measurement | Helge Terminal | Ghostty | Kitty | Alacritty | WezTerm | iTerm2 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Key to screen, median (ms) | 11.5 | 10.4 | **9.98** | 11.1 | 29.7 | 17.4 |
| Key to screen, 95th percentile (ms) | 21.1 | **16.2** | 16.3 | 28.3 | 36.1 | 31.6 |
| Distinct frames while scrolling (frames/s) | 120 | **120** | 85.0 | 119 | 40.2 | 77.0 |
| Frame interval while scrolling, 95th percentile (ms) | **9.63** | 10.2 | 19.4 | 9.82 | 27.9 | 16.7 |
| Resize with 50,000 wrapped lines, median (ms) | **24.6** | 41.7 | 164 | 45.1 | 185 | not measured |

The best number in each row is bold. The one-minute load average was 3.15 before these measurements and 4.35 after them.

## Versions and machine

| Terminal | Version measured | Latest release |
| --- | --- | --- |
| Helge Terminal | commit `29fe836`, diagnostic build | the commit this page was written at |
| Ghostty | 1.4.0 | 1.4.0 |
| Kitty | 0.51.1 | 0.51.1 |
| Alacritty | 0.17.0 | 0.17.0 |
| WezTerm | 20240203-110809-5046fc22 | 20240203-110809-5046fc22 |
| iTerm2 | 3.7.11 | 3.7.11 |
| Apple Terminal | 2.14 | comes with macOS |

The latest release is the version in [Homebrew's cask index](https://formulae.brew.sh/cask/) when the run started; the run stops before measuring when an installed terminal is older. The executable measured has SHA-256 `98791ee23d3d553bbb592deac0d7fcb919ec81e79cee86c9dc99652799b39068`.

Apple M2 Max, Version 15.6 (Build 24G84). Now drawing from 'AC Power'. Every terminal is started as a separate instance with settings written for the run; instances and settings the user has are left alone. The result files are in [reports/benchmarks-2026-12-29](../reports/benchmarks-2026-12-29).

## Measuring again

```shell
just benchmarks
```

This builds the diagnostic bundle, checks the versions, runs every comparison and rewrites this page. It opens and closes terminal windows for about a quarter of an hour and wants a machine doing nothing else. [Performance measurements](benchmarking.md) describes each runner and its limits at length, and holds the earlier reports.
