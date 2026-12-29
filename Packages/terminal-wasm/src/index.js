// Zero-dependency WASI preview1 host + binary TWB1 v2 bridge for Helge Terminal (`TerminalWasm.wasm`).
// Runs in browsers, Web Workers, Node.js (>=20), Bun, and Deno.

const decoder = new TextDecoder();
const encoder = new TextEncoder();

export const MAGIC_TWB1 = 0x31425754;
export const TWB1_INLINE_SCALAR_BIT = 1 << 25;

const ASCII_CHARS = Array.from({ length: 128 }, (_, i) => String.fromCharCode(i));
const EBADF = 8;
const ENOSYS = 52;

function fillRandomBytes(target) {
  const cryptoObj = globalThis.crypto;
  if (!cryptoObj || typeof cryptoObj.getRandomValues !== "function") {
    for (let i = 0; i < target.length; i++) target[i] = (Math.random() * 256) | 0;
    return;
  }
  // Web Crypto getRandomValues caps at 65536 bytes per call.
  for (let off = 0; off < target.length; off += 65536) {
    cryptoObj.getRandomValues(target.subarray(off, Math.min(off + 65536, target.length)));
  }
}

function createWasiImports(getMemory, onLog) {
  const dv = () => new DataView(getMemory().buffer);
  const u8 = () => new Uint8Array(getMemory().buffer);

  return {
    args_sizes_get(argcPtr, argvBufSizePtr) {
      const view = dv();
      view.setUint32(argcPtr, 0, true);
      view.setUint32(argvBufSizePtr, 0, true);
      return 0;
    },
    args_get() { return 0; },
    environ_sizes_get(countPtr, bufSizePtr) {
      const view = dv();
      view.setUint32(countPtr, 0, true);
      view.setUint32(bufSizePtr, 0, true);
      return 0;
    },
    environ_get() { return 0; },
    clock_res_get(_id, resPtr) {
      dv().setBigUint64(resPtr, 1000n, true);
      return 0;
    },
    clock_time_get(id, _precision, timePtr) {
      const ns = id === 0
        ? BigInt(Date.now()) * 1000000n
        : BigInt(Math.round(performance.now() * 1e6));
      dv().setBigUint64(timePtr, ns, true);
      return 0;
    },
    random_get(buf, len) {
      fillRandomBytes(u8().subarray(buf, buf + len));
      return 0;
    },
    fd_write(fd, iovsPtr, iovsLen, nwrittenPtr) {
      const view = dv();
      const bytes = u8();
      let total = 0;
      let text = "";
      for (let i = 0; i < iovsLen; i++) {
        const ptr = view.getUint32(iovsPtr + i * 8, true);
        const len = view.getUint32(iovsPtr + i * 8 + 4, true);
        if (fd === 1 || fd === 2) {
          text += decoder.decode(bytes.subarray(ptr, ptr + len));
        }
        total += len;
      }
      if (text && onLog) onLog(fd, text.trimEnd());
      view.setUint32(nwrittenPtr, total, true);
      return 0;
    },
    fd_fdstat_get(fd, statPtr) {
      if (fd > 2) return EBADF;
      const view = dv();
      view.setUint8(statPtr, 2); // CHARACTER_DEVICE
      view.setUint16(statPtr + 2, 0, true);
      view.setBigUint64(statPtr + 8, 0n, true);
      view.setBigUint64(statPtr + 16, 0n, true);
      return 0;
    },
    fd_prestat_get() { return EBADF; },
    fd_prestat_dir_name() { return EBADF; },
    fd_close() { return 0; },
    fd_read() { return EBADF; },
    fd_seek() { return EBADF; },
    fd_tell() { return EBADF; },
    fd_sync() { return 0; },
    fd_pread() { return EBADF; },
    fd_readdir() { return EBADF; },
    fd_fdstat_set_flags() { return 0; },
    fd_filestat_get() { return EBADF; },
    fd_filestat_set_size() { return EBADF; },
    fd_filestat_set_times() { return EBADF; },
    path_create_directory() { return ENOSYS; },
    path_filestat_get() { return ENOSYS; },
    path_filestat_set_times() { return ENOSYS; },
    path_link() { return ENOSYS; },
    path_open() { return ENOSYS; },
    path_readlink() { return ENOSYS; },
    path_remove_directory() { return ENOSYS; },
    path_rename() { return ENOSYS; },
    path_symlink() { return ENOSYS; },
    path_unlink_file() { return ENOSYS; },
    poll_oneoff() { return ENOSYS; },
    proc_exit(code) { throw new Error(`WASI proc_exit(${code})`); },
  };
}

