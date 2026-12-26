# Working in this repository

Several agents (Claude Code, Codex) and Helge work here at the same time, on
one machine. These rules exist because sessions have broken each other's
builds, moved branches under each other, mixed uncommitted work, and once took
the machine down. The incidents behind them are in
[docs/agent-coordination.md](docs/agent-coordination.md).

## Before you start

Run `git worktree list` and `git status`. Know which checkouts exist, which
branch each is on, and whether something is already uncommitted where you are
about to work. Changes you did not make belong to someone else: leave them
alone and tell Helge.

## Where the work goes

**Commit to `main` and push.** That is the default for almost everything:
fixes, features, tests, tooling, documentation. Commit each verified step and
push it. Do not open a branch because the work "needs a build" or "might take
a while"; Helge does not want to see branches for ordinary work.

A branch is the exception. Make one only when:

- Helge asks for a branch or a pull request, or
- the work stays broken for more than a day and must be shared before it
  works.

When there is one: name it `feat/…`, `fix/…`, `perf/…`, `docs/…` or
`chore/…`, rebase onto `main` and fast-forward when it is done, then delete
it locally and on the remote in the same step. `archive/…` branches are kept
on purpose.

Before you push to `main`: the tests that cover the change pass, and
`just test` passes for anything beyond a small, self-contained change. Pull
with `git pull --rebase` first if `main` has moved. Never force-push `main`.
Tags and releases happen only on request. See Release credentials below.

## Checkouts

- **Main checkout** (`/Users/helge/code/terminal`): stays on `main`. Edit and
  commit here when the change needs no build. Never run `git switch`,
  `git checkout <branch>`, `git checkout -b`, `git stash` or `git reset`
  there: every other session in that checkout moves with you.
- **A second checkout to build and test in**, when the main checkout is in
  use or the work needs a build and test cycle. It is a scratch copy of
  `main`, not a branch:

  ```shell
  git worktree add --detach ../terminal-<topic> main
  # work, test, commit, then:
  git pull --rebase origin main && git push origin HEAD:main
  ```

  Put it beside the repository (`~/code/terminal-<topic>`). Codex's own
  `~/.codex/worktrees/` is fine too. Never under `/tmp` or `/private/tmp`: a
  reboot erases them. Remove it when the work is pushed, and run
  `git worktree prune`.
- **One writer per checkout.** Do not edit, build or test in a checkout
  another session is using. Do not `stash`, `restore`, `checkout --` or
  `reset` files you did not change.
- Commit each verified step as you go. Uncommitted work has no protection
  from a crash or from another session.

## Builds, tests and the machine

- `target/` and `dist/` belong to one checkout. Never run two builds or test
  runs in the same checkout, and do not edit sources there while your own
  build or test run is going: the compiler stops with "was modified during
  the build" and the run is void. To keep working during a long run, test a
  committed tip in a second worktree.
- **One heavy job at a time on the machine**, across all sessions. Heavy
  means `just test` (about 6 minutes from a clean checkout), `just check`,
  a release build, a fuzzer, or a benchmark. Check `uptime` first and wait
  if the load is high.
  Run parallel shards three at a time, not ten. On 2026-11-10 the full suite
  and a ten-process fuzzer together forced a hard reset.
- **Windows and focus.** Smoke tests and benchmarks open app windows, and
  some need focus. Run one at a time, say so before you start, and use the
  app's `--background` flag for diagnostic runs. Stop only processes you
  started, by PID.
- **Helge's own terminal is off limits.** Do not rebuild, replace, signal or
  script the installed app (`~/Applications/Helge Terminal.app`) or any
  instance you did not launch. `just install` runs only when he asks.
- **Measure a frozen bundle.** Copy `dist/Terminal.app` before measuring and
  record the commit and the executable's hash. A bundle another session can
  rebuild is not a measurement target.
- Test and smoke runs write to ignored `reports/`. Before committing evidence,
  follow [reports/README.md](reports/README.md): retain a compact dated summary
  with the tested commit, commands, results and artifact identity; force-add
  only the selected evidence files.
- Worktrees cost disk. Remove yours when the work is pushed or abandoned;
  `just clean` removes a checkout's build outputs.

## Building

One toolchain everywhere, on this machine, in CI and for releases: the
swift.org Swift 6.4.4 compiler over the SDK of Xcode 26.3, the newest Xcode
that runs on this Mac's macOS 15. Locally `TOOLCHAINS` in `~/.zshenv` selects
Swift; check it with `xcrun swift --version`. CI installs it through
`.github/actions/swift-toolchain`. Change both together.

`Package.swift` is unconditional (Swift tools 6.1) and declares the embedding
libraries, launcher, app, developer tool, and test suites together. Exported
consumer products do not depend on `TerminalApp`, `dev`, `Sparkle`, or test
targets, so SwiftPM prunes them from consumer graphs automatically. Internal
test instrumentation is gated behind the opt-in `TestHooks` package trait
(disabled by default); do not reintroduce `TERMINAL_DEVELOPMENT` or
`TERMINAL_TEST_HOOKS` environment branching in `Package.swift`.
`just build` runs `swift build` through
`dev bundle`, which then adds what a package cannot make: the icon, the
Metal library, the terminfo database, the bundle layout and the signature.
A new source file needs no registration; each target takes every file under
its directory.

The sources are five Swift targets, each importing the ones before it:
`TerminalEngine` (emulator and text), `TerminalHost` (PTY session and
transports), `TerminalUI` (AppKit, UIKit, and SwiftUI views plus the Metal
renderer), `TerminalFonts` (optional bundled monospace fonts and Nerd Font
symbols), and `TerminalApp` in `Sources/Terminal` (windows, panes, settings,
automation, and smoke tests). Put new code in the lowest target that can hold
it; the four library targets must not read preferences, the app delegate, or
`Bundle.main`. A declaration another target needs is `package`. `public` is the
interface other apps embed, described in [docs/embedding.md](docs/embedding.md)
and the four `.docc` catalogs: add to it on purpose, and keep
`docs/embedding.md`, the DocC catalogs, and `Examples/Embedding` in sync.

## Tests

Tests are Swift Testing suites, built once by `Package.swift` and run by
`just unit-test` (part of `just test`): `Tests/TerminalTests` for the app,
`Tests/DevTests` for the developer tool. Run some
with `just unit-test --filter SuiteName`. A new test goes into a suite there,
with `#expect` and `#require`; do not add test programs with their own
`main`. Tests wait with `await TestEnvironment.wait`, never by spinning the
run loop, and a suite that touches process-wide state is `.serialized`.

## Tooling

New developer tooling is written in Swift, as a subcommand of the compiled
tool in `tools/Dev/`, and called from a `justfile` recipe. No new Ruby,
Python or shell runners.

## When you finish

Say which commit the work is at and whether it is pushed to `main`, which
tests ran and at which commit, and what is still uncommitted or unverified.

# Release credentials

For notarization or signing-credential changes, read [docs/releasing.md](docs/releasing.md).
Save credentials and recovery details in Helge's **Personal** 1Password vault
before using new or changed credentials for notarization. Verify the stored
secrets by reading them back; shared certificate backups may be referenced.

## Release notes

Before tagging a release or running the release workflow manually, write and
commit nonempty UTF-8 Markdown notes in `release-notes/X.Y.Z.md`, matching
`CFBundleShortVersionString`. Describe user-visible changes with short headings
and bullets. The release publisher uses this file for both Sparkle’s embedded
changelog and the GitHub release body; release validation requires it. Keep
notes for published versions unchanged, and add a new file for each version.
Read [docs/releasing.md](docs/releasing.md) when preparing a release.
