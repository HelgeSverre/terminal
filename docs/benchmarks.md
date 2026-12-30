<!-- Written by `just benchmarks` from reports/benchmarks-2026-12-30. Do not edit it: run the command again. -->
# Benchmarks

Measured on 30 December 2026 at commit `a5048e2`, against the latest release of each reference terminal. In 22 measurements Helge Terminal is ahead of every other terminal in 5, tied with the best of them in 3 and behind the best in 14.

| Measured | Measurement | Helge Terminal | Best other terminal | Standing |
| --- | --- | ---: | ---: | --- |
| PTY throughput | Short ASCII lines | 196 MiB/s | Ghostty, 240 MiB/s | Behind, 0.82× |
| PTY throughput | Long ASCII lines | 285 MiB/s | Ghostty, 254 MiB/s | Ahead, 1.12× |
| PTY throughput | ANSI truecolor | 188 MiB/s | Ghostty, 200 MiB/s | Behind, 0.94× |
| PTY throughput | Mixed Unicode | 167 MiB/s | Ghostty, 184 MiB/s | Behind, 0.91× |
| Scrollback, redraw load and memory | Scrollback flood | 130 MiB/s | Ghostty, 115 MiB/s | Ahead, 1.13× |
| Scrollback, redraw load and memory | Processor use at 60 redraws a second | 4.00 % of one core | Ghostty, 2.50 % of one core | Behind, 0.63× |
| Scrollback, redraw load and memory | Memory, idle | 77.0 MiB | Alacritty, 78.5 MiB | Tied, 1.02× |
| Scrollback, redraw load and memory | Memory, 50000 lines of history | 176 MiB | WezTerm, 135 MiB | Behind, 0.77× |
| Scrollback, redraw load and memory | Memory, after clearing the history | 136 MiB | Ghostty, 117 MiB | Behind, 0.86× |
| Startup | Launch to a window on screen | 211 ms | Witty, 190 ms | Behind, 0.90× |
| Startup | Launch to the first reply to a program | 186 ms | Witty, 98.8 ms | Behind, 0.53× |
| Quitting | Quit to the window gone | 31.3 ms | WezTerm, 9.56 ms | Behind, 0.31× |
| Quitting | Quit to the process gone | 35.0 ms | WezTerm, 18.1 ms | Behind, 0.52× |
| Key to program | Idle, median | 1.06 ms | Witty, 0.80 ms | Behind, 0.75× |
| Key to program | Idle, 95th percentile | 2.92 ms | Kitty, 3.18 ms | Ahead, 1.09× |
| Key to program | During an output flood, median | 0.69 ms | Ghostty, 0.58 ms | Behind, 0.84× |
| Key to program | During an output flood, 95th percentile | 2.77 ms | Ghostty, 3.01 ms | Ahead, 1.09× |
| Key to screen, scrolling and resizing | Key to screen, median | 15.4 ms | Alacritty, 9.39 ms | Behind, 0.61× |
| Key to screen, scrolling and resizing | Key to screen, 95th percentile | 21.3 ms | Alacritty, 14.7 ms | Behind, 0.69× |
| Key to screen, scrolling and resizing | Distinct frames while scrolling | 119 frames/s | Ghostty, 120 frames/s | Tied, 1.00× |
| Key to screen, scrolling and resizing | Frame interval while scrolling, 95th percentile | 10.5 ms | Ghostty, 10.4 ms | Tied, 0.99× |
| Key to screen, scrolling and resizing | Resize with 50,000 wrapped lines, median | 6.93 ms | Alacritty, 39.9 ms | Ahead, 5.76× |

The factor is how many times better Helge Terminal does than the best other terminal in that row: more throughput or frames, or less time, processor use or memory. A factor within 5% of 1 is a tie. Every measurement of the run is on this page; each section says what its numbers leave out and how busy the machine was.

## PTY throughput

A program inside each terminal writes 16.0 MiB of one kind of text to an alternate screen of 100 × 30 cells and waits for the reply to a cursor-position query, which arrives once the terminal has parsed all of it. Each number is the mean of two trial medians over 10 samples, one trial per launch order (`dev compare-terminals`). The alternate screen keeps no history, and frames shown per second are not measured.

| Measurement | Helge Terminal | Ghostty | Witty | Kitty |
| --- | ---: | ---: | ---: | ---: |
| Short ASCII lines (MiB/s) | 196 | **240** | 111 | 151 |
| Long ASCII lines (MiB/s) | **285** | 254 | 129 | 170 |
| ANSI truecolor (MiB/s) | 188 | **200** | 98.0 | 109 |
| Mixed Unicode (MiB/s) | 167 | **184** | 35.7 | 121 |

The best number in each row is bold. The one-minute load average was 8.15 before these measurements and 5.53 after them.

## Scrollback, redraw load and memory

One program per terminal, on a 160 × 48 primary screen with 50000 lines of history (`dev compare-workloads`). It floods styled, mixed-script lines into the scrollback five times, redraws parts of the screen 60 times a second for six seconds, then prints 50000 lines and clears them. Processor time and resident memory are those of the terminal's main process as `ps` reports them; helper processes and memory on the GPU are not counted.

| Measurement | Helge Terminal | Ghostty | Witty | Kitty | Alacritty | WezTerm | iTerm2 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Scrollback flood (MiB/s) | **130** | 115 | 40.8 | 90.9 | 107 | 38.3 | 3.91 |
| Processor use at 60 redraws a second (% of one core) | 4.00 | **2.50** | 4.67 | 3.16 | 3.66 | 6.49 | 20.7 |
| Memory, idle (MiB) | **77.0** | 107 | 137 | 126 | 78.5 | 91.2 | 157 |
| Memory, 50000 lines of history (MiB) | 176 | 190 | 151 | 379 | 289 | **135** | 256 |
| Memory, after clearing the history (MiB) | 136 | **117** | 148 | 135 | 164 | 148 | 257 |