function isLocalFileReference(source) {
  if (source instanceof URL) return source.protocol === "file:";
  if (typeof source === "string") {
    return source.startsWith("file://") || (
      typeof process !== "undefined" &&
      Boolean(process.versions?.node) &&
      !source.startsWith("http://") &&
      !source.startsWith("https://") &&
      !source.startsWith("data:") &&
      !source.startsWith("blob:")
    );
  }
  return false;
}

/**
 * Decodes the visible text of a cell from a `TWB1` snapshot (handling both
 * inline single-scalar cells and multi-scalar string-table cells).
 */
export function readCellText(snapshot, cellIndex) {
  const off = snapshot.cellsOffset + cellIndex * 32;
  const packedAttrs = snapshot.dv.getUint32(off + 12, true);
  if ((packedAttrs & TWB1_INLINE_SCALAR_BIT) !== 0) {
    const cp = snapshot.dv.getUint32(off + 16, true);
    return cp < 128 ? ASCII_CHARS[cp] : String.fromCodePoint(cp);
  }
  const textLen = snapshot.dv.getUint32(off + 20, true) & 0xffff;
  if (textLen === 0) return "";
  return snapshot.readStr(snapshot.dv.getUint32(off + 16, true), textLen);
}

export class WasmTerminalModule {
  constructor(instance, module, stats) {
    this.instance = instance;
    this.module = module;
    this.ex = instance.exports;
    this.memory = instance.exports.memory;
    this.stats = stats;
  }

  /**
   * Loads and initializes `TerminalWasm.wasm`.
   *
   * Accepts:
   * - `undefined` — resolves `./TerminalWasm.wasm` relative to this module (works with bundlers, browsers, jsDelivr/esm.sh, and Node.js)
   * - `string | URL` — streams via `WebAssembly.instantiateStreaming(fetch(url))` in browsers or reads local files in Node.js
   * - `Response` — streams via `WebAssembly.instantiateStreaming` with `arrayBuffer()` fallback
   * - `ArrayBuffer | ArrayBufferView | WebAssembly.Module` — instantiates directly
   */
  static async load(source = new URL("./TerminalWasm.wasm", import.meta.url), options = {}) {
    const t0 = performance.now();
    let memoryRef = null;
    const onLog = options.onLog ?? ((fd, msg) => console.log(`[wasm fd${fd}]`, msg));
    const imports = { wasi_snapshot_preview1: createWasiImports(() => memoryRef, onLog) };

    let instance;
    let compiledModule;
    let byteLength = 0;
    let tFetch = t0;

    if (source instanceof WebAssembly.Module) {
      compiledModule = source;
      instance = await WebAssembly.instantiate(source, imports);
      tFetch = performance.now();
    } else if (source instanceof ArrayBuffer || ArrayBuffer.isView(source)) {
      byteLength = source.byteLength;
      tFetch = performance.now();
      const res = await WebAssembly.instantiate(source, imports);
      instance = res.instance;
      compiledModule = res.module;
    } else if (typeof Response !== "undefined" && source instanceof Response) {
      const lenHeader = Number(source.headers.get("content-length") || 0);
      byteLength = Number.isFinite(lenHeader) ? lenHeader : 0;
      const contentType = source.headers.get("content-type") || "";
      if (typeof WebAssembly.instantiateStreaming === "function" && contentType.includes("application/wasm")) {
        const res = await WebAssembly.instantiateStreaming(source, imports);
        instance = res.instance;
        compiledModule = res.module;
        tFetch = performance.now();
      } else {
        const bytes = await source.arrayBuffer();
        byteLength = bytes.byteLength;
        tFetch = performance.now();
        const res = await WebAssembly.instantiate(bytes, imports);
        instance = res.instance;
        compiledModule = res.module;
      }
    } else if (isLocalFileReference(source)) {
      const fs = await import("node:fs/promises");
      const bytes = await fs.readFile(source);
      byteLength = bytes.byteLength;
      tFetch = performance.now();
      const res = await WebAssembly.instantiate(bytes, imports);
      instance = res.instance;
      compiledModule = res.module;
    } else {
      const response = await fetch(source);
      if (!response.ok) {
        throw new Error(`Failed to fetch ${source} (${response.status} ${response.statusText})`);
      }
      const lenHeader = Number(response.headers.get("content-length") || 0);
      byteLength = Number.isFinite(lenHeader) ? lenHeader : 0;
      const contentType = response.headers.get("content-type") || "";
      if (typeof WebAssembly.instantiateStreaming === "function" && contentType.includes("application/wasm")) {
        try {
          const res = await WebAssembly.instantiateStreaming(response.clone(), imports);
          instance = res.instance;
          compiledModule = res.module;
          tFetch = performance.now();
        } catch {
          const bytes = await response.arrayBuffer();
          byteLength = bytes.byteLength;
          tFetch = performance.now();
          const res = await WebAssembly.instantiate(bytes, imports);
          instance = res.instance;
          compiledModule = res.module;
        }
      } else {
        const bytes = await response.arrayBuffer();
        byteLength = bytes.byteLength;
        tFetch = performance.now();
        const res = await WebAssembly.instantiate(bytes, imports);
        instance = res.instance;
        compiledModule = res.module;
      }
    }

    memoryRef = instance.exports.memory;
    const tInitStart = performance.now();
    instance.exports._initialize();
    const tReady = performance.now();

    return new WasmTerminalModule(instance, compiledModule, {
      byteLength,
      fetchMs: tFetch - t0,
      initMs: tReady - tInitStart,
      totalMs: tReady - t0,
    });
  }

