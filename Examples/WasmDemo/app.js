// Main controller for the Helge Terminal WebAssembly interactive demo.

import { WasmTerminalModule } from "./wasm-terminal.js";
import { TerminalCanvasView } from "./renderer.js";
import { WasmVirtualShell } from "./scenarios.js";

// Exact color palettes matching TerminalColorScheme.swift (.standard and .light) + companion themes.
const THEMES = {
  "helge-dark": {
    pageScheme: "dark",
    foreground: 0xe6e6e6,
    background: 0x0a0a0b,
    cursor: 0xfacc15,
    selectionBackground: "#463b0e",
    ansi: [
      0x1b1c1f, 0xef4444, 0x22c55e, 0xfacc15, 0x60a5fa, 0xc084fc, 0x22d3ee, 0xd4d4d8,
      0x6b6f76, 0xf87171, 0x4ade80, 0xfde047, 0x93c5fd, 0xd8b4fe, 0x67e8f9, 0xfafafa,
    ],
  },
  "helge-light": {
    pageScheme: "light",
    foreground: 0x18181b,
    background: 0xfafafa,
    cursor: 0xca8a04,
    selectionBackground: "rgba(250, 204, 21, 0.35)",
    ansi: [
      0x18181b, 0xdc2626, 0x15803d, 0xa16207, 0x2563eb, 0x9333ea, 0x0e7490, 0xd4d4d8,
      0x52525b, 0xef4444, 0x16a34a, 0xca8a04, 0x3b82f6, 0xa855f7, 0x0891b2, 0xf4f4f5,
    ],
  },
  "tokyo-night": {
    pageScheme: "dark",
    foreground: 0xc0caf5,
    background: 0x1a1b26,
    cursor: 0x7aa2f7,
    selectionBackground: "rgba(122, 162, 247, 0.32)",
    ansi: [
      0x15161e, 0xf7768e, 0x9ece6a, 0xe0af68, 0x7aa2f7, 0xbb9af7, 0x7dcfff, 0xa9b1d6,
      0x414868, 0xf7768e, 0x9ece6a, 0xe0af68, 0x7aa2f7, 0xbb9af7, 0x7dcfff, 0xc0caf5,
    ],
  },
  "gruvbox": {
    pageScheme: "dark",
    foreground: 0xebdbb2,
    background: 0x1d2021,
    cursor: 0xfe8019,
    selectionBackground: "rgba(254, 128, 25, 0.28)",
    ansi: [
      0x282828, 0xcc241d, 0x98971a, 0xd79921, 0x458588, 0xb16286, 0x689d6a, 0xa89984,
      0x928374, 0xfb4934, 0xb8bb26, 0xfabd2f, 0x83a598, 0xd3869b, 0x8ec07c, 0xebdbb2,
    ],
  },
  "solarized-light": {
    pageScheme: "light",
    foreground: 0x586e75,
    background: 0xfdf6e3,
    cursor: 0x268bd2,
    selectionBackground: "rgba(38, 139, 210, 0.25)",
    ansi: [
      0x073642, 0xdc322f, 0x859900, 0xb58900, 0x268bd2, 0xd33682, 0x2aa198, 0xeee8d5,
      0x657b83, 0xcb4b16, 0x586e75, 0x839496, 0x268bd2, 0x6c71c4, 0x2aa198, 0x002b36,
    ],
  },
};

const $ = (id) => document.getElementById(id);

