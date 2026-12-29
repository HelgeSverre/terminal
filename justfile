# Native macOS terminal.
set shell := ["bash", "-euo", "pipefail", "-c"]
set positional-arguments

export TERMINAL_PROJECT_ROOT := justfile_directory()

# The test suites run optimized, with testing enabled so they can reach
# internal declarations, and one at a time: several hold process-wide state.
swift_test := "swift test --traits TestHooks --scratch-path target/swiftpm/testing -c debug -Xswiftc -O --jobs 3 --no-parallel --disable-xctest"

# Standalone probes use the C ABI directly. Keep the public HeadlessTerminal
# wrapper in its SwiftPM module: combining it with its C exports in one
# optimized ASan executable triggers Swift serialized-linkage errors.
emulator_sources := "-package-name terminal -I Sources/TerminalInterop/include Sources/TerminalEngine/Terminal*.swift Sources/TerminalEngine/Text/*.swift Sources/TerminalEngine/Emulation/*.swift"
esctest_commit := "2798f12"

[private]
default:
    @just --list --unsorted

# ── build ─────────────────────────────────────────────────────────────

# Build development app bundle
[group('build')]
@build: _dev
    target/native/dev bundle development

# Build optimized release bundle
[group('build')]
@release-build: _dev
    target/native/dev bundle release

# Build optimized bundle with diagnostics
[group('build')]
@diagnostic-build: _dev
    target/native/dev bundle diagnostic

# Remove build outputs and stray modules
[group('build')]
clean:
    rm -rf target dist .build Examples/iOSCheck/.build-xc
    rm -f Terminal-*.abi.json Terminal-*.swiftdoc Terminal-*.swiftmodule Terminal-*.swiftsourceinfo

# ── run ───────────────────────────────────────────────────────────────

# Launch a separate dev instance
[group('run')]
@dev *args: build
    open -n "$TERMINAL_PROJECT_ROOT/dist/Terminal.app" --args "$@"

# Run dev build under LLDB
[group('run')]
@debug: build
    lldb -- "$TERMINAL_PROJECT_ROOT/dist/Terminal.app/Contents/MacOS/Terminal"

# Stream app logs
[group('run')]
logs:
    /usr/bin/log stream --info --style compact --predicate 'process == "Terminal"'

# Run interactive feature-check TUI
[group('run')]
@feature-check: build _dev
    open -n "$TERMINAL_PROJECT_ROOT/dist/Terminal.app" --args --execute "$TERMINAL_PROJECT_ROOT/target/native/dev" feature-check --interactive

# Preview Sparkle changelog
[group('run')]
@update-preview: _dev
    target/native/dev update-preview

# Rehearse a local Sparkle update
[group('run')]
@update-rehearsal *args: _dev
    target/native/dev update-rehearsal "$@"

# Build optimized TerminalEngine for WebAssembly (wasm-opt -O3 + bloat guard)
[group('build')]
@wasm-build *args: _dev
    target/native/dev wasm-demo --build-only "$@"

# Build and serve the interactive WebAssembly browser demo (with optional local PTY)
[group('run')]
@wasm-demo *args: _dev
    target/native/dev wasm-demo "$@"

[private]
glyphs: build
    dist/Terminal.app/Contents/MacOS/Terminal --font-catalog "$PWD/reports/font-glyphs.txt"
    open -n "$PWD/dist/Terminal.app" --args --execute /bin/cat "$PWD/reports/font-glyphs.txt"

[private]
@replay columns="80" rows="24": _terminfo-probe
    target/swiftpm/testing/debug/TerminfoProbe "$1" "$2"

# ── install ───────────────────────────────────────────────────────────

# Install to ~/Applications
[group('install')]
install: release-build
    just _distribution install

# Remove installed app (keeps settings)
[group('install')]
uninstall:
    just _distribution uninstall

# Rebuild and replace installed app
[group('install')]
reinstall: install

# Open installed app
[group('install')]
@open:
    open "$HOME/Applications/Helge Terminal.app"

# ── check ─────────────────────────────────────────────────────────────

# Format hand-written Swift
[group('check')]
fmt: _dev
    target/native/dev sources format

# Check source graph and Swift syntax
[group('check')]
@lint: _dev
    target/native/dev sources check

# Verify Wasm build, bloat guard, size budget, and runtime exports
[group('check')]
@wasm-check *args: _dev
    target/native/dev wasm-demo --check "$@"