  get linearMemoryBytes() {
    return this.memory.buffer.byteLength;
  }

  createTerminal(cols, rows) {
    const handle = this.ex.tw_create(cols, rows);
    if (!handle) throw new Error(`tw_create(${cols}, ${rows}) failed`);
    return new WasmTerminal(this, handle);
  }
}

export class WasmTerminal {
  constructor(module, handle) {
    this.mod = module;
    this.ex = module.ex;
    this.handle = handle;
    this._scratchPtr = 0;
    this._scratchCap = 0;
  }

  _ensureScratch(size) {
    if (size <= this._scratchCap) return this._scratchPtr;
    if (this._scratchPtr) this.ex.tw_free(this._scratchPtr);
    const cap = Math.max(4096, size);
    this._scratchPtr = this.ex.tw_alloc(cap);
    this._scratchCap = cap;
    return this._scratchPtr;
  }

  _readOutputBytes() {
    const len = this.ex.tw_output_len();
    if (len <= 0) return new Uint8Array(0);
    const ptr = this.ex.tw_output_ptr();
    return new Uint8Array(this.mod.memory.buffer, ptr, len).slice();
  }

  _readOutputString() {
    const len = this.ex.tw_output_len();
    if (len <= 0) return "";
    const ptr = this.ex.tw_output_ptr();
    return decoder.decode(new Uint8Array(this.mod.memory.buffer, ptr, len));
  }

  destroy() {
    if (this._scratchPtr) {
      this.ex.tw_free(this._scratchPtr);
      this._scratchPtr = 0;
      this._scratchCap = 0;
    }
    this.ex.tw_destroy(this.handle);
  }

  hardReset() {
    this.ex.tw_hard_reset(this.handle);
  }

  feed(input, nowMs = performance.now()) {
    const bytes = typeof input === "string" ? encoder.encode(input) : input;
    if (!bytes || bytes.length === 0) return { consumed: 0, ms: 0 };
    const ptr = this._ensureScratch(bytes.length);
    new Uint8Array(this.mod.memory.buffer, ptr, bytes.length).set(bytes);
    const t0 = performance.now();
    const consumed = this.ex.tw_feed(this.handle, ptr, bytes.length, nowMs);
    const ms = performance.now() - t0;
    return { consumed, ms };
  }

  resize(cols, rows, cellWidth = 9, cellHeight = 18) {
    return this.ex.tw_resize(this.handle, cols, rows, cellWidth, cellHeight) === 1;
  }

  scroll(delta) {
    this.ex.tw_scroll(this.handle, delta);
  }

  followTail() {
    this.ex.tw_follow_tail(this.handle);
  }

  clearDisplay() {
    return this.ex.tw_clear_display(this.handle);
  }

  setTheme({ foreground, background, cursor, ansi }) {
    let ansiPtr = 0;
    if (ansi && ansi.length === 16) {
      ansiPtr = this._ensureScratch(64);
      const view = new DataView(this.mod.memory.buffer, ansiPtr, 64);
      for (let i = 0; i < 16; i++) view.setUint32(i * 4, ansi[i] >>> 0, true);
    }
    this.ex.tw_set_theme(this.handle, foreground >>> 0, background >>> 0, cursor >>> 0, ansiPtr);
  }

  nextFrameDelay(nowMs = performance.now()) {
    return this.ex.tw_next_frame_delay(this.handle, nowMs);
  }