const els = {
  stage: $("terminal-stage"),
  canvas: $("terminal-canvas"),
  input: $("terminal-input"),
  scrollbarTrack: $("scrollbar-track"),
  scrollbarThumb: $("scrollbar-thumb"),
  linkTooltip: $("link-tooltip"),
  loadingOverlay: $("loading-overlay"),
  loadingStatus: $("loading-status"),
  title: $("terminal-title"),
  cwd: $("terminal-cwd"),
  gridBadge: $("grid-size-badge"),
  connectionBadge: $("connection-badge"),
  themeSelect: $("theme-select"),
  fontSizeSelect: $("fontsize-select"),
  btnFind: $("btn-find"),
  btnLocalPty: $("btn-local-pty"),
  btnInspector: $("btn-inspector"),
  btnInspectorClose: $("btn-inspector-close"),
  btnHelp: $("btn-help"),
  helpDialog: $("help-dialog"),
  inspector: $("inspector-panel"),
  findBar: $("find-bar"),
  findForm: $("find-form"),
  findInput: $("find-input"),
  findCase: $("find-case"),
  findRegex: $("find-regex"),
  findWord: $("find-word"),
  findCount: $("find-count"),
  findPrev: $("find-prev"),
  findNext: $("find-next"),
  findClose: $("find-close"),
  statCursor: $("stat-cursor"),
  statRev: $("stat-rev"),
  statHistory: $("stat-history"),
  statThroughput: $("stat-throughput"),
  statSnapMs: $("stat-snap-ms"),
  statDrawMs: $("stat-draw-ms"),
  statWasmMem: $("stat-wasm-mem"),
  infoWasmSize: $("info-wasm-size"),
  infoInitMs: $("info-init-ms"),
  infoMemMb: $("info-mem-mb"),
  infoImages: $("info-images"),
  infoSelection: $("info-selection"),
  modeBadges: $("mode-badges"),
  autoFitToggle: $("autofit-toggle"),
  colsSlider: $("cols-slider"),
  rowsSlider: $("rows-slider"),
  colsValue: $("cols-value"),
  rowsValue: $("rows-value"),
  injectForm: $("inject-form"),
  injectInput: $("inject-input"),
  protocolLog: $("protocol-log"),
  btnClearLog: $("btn-clear-log"),
  toastStack: $("toast-stack"),
};

const logLines = [];
function logProtocol(kind, detail) {
  const ts = new Date().toLocaleTimeString("en-GB", { hour12: false });
  logLines.push(`[${ts}] ${kind}: ${detail}`);
  if (logLines.length > 80) logLines.shift();
  els.protocolLog.textContent = logLines.join("\n");
  els.protocolLog.scrollTop = els.protocolLog.scrollHeight;
}

function showToast(title, body = "") {
  const toast = document.createElement("div");
  toast.className = "toast";
  const t = document.createElement("div");
  t.className = "toast-title";
  t.textContent = title;
  toast.appendChild(t);
  if (body) {
    const b = document.createElement("div");
    b.className = "toast-body";
    b.textContent = body;
    toast.appendChild(b);
  }
  els.toastStack.appendChild(toast);
  window.setTimeout(() => toast.remove(), 4200);
}

function escapeVisible(bytes) {
  return Array.from(bytes)
    .map((b) => (b === 0x1b ? "ESC" : b >= 32 && b < 127 ? String.fromCharCode(b) : `\\x${b.toString(16).padStart(2, "0")}`))
    .join("");
}

function decodeJsEscapes(raw) {
  return raw
    .replace(/\\x([0-9a-fA-F]{2})/g, (_, h) => String.fromCharCode(parseInt(h, 16)))
    .replace(/\\u\{([0-9a-fA-F]+)\}/g, (_, h) => String.fromCodePoint(parseInt(h, 16)))
    .replace(/\\e/g, "\x1b")
    .replace(/\\r/g, "\r")
    .replace(/\\n/g, "\n")
    .replace(/\\t/g, "\t")
    .replace(/\\a/g, "\x07")
    .replace(/\\\\/g, "\\");
}

function setPageColorScheme(scheme) {
  const meta = document.querySelector('meta[name="color-scheme"]');
  if (meta) meta.content = scheme;
  try {
    if (scheme === "light" || scheme === "dark") localStorage.setItem("color-scheme", scheme);
    else localStorage.removeItem("color-scheme");
  } catch {}
}

let wasmMod = null;
let term = null;
let view = null;
let shell = null;
let ptySocket = null;
let lastThroughputLabel = "—";
let lastHistoryBytes = 0;

