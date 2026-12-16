# Terminal identity and terminfo

`Resources/Terminal/Terminal.terminfo` is the project-owned description of the output
sequences Terminal implements today. The build compiles it with `tic -x` into
`Terminal.app/Contents/Resources/terminfo`, and `just test` verifies the
compiled bundle, exact `tput` expansions, and a replay of representative
expanded strings through `dev terminfo-smoke`.

This source is intentionally standalone rather than `use=xterm-256color`.
ncurses terminfo entries are declarations of an emulator's programming
interface, and `use=` would silently inherit features such as OSC 52 clipboard,
cursor-style extensions, title stack, and dynamic colors that this entry has
not been audited to declare. `tic` compiles source into the database read by terminfo clients
([`tic(1)`](https://invisible-island.net/ncurses/man/tic.1m.html));
[`infocmp(1)`](https://invisible-island.net/ncurses/man/infocmp.1m.html) is used
to inspect that compiled result.

## Advertised surface

| Capability group | Entry policy | Evidence in the emulator |
| --- | --- | --- |
| Cursor movement, tabs, margins, erase, character/line insert/delete and scroll | Advertised | `TerminalEmulator.swift` handles the CSI/ESC sequences emitted by the entry. |
| 256 indexed colors and advertised SGR styles (bold, dim, conceal, reverse, underline) | Advertised | `setaf`/`setab` use standard xterm-compatible ANSI/256-color SGR; `Renderer.swift` visibly applies each listed style. Blink renders, but the entry does not advertise it until the expansion and replay test covers it. |
| Alternate screen, application cursor/keypad | Advertised | `?1049`, `?1`, `ESC =`, and `ESC >` map to owned screen/input modes. |
| DEC line drawing and supported keys | Advertised | `acsc` matches the DEC graphics mapping; key strings match `TerminalInputEncoder.swift`. |
| Italics, OSC 52 writes (`Ms`), cursor styles (`Ss`/`Se`), styled and colored underlines (`Smulx`/`Setulc`), synchronized output (`Sync`) | Advertised (`Ms` and the capitalized ones are `tic -x` extensions) | `dev terminfo-smoke` checks each expansion with `tput`; the SGR parser accepts the colon form `Setulc` emits. OSC 52 writes follow the [clipboard policy](osc52-clipboard.md); reads answer empty. Primary device attributes list OSC 52 as extension 52. |
| Audible/visual bell, window operations, title-stack, dynamic color allocation | Not advertised | The entry declares only capabilities its test covers. The emulator implements a visual bell, the title stack and dynamic colors; they have not been audited into the entry. |
| Direct-color terminfo extension | Not advertised as `RGB` | RGB SGR rendering works and `COLORTERM=truecolor` is exported, but `colors#256` remains the stable terminfo promise until direct-color ncurses behavior is tested across supported client versions. XTGETTCAP does answer `RGB` and `Tc`; only the compiled entry withholds them. |

The SGR sequences use the same 256-color forms documented by
[xterm's control-sequence reference](https://invisible-island.net/xterm/ctlseqs/ctlseqs.html).
The direct-color extension is intentionally separate: ncurses documents `RGB`
as an extension used for direct color ([terminfo source notes](https://invisible-island.net/xterm/terminfo-contents.html)), so it is not a safe synonym for
ordinary 256-color support.

## TERM decision

The spawned shell continues to receive `TERM=xterm-256color`,
`COLORTERM=truecolor`, and `TERM_PROGRAM=HelgeTerminal`. This is deliberate:
the compiled entry lives in the app bundle, but an SSH server receives `TERM`
and normally cannot see that bundle's `TERMINFO` directory. Publishing
`TERM=helge-terminal` now would make ordinary remote sessions fail unless users
install the entry remotely.

ncurses searches a `TERMINFO` location before standard database locations
([`tic(1)` search order](https://invisible-island.net/ncurses/man/tic.1m.html)).
Therefore a future custom-TERM switch requires all of the following:

1. Install the compiled entry in a discoverable local path and provide a clear,
   supported remote-install mechanism.
2. Exercise the entry with supported local and SSH clients, including ncurses
   versions that may not recognize extensions.
3. Re-audit every newly advertised sequence and add it to the expansion/replay
   test before changing `Spawn.c`.

Until then, `xterm-256color` is the explicit compatibility fallback from spec
section 8.4, while the bundled entry provides an honest, version-controlled
capability contract for packaging and future installation.

## XTGETTCAP

A program can ask the terminal itself, which also works over SSH. XTGETTCAP
(`DCS + q name ST`) answers the key strings for the current cursor-key mode,
`TN`, `Co`/`colors`, `RGB`/`Tc`, and the output capabilities listed in
`TerminalQueries.output`, with the entry's exact strings.
`TerminalProtocolDiscoveryTests` compiles the entry and compares every one.