  snapshot(nowMs = performance.now()) {
    const t0 = performance.now();
    const ok = this.ex.tw_snapshot(this.handle, nowMs);
    const packMs = performance.now() - t0;
    if (!ok) return null;

    const ptr = this.ex.tw_output_ptr();
    const len = this.ex.tw_output_len();
    const buffer = this.mod.memory.buffer.slice(ptr, ptr + len);
    const dv = new DataView(buffer);
    const u8 = new Uint8Array(buffer);

    if (dv.getUint32(0, true) !== MAGIC_TWB1) {
      throw new Error("Invalid TWB1 snapshot magic");
    }

    const revLo = dv.getUint32(8, true);
    const revHi = dv.getUint32(12, true);
    const cols = dv.getInt32(16, true);
    const rows = dv.getInt32(20, true);
    const historyRows = dv.getInt32(24, true);
    const scrollOffset = dv.getInt32(28, true);
    const cursorRow = dv.getInt32(32, true);
    const cursorCol = dv.getInt32(36, true);
    const cursorShape = dv.getInt32(40, true);
    const cursorColor = dv.getUint32(44, true);
    const defaultFg = dv.getUint32(48, true);
    const defaultBg = dv.getUint32(52, true);
    const flags = dv.getUint32(56, true);
    const mouseMode = dv.getInt32(60, true);
    const mouseEncoding = dv.getInt32(64, true);
    const titleOff = dv.getUint32(68, true);
    const titleLen = dv.getUint32(72, true);
    const cwdOff = dv.getUint32(76, true);
    const cwdLen = dv.getUint32(80, true);
    const ptrShapeOff = dv.getUint32(84, true);
    const ptrShapeLen = dv.getUint32(88, true);
    const selectionCount = dv.getUint32(92, true);
    const searchCount = dv.getUint32(96, true);
    const imageCount = dv.getUint32(100, true);
    const cellsOffset = dv.getUint32(104, true);
    const selectionOffset = dv.getUint32(108, true);
    const searchOffset = dv.getUint32(112, true);
    const imagesOffset = dv.getUint32(116, true);
    const stringsOffset = dv.getUint32(120, true);

    const readStr = (off, l) => (l > 0 ? decoder.decode(u8.subarray(stringsOffset + off, stringsOffset + off + l)) : "");

    const images = [];
    for (let i = 0; i < imageCount; i++) {
      const base = imagesOffset + i * 80;
      const imgFlags = dv.getUint32(base + 72, true);
      images.push({
        id: dv.getUint32(base + 0, true),
        genLo: dv.getUint32(base + 4, true),
        genHi: dv.getUint32(base + 8, true),
        width: dv.getInt32(base + 12, true),
        height: dv.getInt32(base + 16, true),
        srcX: dv.getInt32(base + 20, true),
        srcY: dv.getInt32(base + 24, true),
        srcW: dv.getInt32(base + 28, true),
        srcH: dv.getInt32(base + 32, true),
        row: dv.getInt32(base + 36, true),
        col: dv.getInt32(base + 40, true),
        columns: dv.getInt32(base + 44, true),
        rows: dv.getInt32(base + 48, true),
        offX: dv.getInt32(base + 52, true),
        offY: dv.getInt32(base + 56, true),
        extentW: dv.getInt32(base + 60, true),
        extentH: dv.getInt32(base + 64, true),
        z: dv.getInt32(base + 68, true),
        natural: (imgFlags & 1) !== 0,
        stretch: (imgFlags & 2) !== 0,
        placement: dv.getUint32(base + 76, true),
      });
    }

    return {
      packMs,
      byteLength: len,
      revision: revHi * 4294967296 + revLo,
      cols,
      rows,
      historyRows,
      scrollOffset,
      cursor: { row: cursorRow, col: cursorCol, shape: cursorShape, color: cursorColor, visible: (flags & (1 << 1)) !== 0 },
      defaultFg,
      defaultBg,
      flags: {
        followingTail: (flags & (1 << 0)) !== 0,
        alternate: (flags & (1 << 2)) !== 0,
        reverseVideo: (flags & (1 << 3)) !== 0,
        bracketedPaste: (flags & (1 << 4)) !== 0,
        focusReporting: (flags & (1 << 5)) !== 0,
        applicationCursor: (flags & (1 << 6)) !== 0,
        sgrMouse: (flags & (1 << 7)) !== 0,
        atPrompt: (flags & (1 << 8)) !== 0,
        inputReady: (flags & (1 << 9)) !== 0,
        selectionCommitted: (flags & (1 << 10)) !== 0,
        selectionRectangular: (flags & (1 << 11)) !== 0,
      },
      mouseMode,
      mouseEncoding,
      title: readStr(titleOff, titleLen),
      cwd: readStr(cwdOff, cwdLen),
      pointerShape: readStr(ptrShapeOff, ptrShapeLen),
      selectionCount,
      searchCount,
      images,
      buffer,
      dv,
      u8,
      cellsOffset,
      selectionOffset,
      searchOffset,
      stringsOffset,
      readStr,
    };
  }