# Assemble and verify the @helgesverre/terminal-wasm npm package and release archive
[group('release')]
@wasm-package *args: _dev
    target/native/dev wasm-package "$@"

# Verify bundle plist, terminfo, and signature
[group('check')]
verify: build _verify-bundle

# Run headless tests and GUI smokes
[group('check')]
check: test smoke pane-lifecycle-smoke startup-grid-smoke close-smoke selection-smoke resize-smoke intense-resize-smoke pane-drag-stress

# Regenerate Unicode width tables
[group('check')]
unicode-width *args: _dev
    target/native/dev unicode-width {{args}}

# ── test ──────────────────────────────────────────────────────────────

# Run all headless test suites
[group('test')]
@test: _test-build
    target/swiftpm/testing/debug/dev test

# Run Swift Testing suites (e.g. --filter Name)
[group('test')]
@unit-test *arguments:
    {{swift_test}} {{arguments}}

# Run concurrency tests under Thread Sanitizer
[group('test')]
@tsan-test *arguments:
    swift test --sanitize=thread --traits TestHooks --scratch-path target/swiftpm/tsan -c debug --jobs 3 --no-parallel --disable-xctest --filter ConcurrencySanitizerTests {{arguments}}

# Run developer tooling tests
[group('test')]
@workflow-tests: _test-build
    {{swift_test}} --filter DevTests
    TERMINAL_TEST_PRODUCTS="$PWD/target/swiftpm/testing/debug" just _workflow-tools

# Test terminfo capabilities
[group('test')]
terminfo-test: build _terminfo-test

# Run GPU glyph and Metal tests
[group('test')]
glyph-rendering-tests: _test-build
    target/swiftpm/testing/debug/dev bundle testing "$PWD/target/swiftpm/testing/debug"
    just _glyph-rendering-tests

# Run esctest2 conformance suite
[group('test')]
esctest *options: _esctest-build
    target/native/esctest target/esctest2 Tests/Conformance/esctest-known-good.txt reports/esctest.json {{options}}

# Run iOS simulator check (Examples/iOSCheck)
[group('test')]
ios-check device="iPhone 16":
    cd Examples/iOSCheck && xcodebuild test -quiet -scheme iOSCheck-Package -destination "platform=iOS Simulator,name={{device}}" -derivedDataPath .build-xc

# Verify SDK consumer graph and examples
[group('test')]
embedding-check *arguments: _dev
    target/native/dev embedding-check {{arguments}}