function drainSideChannels() {
  const replies = term.takeReplies();
  if (replies.length > 0) {
    logProtocol("REPLY", escapeVisible(replies));
    if (ptySocket && ptySocket.readyState === WebSocket.OPEN) {
      ptySocket.send(replies);
    }
  }
  const events = term.takeEvents();
  if (!events) return;
  lastHistoryBytes = events.historyBytes || 0;

  if (events.bells > 0) {
    els.stage.classList.remove("bell-flash");
    void els.stage.offsetWidth;
    els.stage.classList.add("bell-flash");
    logProtocol("BEL", `count=${events.bells}`);
  }
  for (const n of events.notifications || []) {
    if (!n.closes) {
      showToast(n.title || "Terminal Notification", n.body || "");
      logProtocol("OSC 99", `${n.title}${n.body ? " — " + n.body : ""}`);
    }
  }
  for (const c of events.clipboardWrites || []) {
    logProtocol("OSC 52", `write (${c.text.length} chars): ${JSON.stringify(c.text.slice(0, 80))}`);
    navigator.clipboard?.writeText(c.text).catch(() => {});
  }
  for (const cmd of events.commands || []) {
    if (cmd.kind === "commandFinished") {
      logProtocol("OSC 133", `command finished (exit=${cmd.exitStatus ?? "?"})`);
    }
  }
  for (const dl of events.downloads || []) {
    showToast("OSC 1337 Download", `${dl.filename} (${dl.byteCount} bytes)`);
    logProtocol("OSC 1337", `download ${dl.filename} (${dl.byteCount} B)`);
  }
}

function feedTerminal(data) {
  const { consumed, ms } = term.feed(data);
  if (consumed > 2048 && ms > 0.05) {
    const mbps = (consumed / 1048576) / (ms / 1000);
    lastThroughputLabel = `${mbps.toFixed(1)} MB/s`;
  }
  drainSideChannels();
  view.requestRender();
}

async function runThroughputBenchmark(megabytes = 5) {
  const line = "\x1b[38;2;100;220;180m[bench]\x1b[0m Swift TerminalEngine in WebAssembly \x1b[1;33mTrueColor\x1b[0m 🚀 日本語 0123456789\r\n";
  const lineBytes = new TextEncoder().encode(line);
  const repeats = Math.ceil((128 * 1024) / lineBytes.length);
  const chunk = new TextEncoder().encode(line.repeat(repeats));
  const iterations = Math.max(1, Math.round((megabytes * 1048576) / chunk.length));

  feedTerminal(`\x1b[1;38;2;96;165;250mRunning ${megabytes} MB ANSI + Unicode benchmark inside Wasm...\x1b[0m\r\n`);
  await new Promise((r) => setTimeout(r, 30));

  let totalBytes = 0;
  const t0 = performance.now();
  for (let i = 0; i < iterations; i++) {
    totalBytes += term.feed(chunk).consumed;
  }
  const elapsed = performance.now() - t0;
  const mb = totalBytes / 1048576;
  const mbps = mb / (elapsed / 1000);
  lastThroughputLabel = `${mbps.toFixed(1)} MB/s`;

  const snap0 = performance.now();
  const snap = term.snapshot();
  const snapMs = performance.now() - snap0;

  feedTerminal(
    `\r\n\x1b[1;38;2;74;222;128m✓ Benchmark complete:\x1b[0m\r\n` +
    `  Fed:        \x1b[1m${mb.toFixed(2)} MB\x1b[0m in \x1b[1m${elapsed.toFixed(1)} ms\x1b[0m (\x1b[1;33m${mbps.toFixed(1)} MB/s\x1b[0m)\r\n` +
    `  Snapshot:   \x1b[1m${snapMs.toFixed(2)} ms\x1b[0m (${snap ? (snap.byteLength / 1024).toFixed(1) : 0} KB binary TWB1)\r\n` +
    `  Wasm Heap:  \x1b[1m${(wasmMod.linearMemoryBytes / 1048576).toFixed(1)} MB\x1b[0m\r\n\r\n`
  );
  logProtocol("BENCH", `${mb.toFixed(2)} MB in ${elapsed.toFixed(1)} ms (${mbps.toFixed(1)} MB/s)`);
}

function applyTheme(name) {
  const theme = THEMES[name] || THEMES["helge-dark"];
  setPageColorScheme(theme.pageScheme);
  els.stage.style.background = "#" + theme.background.toString(16).padStart(6, "0");
  term.setTheme(theme);
  view.setSelectionColor(theme.selectionBackground || "#463b0e");
  view.requestRender();
}