  imageRGBA(imageId, genLo, genHi) {
    const len = this.ex.tw_image_rgba(this.handle, imageId >>> 0, genLo >>> 0, genHi >>> 0);
    if (len <= 0) return null;
    const ptr = this.ex.tw_output_ptr();
    return new Uint8ClampedArray(this.mod.memory.buffer, ptr, len).slice();
  }

  takeReplies() {
    const len = this.ex.tw_take_replies(this.handle);
    if (len <= 0) return new Uint8Array(0);
    return this._readOutputBytes();
  }

  encodeKey(text, keyCode, modifiers = 0, event = 0, shifted = 0, baseLayout = 0) {
    const bytes = text ? encoder.encode(text) : new Uint8Array(0);
    let ptr = 0;
    if (bytes.length > 0) {
      ptr = this._ensureScratch(bytes.length);
      new Uint8Array(this.mod.memory.buffer, ptr, bytes.length).set(bytes);
    }
    const len = this.ex.tw_encode_key(this.handle, ptr, bytes.length, keyCode, modifiers, event, shifted, baseLayout);
    return len > 0 ? this._readOutputBytes() : new Uint8Array(0);
  }

  encodePaste(text) {
    const bytes = encoder.encode(text);
    const ptr = this._ensureScratch(bytes.length);
    new Uint8Array(this.mod.memory.buffer, ptr, bytes.length).set(bytes);
    const len = this.ex.tw_encode_paste(this.handle, ptr, bytes.length);
    return len > 0 ? this._readOutputBytes() : new Uint8Array(0);
  }

  encodeFocus(focused) {
    const len = this.ex.tw_encode_focus(this.handle, focused ? 1 : 0);
    return len > 0 ? this._readOutputBytes() : new Uint8Array(0);
  }

  encodeMouse(button, release, modifiers, col, row, pixelX, pixelY) {
    const len = this.ex.tw_encode_mouse(
      this.handle, button, release ? 1 : 0, modifiers, col, row, pixelX, pixelY
    );
    return len > 0 ? this._readOutputBytes() : new Uint8Array(0);
  }

  selectBegin(row, col, granularity = 0) {
    return this.ex.tw_select_begin(this.handle, row, col, granularity) === 1;
  }

  selectExtend(row, col) {
    return this.ex.tw_select_extend(this.handle, row, col) === 1;
  }

  selectRange(startRow, startCol, endRow, endCol, rectangular = false) {
    return this.ex.tw_select_range(this.handle, startRow, startCol, endRow, endCol, rectangular ? 1 : 0) === 1;
  }

  selectCommit() {
    return this.ex.tw_select_commit(this.handle) === 1;
  }

  selectClear() {
    this.ex.tw_select_clear(this.handle);
  }

  selectCopy() {
    const len = this.ex.tw_select_copy(this.handle);
    if (len < 0) return null;
    return this._readOutputString();
  }

  search(query, { caseSensitive = false, regex = false, wholeWord = false } = {}) {
    const bytes = encoder.encode(query);
    if (bytes.length === 0) {
      this.ex.tw_search_clear(this.handle);
      return { total: 0, position: 0 };
    }
    const ptr = this._ensureScratch(bytes.length);
    new Uint8Array(this.mod.memory.buffer, ptr, bytes.length).set(bytes);
    const total = this.ex.tw_search(
      this.handle, ptr, bytes.length,
      caseSensitive ? 1 : 0, regex ? 1 : 0, wholeWord ? 1 : 0
    );
    return { total, position: total > 0 ? this.ex.tw_search_position(this.handle) : 0 };
  }

  searchNavigate(older) {
    const position = this.ex.tw_search_navigate(this.handle, older ? 1 : 0);
    const total = this.ex.tw_search_total(this.handle);
    return { position, total };
  }

  searchClear() {
    this.ex.tw_search_clear(this.handle);
  }

  takeEvents() {
    const len = this.ex.tw_take_events_json(this.handle);
    if (len <= 0) return null;
    try {
      return JSON.parse(this._readOutputString());
    } catch {
      return null;
    }
  }

  historyBytes() {
    return this.ex.tw_history_bytes(this.handle);
  }
}
