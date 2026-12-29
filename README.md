# Terminal

[![CI](https://github.com/HelgeSverre/terminal/actions/workflows/ci.yml/badge.svg)](https://github.com/HelgeSverre/terminal/actions/workflows/ci.yml)
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-111113)
![Apple silicon and Intel](https://img.shields.io/badge/Apple%20silicon-and%20Intel-facc15)
![Swift and Metal](https://img.shields.io/badge/Swift-Metal-222326)

A macOS terminal with Swift emulation, AppKit windows, and Metal rendering.
Split panes, run terminal applications, and display images (Kitty, Sixel, and iTerm2) in a minimal
window with bundled Obel Mono. Runs on Apple silicon and Intel Macs with macOS 14 or later.

The emulator, session host, and Metal view are also published as Swift 6 libraries
for macOS 14+ and iOS 17+ (`TerminalEngine`, `TerminalHost`, `TerminalUI`, and
optional `TerminalFonts`), and `TerminalEngine` compiles to WebAssembly as
[`@helgesverre/terminal-wasm`](Packages/terminal-wasm) for browsers, Web Workers,
and Node.js.

See [Embed in another app](#embed-in-another-app),
[the embedding guide](docs/embedding.md), and
[the WebAssembly guide](docs/wasm.md).

![Terminal showing colored file listings and source changes](assets/screenshots/overview.png)

## Install

```shell
brew install --cask helgesverre/tap/helge-terminal
open -a "Helge Terminal"
```

Homebrew installs the published release to `/Applications/Helge Terminal.app` by default.
The package is listed on [tap.helgesver.re](https://tap.helgesver.re/).

## Embed in another app

Add the package to a macOS 14+ (AppKit or SwiftUI) or iOS 17+ (UIKit or SwiftUI
over a custom `TerminalTransport`) target. All four library targets compile in
the Swift 6 language mode. SwiftPM prunes the app target, developer tools, tests,
and Sparkle from consumer dependency graphs automatically.

```swift
// Package.swift
dependencies: [
  .package(url: "https://github.com/HelgeSverre/terminal", from: "0.8.0"),
],
targets: [
  .executableTarget(
    name: "MyApp",
    dependencies: [
      .product(name: "TerminalUI", package: "terminal"),
      .product(name: "TerminalHost", package: "terminal"),
      // Optional: ~7.4 MB of bundled monospace fonts + Nerd Font symbols.
      // .product(name: "TerminalFonts", package: "terminal"),
    ]),
]
```

| Product | Purpose |
| --- | --- |
| `TerminalUI` | `TerminalCanvasView` (AppKit and UIKit), `TerminalView` (SwiftUI), `TerminalRendering`, `ClipboardAccess`, `TerminalEditMenu`, and `TerminalFindBar`. Embeds Metal shader source and defaults to system Menlo. |
| `TerminalHost` | `TerminalSession`, `LaunchSpec` (macOS), `TerminalTransport` and `TerminalConnection`, shell integration scripts, OSC 133 and custom OSC hooks, search, and downloads. Re-exports `TerminalEngine`. |
| `TerminalEngine` | `HeadlessTerminal`: pure-Swift VT emulator, reflow, selection, search, and protocol encoding with no window or process dependencies. |
| `TerminalFonts` | Optional font pack (`Obel Mono`, `JetBrains Mono`, `Fira Code`, `Hack`, `IBM Plex Mono`, and Symbols Nerd Font Mono). |
| `TerminalLauncher` | Optional helper executable for launching child processes from a separate process. |

Call `TerminalFontPack.register()` at launch when opting into `TerminalFonts`
(it avoids the `TerminalUI.TerminalFonts` name collision).

Each [GitHub release](https://github.com/HelgeSverre/terminal/releases/latest)
also attaches signed universal macOS XCFrameworks
(`HelgeTerminal-SDK-<version>.xcframework.zip`).

See [the embedding guide](docs/embedding.md) for API usage, concurrency rules,
XCFramework integration, and SwiftUI and iOS details, and
[`Examples/Embedding`](Examples/Embedding) for three complete Swift 6 host apps
(`EmbeddingExample`, `ReplayExample`, and `SwiftUIExample`).

### WebAssembly (npm and CDN)

Run `TerminalEngine` in browsers, Web Workers, or Node.js via
[`@helgesverre/terminal-wasm`](Packages/terminal-wasm):

```shell
npm install @helgesverre/terminal-wasm
```

Or import directly from [jsDelivr](https://www.jsdelivr.com/) or
[esm.sh](https://esm.sh/) with no build step (served with edge Brotli
compression and `application/wasm`):

```html
<script type="module">
  import { WasmTerminalModule } from "https://cdn.jsdelivr.net/npm/@helgesverre/terminal-wasm@0.8.3/dist/index.js";
  import { TerminalCanvasView } from "https://cdn.jsdelivr.net/npm/@helgesverre/terminal-wasm@0.8.3/dist/canvas.js";

  const mod = await WasmTerminalModule.load();
  const term = mod.createTerminal(80, 24);
</script>
```

See [the WebAssembly & CDN guide](docs/wasm.md#using-from-a-cdn-zero-build-step)
for standalone HTML, esm.sh, import map, Web Worker, and self-hosting examples.

## Build from source

Install Xcode with its Metal compiler and [just](https://github.com/casey/just).
CI and releases use Xcode 26.3 with the [Swift 6.4.4](https://www.swift.org/install/macos/)
toolchain. Build and open a development instance:

```shell
just dev
```

To install your local build:

```shell
just install  # Build an optimized app in ~/Applications/Helge Terminal.app
just open
```

Quit the installed app before replacing it. `just reinstall` builds and replaces
it; `just uninstall` removes the app and preserves preferences.

## Everyday use

New panes inherit the active shell's working directory. Settings covers the
starting folder, font, scrollback, input, profiles, shortcuts, and colors; see
[desktop controls](docs/desktop-controls.md). Obel Mono's regular, bold, and italic faces are bundled; Symbols
Nerd Font Mono fills missing icon glyphs.

| Action | Shortcut |
| --- | --- |
| New window / tab | ⌘N / ⌘T |
| Select tab 1–8 / last tab | ⌘1–8 / ⌘9 |
| Previous / next tab (wraps) | ⌥⌘← / ⌥⌘→ |
| Split right / below | ⌘D / ⇧⌘D |
| Close pane | ⌘W |
| Clear screen and scrollback | ⌘K |
| Find in scrollback | ⌘F |
| Next / previous match | Return / ⇧Return, or ⌘G / ⇧⌘G |
| Close the find bar | Esc |
| Increase / decrease font size | ⌘+ / ⌘− |
| Move to the start / end of the shell line | ⌘← / ⌘→ |

With the configured zsh bindings, ⌘→ also accepts an autosuggestion at the end of
the line. Hold Cmd over a URL to underline it, then Cmd-click to open it. Scroll
back to read earlier output; typing returns to the live screen.

The terminal handles Unicode text, true color, mouse reporting, OSC 8 links,
clipboard requests (OSC 52 and OSC 5522), desktop notifications, and images
(Kitty graphics, Sixel and iTerm2). Accessibility exposes pane text, ranges,
selections, and links. AppleScript can send text, manage panes, read the
screen, and update settings.

See [usage and shortcuts](docs/usage.md) and [automation](docs/automation.md) for
behavior, commands, and limits.

## Panes

![Three panes displaying a file tree, Swift source, and a diff](assets/screenshots/panes.png)

These are captures of the app rendering public sample files. Capture commands
and fixtures are documented with the [screenshots](assets/screenshots/README.md).

## Architecture

Each pane owns a session and a Metal layer. A serial session queue orders PTY
input, output, resizing, and terminal mutations. Immutable snapshots carry the
result to the AppKit view.

```mermaid
flowchart LR
  Input["Keyboard, IME<br/>mouse, paste"] --> Canvas[AppKit canvas]
  Canvas -->|Input and resize| Session[Session queue]
  Process[Shell or program] -->|PTY output| Reader[Shared PTY reader]
  Reader -->|Ordered deliveries| Session
  Session -->|Input, replies, resize| Process
  Session --> Emulator["VT parser<br/>document and history"]
  Emulator --> Snapshot[Immutable snapshot]
  Snapshot --> Canvas
  Canvas --> Renderer["Metal renderer<br/>glyph atlas"]
  Canvas --> AX["Accessibility<br/>text and ranges"]
```

| Owner | Responsibility |
| --- | --- |
| [Window and pane tree](Sources/Terminal/TerminalWindow.swift) | Windows, tabs, splits, focus, and minimum sizes |
| [Pane presentation](Sources/Terminal/PanePresentation.swift) | Pane headers, colors, and inactive dimming |
| [Pane drag](Sources/Terminal/PaneDrag.swift) | Grab handle, drop highlight, and the drag that moves a pane within its window |
| [Pane color palette](Sources/Terminal/PaneColorPalette.swift) | Swatch grid and hex entry shared by the pane popover and Settings |
| [Canvas](Sources/TerminalUI/Canvas.swift) | Native input, selection, geometry, and accessibility |
| [Session](Sources/TerminalHost/TerminalSession.swift) | Child process, PTY transport, ordering, and snapshot publication |
| [Emulation](Sources/TerminalEngine/Emulation) | VT parsing, screens, history, reflow, and graphics state |
| [Rendering](Sources/TerminalUI/Renderer.swift) | Drawable scheduling, glyph residency, and Metal commands |

Panes share the renderer service and glyph budget. CoreText rasterizes glyphs;
Metal draws cells and images. A small C launcher handles process setup.

The emulator, session host, view, and optional font pack are separate package
targets that another app can embed; see
[Embed in another app](#embed-in-another-app) and
[the embedding guide](docs/embedding.md). Design rationale is recorded in
[decisions](docs/decisions.md). The [runtime guide](docs/architecture.md)
explains ownership and resize ordering; the [glossary](GLOSSARY.md) defines
project terms.

## Development

`just build` produces an incremental development bundle at `dist/Terminal.app`.
`just release-build` uses whole-module optimization and excludes test and diagnostic
entry points. `just diagnostic-build` uses the same optimization with those entry
points enabled for benchmarks. These build commands do not launch
the app.

| Command | Purpose |
| --- | --- |
| `just test` | Headless emulation, PTY, session, and workflow tests |
| `just check` | Tests plus local native UI and pane layout smoke checks |
| `just tui-stress files` | Real Files output while splitting and resizing |
| `just tui-stress codex` | Real Codex UI with a fixed local streaming provider |
| `just glyph-smoke` | Nerd Font glyphs through the PTY, rasterizer, and Metal |
| `just lint` / `just fmt` | Check source syntax / format handwritten Swift |
| `just wasm-demo` / `just wasm-check` | Serve the browser Wasm demo / verify Wasm size budgets and exports |
| `just debug` / `just logs` | Launch LLDB / stream native logs |
| `just release` | Sign, notarize, and package the app ZIP |

The integration tests also need fish, Neovim, tmux, and fzf:

```shell
brew install just fish neovim tmux fzf
just test
```

The headless gate builds optimized test products once in `target/swiftpm/testing`,
then assembles its test-enabled app bundle and reuses the same emulator in the
terminfo and PTY probes. Phase timings and per-test XML reports are written to
`reports/test-timing`. The test cache preserves timestamps only for tracked files
whose contents match the build receipt; edited files still rebuild normally.

CI runs four jobs side by side on every push to `main`, and all must pass:

| Job | Runs |
| --- | --- |
| Headless tests | `just test`, then verifies the app bundle |
| Release build | `just release-build` for arm64, ad-hoc signed; the release workflow builds the universal app |
| Protocol conformance | `just esctest`, `just embedding-check`, and `just docc-check` |
| WebAssembly | Linux `TerminalWasm` build, link-map bloat guard, `wasm-opt -O3`, and `@helgesverre/terminal-wasm` smoke test |

The sanitizer fuzzer (`just fuzz SECONDS`) runs locally only.

GUI diagnostics open disposable windows and clean up their child processes.
The real-workload stress commands need Accessibility, Screen Recording, and
brief exclusive keyboard/mouse access. [Recorded results](reports/real-tui-pane-stress/README.md)
state what those checks verify. Hosted CI uses the headless suite and the
[documented virtual-GPU policy](docs/qualification.md).

Run `just` for the full command list. Packaging requires Developer ID identities
and notarization credentials; see [release setup and recovery](docs/releasing.md).
The bundle identifier is `no.helgesverre.terminal`.

## Documentation

| Guide | Contents |
| --- | --- |
| [Usage](docs/usage.md) | Shell editing, selection, settings, and shortcuts |
| [Automation](docs/automation.md) | Accessibility and AppleScript commands |
| [Architecture](docs/architecture.md) | Runtime ownership, presentation, and resize flow |
| [Embedding](docs/embedding.md) | Embed the terminal via SwiftPM or XCFrameworks, SwiftUI and iOS, hooks, and `Examples/Embedding` |
| [WebAssembly](docs/wasm.md) | Run `TerminalEngine` in browsers, Web Workers, and Node.js (`@helgesverre/terminal-wasm`), build guardrails, CDN/npm distribution, and Wasm benchmarks |
| [Specification](docs/spec.md) | Behavioral requirements and state-machine invariants |
| [Benchmarks](docs/benchmarks.md) | The latest measurements against Ghostty, Kitty, Alacritty, WezTerm, iTerm2 and Apple Terminal |
| [Performance measurements](docs/benchmarking.md) | How each comparison is run, its limits, and the earlier reports |
| [Terminal compatibility](docs/terminfo.md) | Bundled capabilities and parser coverage |
| [Protocol coverage](docs/protocol-coverage.md) · [conformance](docs/conformance.md) | Image, input and query protocols, their tests and limits; esctest and fuzzing |
| [Desktop controls](docs/desktop-controls.md) | Profiles, shortcuts, themes, cursor, Option keys and pane commands |
| [Search](docs/search.md) | Find options, the bounded regex dialect and headless search |
| [Session handoff](docs/session-handoff.md) | Relaunch or update the app while its programs keep running |
| [Qualification](docs/qualification.md) | CI, distribution, platform, and SSH validation boundaries |
| [Input and accessibility validation](docs/native-input-accessibility-validation.md) | Manual checks for input methods and VoiceOver |
| [Clipboard protocol](docs/osc52-clipboard.md) | OSC 52 behavior and policy |
| [Fonts](Sources/TerminalFonts/Resources/Fonts/README.md) | Font sources and licenses |

## License

The code is released under the [MIT License](LICENSE). The bundled fonts and
the code derived from other projects keep their own licenses; see
[Fonts](Sources/TerminalFonts/Resources/Fonts/README.md) and the
[third-party notices](Resources/Terminal/THIRD_PARTY_NOTICES.md).