function updateInspector(snap, drawMs) {
  els.title.textContent = snap.title || "Helge Terminal (Wasm)";
  els.cwd.textContent = snap.cwd ? snap.cwd.replace(/^file:\/\/[^/]+/, "") : "";
  els.gridBadge.textContent = `${snap.cols}×${snap.rows}`;
  els.statCursor.textContent = `${snap.cursor.row},${snap.cursor.col}`;
  els.statRev.textContent = String(snap.revision);
  els.statHistory.textContent = `${snap.historyRows.toLocaleString()} rows (${(lastHistoryBytes / 1024).toFixed(0)} KB)`;
  els.statThroughput.textContent = lastThroughputLabel;
  els.statSnapMs.textContent = `${snap.packMs.toFixed(2)} ms`;
  els.statDrawMs.textContent = `${drawMs.toFixed(2)} ms`;
  const memMb = (wasmMod.linearMemoryBytes / 1048576).toFixed(1) + " MB";
  els.statWasmMem.textContent = memMb;
  els.infoMemMb.textContent = memMb;
  els.infoImages.textContent = String(snap.images.length);
  els.infoSelection.textContent = snap.selectionCount > 0
    ? `${snap.selectionCount} span${snap.selectionCount === 1 ? "" : "s"}${snap.flags.selectionRectangular ? " (rect)" : ""}`
    : "None";

  els.colsSlider.value = String(snap.cols);
  els.rowsSlider.value = String(snap.rows);
  els.colsValue.textContent = String(snap.cols);
  els.rowsValue.textContent = String(snap.rows);

  const modeStates = {
    alt: snap.flags.alternate,
    app: snap.flags.applicationCursor,
    paste: snap.flags.bracketedPaste,
    mouse: snap.mouseMode > 0,
    sgr: snap.flags.sgrMouse || snap.mouseEncoding === 1006,
    focus: snap.flags.focusReporting,
    rev: snap.flags.reverseVideo,
    prompt: snap.flags.atPrompt,
  };
  for (const chip of els.modeBadges.querySelectorAll(".mode-chip")) {
    chip.classList.toggle("on", Boolean(modeStates[chip.dataset.mode]));
  }
}

function disconnectPty() {
  if (ptySocket) {
    ptySocket.close();
    ptySocket = null;
  }
  els.btnLocalPty.textContent = "Local Shell";
  els.btnLocalPty.classList.remove("connected");
  els.connectionBadge.textContent = "Virtual Shell";
  els.connectionBadge.className = "status-pill status-virtual";
}

function toggleLocalPty() {
  if (ptySocket) {
    disconnectPty();
    shell.welcome();
    return;
  }
  const proto = location.protocol === "https:" ? "wss:" : "ws:";
  const url = `${proto}//${location.host}/pty?cols=${view.cols}&rows=${view.rows}`;
  logProtocol("PTY", `connecting ${url}`);
  const ws = new WebSocket(url);
  ws.binaryType = "arraybuffer";
  ptySocket = ws;

  ws.addEventListener("open", () => {
    shell.stopActiveApp();
    term.hardReset();
    applyTheme(els.themeSelect.value);
    els.btnLocalPty.textContent = "Disconnect PTY";
    els.btnLocalPty.classList.add("connected");
    els.connectionBadge.textContent = "Local zsh PTY";
    els.connectionBadge.className = "status-pill status-pty";
    logProtocol("PTY", "connected to local macOS zsh");
    showToast("Connected to Local Shell", "Real zsh PTY running through Swift Wasm TerminalEngine");
    view.focus();
  });

  ws.addEventListener("message", (e) => {
    if (e.data instanceof ArrayBuffer) {
      feedTerminal(new Uint8Array(e.data));
    } else if (typeof e.data === "string") {
      feedTerminal(e.data);
    }
  });

  ws.addEventListener("error", () => {
    showToast("Local Shell unavailable", "Run `just wasm-demo` to enable the loopback PTY WebSocket bridge.");
    logProtocol("PTY", "connection failed (virtual shell remains active)");
    disconnectPty();
  });

  ws.addEventListener("close", () => {
    if (ptySocket === ws) {
      logProtocol("PTY", "session closed");
      disconnectPty();
    }
  });
}

function setFindStatus(text, { failed = false, navigable = false } = {}) {
  els.findCount.textContent = text;
  els.findCount.hidden = !text;
  els.findCount.classList.toggle("is-empty", failed);
  els.findPrev.disabled = !navigable;
  els.findNext.disabled = !navigable;
}

function isToggleOn(btn) {
  return btn.getAttribute("aria-pressed") === "true";
}