The best number in each row is bold. The one-minute load average was 5.53 before these measurements and 3.74 after them.

## Startup

A new instance of each terminal is launched from its executable 10 times, in rotating order; the first launch of each is left out and the median of the rest is shown (`dev compare-startup`). The reply is the answer to a cursor-position query asked by a program the terminal was told to run, so it is measured only for terminals that take a command. The first launch after a restart is not measured.

| Measurement | Helge Terminal | Ghostty | Witty | Kitty | Alacritty | WezTerm | iTerm2 | Apple Terminal |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Launch to a window on screen (ms) | 211 | 222 | **190** | 550 | 210 | 216 | 595 | 250 |
| Launch to the first reply to a program (ms) | 186 | 174 | **98.8** | 545 | 207 | 153 | not measured | not measured |

The best number in each row is bold. The one-minute load average was 3.74 before these measurements and 3.07 after them.

## Quitting

Each terminal runs its default shell for 1.5 seconds and is then asked to quit the way Command-Q does. The median of 5 quits is shown (`dev compare-shutdown`).

| Measurement | Helge Terminal | Ghostty | Witty | Kitty | Alacritty | WezTerm | iTerm2 | Apple Terminal |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Quit to the window gone (ms) | 31.3 | 11.8 | 24.4 | 35.7 | 23.6 | **9.56** | 63.1 | 111 |
| Quit to the process gone (ms) | 35.0 | 27.7 | 32.2 | 60.9 | 33.6 | **18.1** | 68.8 | 114 |

The best number in each row is bold. The one-minute load average was 3.07 before these measurements and 7.32 after them.

## Key to program

A key event is posted to the terminal and timed until a program inside it reads the byte, over 100 keys: with the program idle, and while it floods the terminal with output (`dev compare-input-latency`). The keyboard and the display are not part of it.

| Measurement | Helge Terminal | Ghostty | Witty | Kitty | Alacritty | WezTerm | iTerm2 | Apple Terminal |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Idle, median (ms) | 1.06 | 1.12 | **0.80** | 0.95 | 1.17 | 1.32 | 2.01 | 1.31 |
| Idle, 95th percentile (ms) | **2.92** | 3.59 | 3.51 | 3.18 | 3.71 | 4.08 | 5.68 | 4.86 |
| During an output flood, median (ms) | 0.69 | **0.58** | 2.71 | 3.98 | 0.80 | 1.67 | 34.8 | 52.1 |
| During an output flood, 95th percentile (ms) | **2.77** | 3.01 | 8.27 | 10.6 | 3.07 | 4.13 | 97.6 | 63.8 |

The best number in each row is bold. The one-minute load average was 7.32 before these measurements and 6.73 after them.

## Key to screen, scrolling and resizing

A key event is posted and timed until a screen capture at 240 frames a second shows the change; 50,000 lines are scrolled with the wheel while distinct frames are counted; and a window holding 50,000 wrapped lines is resized and timed until the terminal answers again (`dev compare-interactive`). The capture adds its own delay to every terminal alike.

| Measurement | Helge Terminal | Ghostty | Witty | Kitty | Alacritty | WezTerm | iTerm2 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Key to screen, median (ms) | 15.4 | 11.3 | 15.9 | 10.2 | **9.39** | 31.5 | 17.5 |
| Key to screen, 95th percentile (ms) | 21.3 | 24.5 | 19.0 | 18.2 | **14.7** | 33.5 | 27.1 |
| Distinct frames while scrolling (frames/s) | 119 | **120** | 40.0 | 87.8 | 0.25 | 0.25 | 77.5 |
| Frame interval while scrolling, 95th percentile (ms) | 10.5 | **10.4** | 33.2 | 18.9 | not measured | not measured | 16.9 |
| Resize with 50,000 wrapped lines, median (ms) | **6.93** | 47.9 | not measured | 137 | 39.9 | 182 | not measured |

The best number in each row is bold. The one-minute load average was 6.73 before these measurements and 5.80 after them.

## Versions and machine

| Terminal | Version measured | Latest release |
| --- | --- | --- |
| Helge Terminal | commit `a5048e2`, diagnostic build | the commit this page was written at |
| Ghostty | 1.4.0 | 1.4.0 |
| Witty | 0.0.13 | not checked: no cask |
| Kitty | 0.51.1 | 0.51.1 |
| Alacritty | 0.17.0 | 0.17.0 |
| WezTerm | 20240203-110809-5046fc22 | 20240203-110809-5046fc22 |
| iTerm2 | 3.7.11 | 3.7.11 |
| Apple Terminal | 2.14 | comes with macOS |

The latest release is the version in [Homebrew's cask index](https://formulae.brew.sh/cask/) when the run started; the run stops before measuring when an installed terminal is older. The executable measured has SHA-256 `c98642a643f701ddbc31011291c5b1f896103a4ca378f683362c2b3819d2c978`.

Apple M2 Max, Version 15.6 (Build 24G84). Now drawing from 'AC Power'. Every terminal is started as a separate instance with settings written for the run; instances and settings the user has are left alone. The result files are in [reports/benchmarks-2026-12-30](../reports/benchmarks-2026-12-30).

## Measuring again

```shell
just benchmarks
```

This builds the diagnostic bundle, checks the versions, runs every comparison and rewrites this page. It opens and closes terminal windows for about a quarter of an hour and wants a machine doing nothing else. [Performance measurements](benchmarking.md) describes each runner and its limits at length, and holds the earlier reports.