# Validate DocC catalogs for library targets
[group('test')]
docc-check:
    #!/usr/bin/env bash
    set -euo pipefail
    shopt -s nullglob
    sg_dir="$TERMINAL_PROJECT_ROOT/target/docc-check/symbolgraph"
    graphs_dir="$TERMINAL_PROJECT_ROOT/target/docc-check/graphs"
    out_dir="$TERMINAL_PROJECT_ROOT/target/docc-check/out"
    rm -rf "$sg_dir" "$graphs_dir" "$out_dir"
    mkdir -p "$sg_dir" "$graphs_dir" "$out_dir"
    for module in TerminalEngine TerminalHost TerminalUI TerminalFonts; do
      swift build --target "$module" --scratch-path target/swiftpm/docc --jobs 3 \
        -Xswiftc -emit-symbol-graph \
        -Xswiftc -emit-symbol-graph-dir -Xswiftc "$sg_dir" \
        -Xswiftc -symbol-graph-minimum-access-level -Xswiftc public
    done
    for module in TerminalEngine TerminalHost TerminalUI TerminalFonts; do
      mkdir -p "$graphs_dir/$module"
      matches=("$sg_dir/$module.symbols.json" "$sg_dir/$module@"*.symbols.json)
      if (( ${#matches[@]} == 0 )); then
        echo "Missing symbol graph for $module in $sg_dir" >&2
        exit 1
      fi
      cp "${matches[@]}" "$graphs_dir/$module/"
      bundle_id="no.helgesverre.terminal.$(echo "$module" | tr '[:upper:]' '[:lower:]')"
      xcrun docc convert "Sources/$module/$module.docc" \
        --fallback-display-name "$module" \
        --fallback-bundle-identifier "$bundle_id" \
        --fallback-bundle-version "0.8.0" \
        --additional-symbol-graph-dir "$graphs_dir/$module" \
        --output-dir "$out_dir/$module.doccarchive" \
        --warnings-as-errors
    done

# Fuzz emulator under ASan (heavy)
[group('test')]
fuzz seconds="60" seed="": _fuzz-build
    target/native/fuzz {{seconds}} {{seed}}

[private]
esctest-update: _esctest-build
    target/native/esctest target/esctest2 Tests/Conformance/esctest-known-good.txt reports/esctest.json --update

[private]
fuzz-replay seed: _fuzz-build
    target/native/fuzz replay {{seed}}

[private]
metal-upload-probe:
    mkdir -p target/native
    xcrun swiftc -swift-version 6 -parse-as-library Tests/Programs/MetalUploadProbe.swift -framework Metal -o target/native/metal-upload-probe
    target/native/metal-upload-probe

# ── smoke ─────────────────────────────────────────────────────────────

# Core GUI smoke: PTY, IME, splits, Metal
[group('smoke')]
smoke: build (_native-smoke "normal")

# Split, close, resize, and focus panes
[group('smoke')]
pane-lifecycle-smoke: build (_native-smoke "pane-lifecycle")

# Mouse selection and clipboard copy
[group('smoke')]
selection-smoke: build _dev
    target/native/dev selection-smoke

# Divider and window resize smoke
[group('smoke')]
resize-smoke: build _dev
    target/native/dev native-smoke resize

# Closing last window exits app and children
[group('smoke')]
close-smoke: build _dev
    target/native/dev close-smoke

# Accessibility tree smoke
[group('smoke')]
accessibility-smoke: build _dev
    target/native/dev accessibility-smoke

# AppleScript automation smoke
[group('smoke')]
automation-smoke: build _dev
    target/native/dev applescript-smoke

# Launch Services and command-file smoke
[group('smoke')]
@terminal-file-smoke: build
    target/native/dev terminal-file-smoke

# Stress installed copy with Files or Codex
[group('smoke')]
tui-stress workload="files": _dev
    target/native/dev tui-stress --installed --workload "$1"

[private]
editing-smoke: build (_native-smoke "editing")

[private]
startup-grid-smoke: build _dev
    target/native/dev startup-grid-smoke dist/Terminal.app reports/startup-grid.json

[private]
intense-resize-smoke: build _dev
    target/native/dev native-smoke intense-resize

[private]
pane-drag-stress: build _dev
    target/native/dev native-smoke pane-drag-stress

[private]
automation-consent: build _dev
    TERMINAL_AUTOMATION_REQUEST_CONSENT=1 TERMINAL_AUTOMATION_PREFLIGHT_ONLY=1 target/native/dev applescript-smoke

[private]
glyph-smoke: build (_native-smoke "glyph")
    dist/Terminal.app/Contents/MacOS/Terminal --font-catalog "$PWD/reports/font-glyphs.txt"

[private]
atlas-smoke: build (_native-smoke "atlas")

[private]
atlas-budget-smoke: build (_native-smoke "atlas-budget")

[private]
idle: build (_native-smoke "idle")

[private]
tui-stress-prepare: _dev
    target/native/dev tui-stress --prepare

[private]
gallery-overview: build _dev
    target/native/dev gallery overview

[private]
gallery-panes: build _dev
    target/native/dev gallery panes

# ── bench ─────────────────────────────────────────────────────────────

# Run all terminal benchmarks and update docs
[group('bench')]
@benchmarks output="": diagnostic-build _dev
    target/native/dev benchmarks "${1:-reports/benchmarks-$(date +%Y-%m-%d)}"

# Flood app and time every rendered frame
[group('bench')]
@stress-render output *args: diagnostic-build _dev
    target/native/dev render-stress dist/Terminal.app "$@"

# Compare Unicode width scores via ucs-detect
[group('bench')]
@compare-unicode *args: build _dev
    target/native/dev compare-unicode dist/Terminal.app "${1:-reports/unicode-comparison}" "${2:-30}"

# Benchmark TerminalWasm.wasm against ghostty-web, @wterm/ghostty, and @xterm/headless
[group('bench')]
@benchmark-wasm *args: _dev
    target/native/dev compare-wasm "$@"

[private]
@benchmarks-page report: _dev
    target/native/dev benchmarks-page "$1"

[private]
@benchmark-terminals output="reports/terminal-comparison": diagnostic-build _dev
    target/native/dev compare-terminals "$1"

[private]
@benchmark-workloads output="reports/workload-comparison": diagnostic-build _dev
    target/native/dev compare-workloads "$1"

[private]
@benchmark-interactive output="reports/interactive-comparison": diagnostic-build _dev
    target/native/dev compare-interactive "$1"

[private]
@benchmark-startup output="reports/startup-comparison" rounds="10": diagnostic-build _dev
    target/native/dev compare-startup dist/Terminal.app "$1" "$2"

[private]
@benchmark-visible-startup output="reports/visible-startup-comparison" rounds="10": diagnostic-build _dev
    target/native/dev compare-visible-startup dist/Terminal.app "$1" "$2"

[private]
@benchmark-input-latency output="reports/input-latency-comparison" keys="100": diagnostic-build _dev
    target/native/dev compare-input-latency dist/Terminal.app "$1" "$2"

[private]
@benchmark-shutdown output="reports/shutdown-comparison" rounds="5": diagnostic-build _dev
    target/native/dev compare-shutdown dist/Terminal.app "$1" "$2"

[private]
@benchmark-apps baseline candidate output="reports/app-comparison": _dev
    target/native/dev compare-terminal-apps "$3" "$1" "$2"

[private]
@stress-cat app file output: _dev
    target/native/dev cat-stress "$1" "$2" "$3"

[private]
@stress-cat-motion app file output: _dev
    target/native/dev cat-stress "$1" "$2" "$3" motion

[private]
@profile-app app output workload="all": _dev
    target/native/dev profile-terminal "$1" "$2" "$3"

[private]
@diagnose-stream app output bytes: _dev
    target/native/dev diagnose-stream "$1" "$2" "$3"

# ── release ───────────────────────────────────────────────────────────

# Build signed app and ZIP
[group('release')]
package: release-build
    just _distribution package

# Build universal SDK XCFrameworks and ZIP
[group('release')]
@xcframework *args: _dev
    target/native/dev xcframework "$@"

# Sign, notarize, and validate release
[group('release')]
release: release-build
    just _distribution release

# Check signing and notarization setup
[group('release')]
release-status:
    just _distribution status

# ── helpers ───────────────────────────────────────────────────────────

# Build the developer tool (tools/Dev) when its sources are newer. Sources are
# given by absolute path: the tool finds the repository from where it was built.
[private]
@_dev:
    mkdir -p target/native
    if [[ ! -x target/native/dev || -n "$(find tools/Dev -newer target/native/dev -print -quit)" ]]; then xcrun swiftc -swift-version 6 -O -wmo "$PWD"/tools/Dev/*.swift -o target/native/dev; fi

[private]
@_test-build:
    if [[ -f target/swiftpm/testing/source-state.json && -x target/swiftpm/testing/debug/dev ]]; then target/swiftpm/testing/debug/dev test-cache restore; fi
    swift build --traits TestHooks --build-tests --scratch-path target/swiftpm/testing -c debug -Xswiftc -O --jobs 3
    target/swiftpm/testing/debug/dev test-cache record

[private]
_verify-bundle:
    plutil -lint dist/Terminal.app/Contents/Info.plist
    /usr/bin/infocmp -x -A dist/Terminal.app/Contents/Resources/terminfo helge-terminal >/dev/null
    TERMINFO="$PWD/dist/Terminal.app/Contents/Resources/terminfo" /usr/bin/tput -T helge-terminal colors | grep -qx 256
    codesign --verify --strict --deep dist/Terminal.app

[private]
@_workflow-tools:
    mkdir -p target/native
    "$TERMINAL_TEST_PRODUCTS/dev" tui-stress --prepare
    "$TERMINAL_TEST_PRODUCTS/dev" rendering-proof --prepare
    "$TERMINAL_TEST_PRODUCTS/TUIStressDriver" --self-test
    xcrun clang -Wall -Wextra -Werror -O2 Benchmarks/TerminalBench/terminal-bench-clock-test.c -o target/native/terminal-bench-clock-test
    target/native/terminal-bench-clock-test
    mkdir -p target/native/automation-dictionary
    xcrun sdp -fs -o target/native/automation-dictionary Resources/Terminal/Terminal.sdef

[private]
@_native-smoke mode: _dev
    target/native/dev native-smoke "$1"

[private]
@_distribution operation:
    mkdir -p target/native
    xcrun swiftc -swift-version 6 -parse-as-library tools/Distribution.swift tools/Dev/DistributionCore.swift tools/Dev/SigningOrder.swift -o target/native/distribute
    target/native/distribute "$1"

[private]
_glyph-rendering-tests:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p reports/gpu-policy target/native
    rm -f reports/gpu-policy/glyph-residency.json
    just _glyph-raster-tests
    if [[ "${TERMINAL_CI_GPU_POLICY:-}" != "paravirtual" ]]; then
      just _glyph-residency-tests
      exit 0
    fi
    xcrun swiftc -swift-version 6 -parse-as-library Tests/Programs/MetalUploadProbe.swift -framework Metal -o target/native/metal-upload-probe
    set +e
    target/native/metal-upload-probe 2>&1 | tee reports/gpu-policy/metal-upload-probe.log
    pipeline_status=("${PIPESTATUS[@]}")
    set -e
    probe_status="${pipeline_status[0]}"
    if [[ "${pipeline_status[1]}" != "0" ]]; then exit "${pipeline_status[1]}"; fi
    if [[ "$probe_status" == "139" ]] && grep -q 'METAL_UPLOAD_DEVICE=name=Apple Paravirtual' reports/gpu-policy/metal-upload-probe.log && grep -q 'METAL_UPLOAD_PROBE=after_shared_texture_replace' reports/gpu-policy/metal-upload-probe.log && grep -q 'METAL_UPLOAD_PROBE=before_shared_heap_texture_replace' reports/gpu-policy/metal-upload-probe.log && ! grep -q 'METAL_UPLOAD_PROBE=after_shared_heap_texture_replace' reports/gpu-policy/metal-upload-probe.log; then
    printf '%s\n' '{"status":"skipped","reason":"Apple Paravirtual SIGSEGV on shared heap texture replace after standalone upload passed","suites":["GlyphResidency","PresentationMetalTests","GraphicsRenderedGapTests","RendererOffscreenSnapshotTests","CanvasSnapshotAndPasteTests","ConcurrencySnapshotMetalTests"],"local_real_gpu_required":true}' > reports/gpu-policy/glyph-residency.json
    echo 'SKIPPED shared-heap GPU suites (GlyphResidency, PresentationMetalTests, GraphicsRenderedGapTests, RendererOffscreenSnapshotTests, CanvasSnapshotAndPasteTests, ConcurrencySnapshotMetalTests): hosted Apple Paravirtual driver fault; local real-GPU gate remains required'
    elif [[ "$probe_status" == "0" ]]; then
    just _glyph-residency-tests
    else
    exit "$probe_status"
    fi

[private]
@_glyph-raster-tests:
    {{swift_test}} --skip-build --filter GlyphRasterWorkerTests

[private]
@_glyph-residency-tests:
    # All shared-heap Metal suites pass through the same exact driver probe above.
    {{swift_test}} --skip-build --filter GlyphResidency --filter PresentationMetalTests --filter GraphicsRenderedGapTests --filter RendererOffscreenSnapshotTests --filter CanvasSnapshotAndPasteTests --filter ConcurrencySnapshotMetalTests

[private]
_terminfo-test: _terminfo-probe _dev
    target/native/dev terminfo-smoke

# esctest2 is GPL-2.0 and not kept here: it is fetched at a fixed commit.
[private]
@_esctest-build:
    mkdir -p target/native reports Tests/Conformance
    if [[ ! -d target/esctest2/.git ]]; then git clone -q https://github.com/ThomasDickey/esctest2.git target/esctest2; fi
    git -C target/esctest2 checkout -q {{esctest_commit}} 2>/dev/null || (git -C target/esctest2 fetch -q && git -C target/esctest2 checkout -q {{esctest_commit}})
    xcrun swiftc -swift-version 6 -O {{emulator_sources}} Tests/Programs/EscTest.swift -framework Foundation -framework CoreGraphics -framework ImageIO -o target/native/esctest

[private]
@_fuzz-build:
    mkdir -p target/native
    xcrun swiftc -swift-version 6 -O -g -sanitize=address -enforce-exclusivity=checked -D FUZZ_PROGRAM {{emulator_sources}} Tests/TerminalTests/TerminalFuzzer.swift Tests/Programs/Fuzz.swift -framework Foundation -framework CoreGraphics -framework ImageIO -o target/native/fuzz

[private]
@_terminfo-probe:
    swift build --product TerminfoProbe --scratch-path target/swiftpm/testing -c debug -Xswiftc -O --jobs 3