function runFind() {
  const query = els.findInput.value;
  if (!query) {
    term.searchClear();
    setFindStatus("");
    view.requestRender();
    return;
  }
  const res = term.search(query, {
    caseSensitive: isToggleOn(els.findCase),
    regex: isToggleOn(els.findRegex),
    wholeWord: isToggleOn(els.findWord),
  });
  if (res.total === -1) {
    setFindStatus("Invalid regex", { failed: true, navigable: false });
  } else if (res.total === -2) {
    setFindStatus("Search limit", { failed: true, navigable: false });
  } else if (res.total === 0) {
    setFindStatus("No matches", { failed: true, navigable: false });
  } else {
    setFindStatus(`${res.position}/${res.total}`, { failed: false, navigable: true });
  }
  view.requestRender();
}

function stepFind(older) {
  if (els.findNext.disabled) return;
  const nav = term.searchNavigate(older);
  if (nav.total > 0) {
    setFindStatus(`${nav.position}/${nav.total}`, { failed: false, navigable: true });
  } else {
    setFindStatus("No matches", { failed: true, navigable: false });
  }
  view.requestRender();
}

function openFind() {
  els.findBar.hidden = false;
  els.findInput.focus();
  els.findInput.select();
}

function closeFind() {
  els.findBar.hidden = true;
  term.searchClear();
  setFindStatus("");
  view.focus();
  view.requestRender();
}

async function boot() {
  // Collapse Inspector immediately on narrow/mobile viewports to avoid any layout flash while loading.
  if (window.matchMedia("(max-width: 960px)").matches) {
    els.inspector.hidden = true;
    els.btnInspector.setAttribute("aria-expanded", "false");
  }
  try {
    els.loadingStatus.textContent = "Loading Obel Mono & TerminalWasm.wasm…";
    const fontLoad = Promise.allSettled([
      document.fonts.load('400 14px "Obel Mono"'),
      document.fonts.load('700 14px "Obel Mono"'),
      document.fonts.load('400 14px "Symbols Nerd Font Mono"'),
    ]);
    const [loadedMod] = await Promise.all([
      WasmTerminalModule.load("./TerminalWasm.wasm"),
      Promise.race([fontLoad, new Promise((r) => setTimeout(r, 1500))]),
    ]);
    wasmMod = loadedMod;
    const wasmMB = (wasmMod.stats.byteLength / 1048576).toFixed(2);
    els.infoWasmSize.textContent = `${wasmMB} MB`;
    els.infoInitMs.textContent = `${wasmMod.stats.initMs.toFixed(1)} ms`;
    logProtocol("WASM", `loaded ${wasmMB} MB in ${wasmMod.stats.totalMs.toFixed(0)} ms (init ${wasmMod.stats.initMs.toFixed(1)} ms)`);

    term = wasmMod.createTerminal(80, 24);
    shell = new WasmVirtualShell({
      emit: (str) => feedTerminal(str),
      onBench: (mb) => runThroughputBenchmark(mb),
      getStats: () => ({
        wasmMB,
        initMs: wasmMod.stats.initMs,
        memMB: (wasmMod.linearMemoryBytes / 1048576).toFixed(1),
      }),
    });

    view = new TerminalCanvasView({
      stage: els.stage,
      canvas: els.canvas,
      input: els.input,
      scrollbarTrack: els.scrollbarTrack,
      scrollbarThumb: els.scrollbarThumb,
      linkTooltip: els.linkTooltip,
      terminal: term,
      onInputBytes: (bytes) => {
        if (ptySocket && ptySocket.readyState === WebSocket.OPEN) {
          ptySocket.send(bytes);
        } else {
          shell.onInputBytes(bytes);
        }
      },
      onResize: (cols, rows) => {
        shell.resize(cols, rows);
        if (ptySocket && ptySocket.readyState === WebSocket.OPEN) {
          ptySocket.send(JSON.stringify({ type: "resize", cols, rows }));
        }
      },
      onCopy: (text) => {
        navigator.clipboard?.writeText(text).catch(() => {});
        showToast("Copied Selection", `${text.length} character${text.length === 1 ? "" : "s"} copied from TerminalEngine`);
        logProtocol("COPY", `${text.length} chars`);
      },
      onOpenFind: openFind,
      onFrameMetrics: updateInspector,
    });

    // Default to Helge Terminal's signature charcoal + yellow dark palette unless light was explicitly saved
    const saved = (() => { try { return localStorage.getItem("color-scheme"); } catch { return null; } })();
    const initialTheme = saved === "light" ? "helge-light" : "helge-dark";
    els.themeSelect.value = initialTheme;
    applyTheme(initialTheme);

    // Slightly tighter default font size on phones for more usable columns.
    if (window.matchMedia("(max-width: 520px)").matches) {
      els.fontSizeSelect.value = "12";
      view.setFontSize(12);
    }

    view.remeasureFont();
    shell.resize(view.cols, view.rows);
    els.loadingOverlay.hidden = true;
    shell.welcome();
    view.focus();

    // Wire UI controls
    els.themeSelect.addEventListener("change", () => applyTheme(els.themeSelect.value));
    els.fontSizeSelect.addEventListener("change", () => view.setFontSize(Number(els.fontSizeSelect.value)));
    els.btnFind.addEventListener("click", () => (els.findBar.hidden ? openFind() : closeFind()));
    els.btnLocalPty.addEventListener("click", toggleLocalPty);
    const setInspectorOpen = (open) => {
      els.inspector.hidden = !open;
      els.btnInspector.setAttribute("aria-expanded", String(open));
      if (view.autoFit) view.fitToContainer();
    };
    els.btnInspector.addEventListener("click", () => setInspectorOpen(els.inspector.hidden));
    els.btnInspectorClose?.addEventListener("click", () => setInspectorOpen(false));
    els.btnHelp.addEventListener("click", () => els.helpDialog.showModal());
    els.btnClearLog.addEventListener("click", () => {
      logLines.length = 0;
      els.protocolLog.textContent = "";
    });

    // Scenario buttons
    for (const pill of document.querySelectorAll(".pill[data-scenario]")) {
      pill.addEventListener("click", async () => {
        const scenario = pill.dataset.scenario;
        if (ptySocket) disconnectPty();
        if (scenario === "reset") {
          shell.stopActiveApp();
          term.hardReset();
          applyTheme(els.themeSelect.value);
          shell.welcome();
          logProtocol("RESET", "hardReset()");
        } else {
          await shell.runScenario(scenario);
        }
        view.focus();
      });
    }

    // Live reflow controls
    els.autoFitToggle.addEventListener("change", () => {
      const auto = els.autoFitToggle.checked;
      els.colsSlider.disabled = auto;
      els.rowsSlider.disabled = auto;
      view.setAutoFit(auto);
    });
    const onManualSlide = () => {
      const c = Number(els.colsSlider.value);
      const r = Number(els.rowsSlider.value);
      els.colsValue.textContent = String(c);
      els.rowsValue.textContent = String(r);
      view.setManualGrid(c, r);
    };
    els.colsSlider.addEventListener("input", onManualSlide);
    els.rowsSlider.addEventListener("input", onManualSlide);

    // Raw escape injector
    els.injectForm.addEventListener("submit", (e) => {
      e.preventDefault();
      const decoded = decodeJsEscapes(els.injectInput.value);
      feedTerminal(decoded);
      logProtocol("INJECT", `${decoded.length} chars`);
      view.focus();
    });

    // Find bar events (Enter -> older/next, Shift+Enter -> newer/prev, Esc -> close)
    els.findForm.addEventListener("submit", (e) => {
      e.preventDefault();
      stepFind(true);
    });
    els.findInput.addEventListener("input", runFind);
    for (const toggle of [els.findCase, els.findWord, els.findRegex]) {
      toggle.addEventListener("click", () => {
        toggle.setAttribute("aria-pressed", String(!isToggleOn(toggle)));
        runFind();
        els.findInput.focus();
      });
    }
    els.findPrev.addEventListener("click", () => stepFind(false));
    els.findNext.addEventListener("click", () => stepFind(true));
    els.findClose.addEventListener("click", closeFind);
    els.findInput.addEventListener("keydown", (e) => {
      if (e.key === "Escape") { e.preventDefault(); closeFind(); }
      else if (e.key === "Enter" && e.shiftKey) { e.preventDefault(); stepFind(false); }
    });
  } catch (err) {
    els.loadingStatus.textContent = `Error: ${err.message}`;
    logProtocol("ERROR", err.message);
    console.error(err);
  }
}

boot();
