// HiDPI Canvas 2D renderer + keyboard/mouse/selection controller for WasmTerminal.

const DEFAULT_FONT_FAMILY = '"Obel Mono", "Symbols Nerd Font Mono", ui-monospace, "SF Mono", Menlo, monospace';
const ASCII_CHARS = Array.from({ length: 128 }, (_, i) => String.fromCharCode(i));
const INLINE_SCALAR_BIT = 1 << 25;

const hexCache = new Map();
function rgbHex(rgb) {
  const key = rgb & 0x00ffffff;
  let cached = hexCache.get(key);
  if (!cached) {
    cached = "#" + key.toString(16).padStart(6, "0");
    if (hexCache.size > 4096) hexCache.clear();
    hexCache.set(key, cached);
  }
  return cached;
}

const KEY_CODES = {
  ArrowUp: 10,
  ArrowDown: 11,
  ArrowRight: 12,
  ArrowLeft: 13,
  Home: 14,
  End: 15,
  PageUp: 16,
  PageDown: 17,
  Insert: 18,
  Delete: 19,
  Backspace: 20,
  Tab: 21,
  Enter: 22,
  Escape: 23,
  F1: 100, F2: 101, F3: 102, F4: 103, F5: 104, F6: 105,
  F7: 106, F8: 107, F9: 108, F10: 109, F11: 110, F12: 111,
};

export class TerminalCanvasView {
  constructor({
    stage,
    canvas,
    input,
    scrollbarTrack,
    scrollbarThumb,
    linkTooltip,
    terminal,
    onInputBytes,
    onResize,
    onCopy,
    onOpenFind,
    onFrameMetrics,
    fontFamily = DEFAULT_FONT_FAMILY,
    fontSize = 14,
    paddingX = 12,
    paddingY = 10,
    selectionColor = "rgba(250, 204, 21, 0.28)",
    onHoverLink,
  }) {
    this.stage = stage;
    this.canvas = canvas;
    this.ctx = canvas.getContext("2d", { alpha: false });
    this.input = input;
    this.scrollbarTrack = scrollbarTrack;
    this.scrollbarThumb = scrollbarThumb;
    this.linkTooltip = linkTooltip;
    this.terminal = terminal;
    this.onInputBytes = onInputBytes;
    this.onResize = onResize;
    this.onCopy = onCopy;
    this.onOpenFind = onOpenFind;
    this.onFrameMetrics = onFrameMetrics;
    this.onHoverLink = onHoverLink;

    this.fontFamily = fontFamily;
    this.fontSize = fontSize;
    this.selectionColor = selectionColor;
    this.paddingX = paddingX;
    this.paddingY = paddingY;
    this.autoFit = true;
    this.cols = 80;
    this.rows = 24;
    this.cellW = 9;
    this.cellH = 19;
    this.baseline = 14;
    this.dpr = window.devicePixelRatio || 1;
    this.focused = false;
    this.composing = false;

    this.snapshot = null;
    this.dirty = true;
    this.rafId = 0;
    this.animTimer = 0;
    this.blinkTimer = 0;
    this.blinkOn = true;

    this.imageCache = new Map(); // "id:genLo:genHi" -> HTMLCanvasElement
    this.hoverLink = null;
    this.hoverCell = null;
    this.dragState = null;
    this.mouseButtonsDown = 0;
    this.lastMouseCell = null;
    this.wheelRemainder = 0;

    this._measureFont();
    this._bindEvents();
    this._resizeObserver = new ResizeObserver(() => {
      if (this.autoFit) this.fitToContainer();
      else this._syncCanvasSize();
      this.requestRender();
    });
    this._resizeObserver.observe(this.stage);

    this.blinkTimer = window.setInterval(() => {
      this.blinkOn = !this.blinkOn;
      if (this.snapshot) this.requestRender();
    }, 530);
  }

  destroy() {
    if (this.rafId) cancelAnimationFrame(this.rafId);
    if (this.animTimer) clearTimeout(this.animTimer);
    if (this.blinkTimer) clearInterval(this.blinkTimer);
    this._resizeObserver.disconnect();
  }

  setSelectionColor(hex) {
    this.selectionColor = hex;
    this.requestRender();
  }

  remeasureFont() {
    this._measureFont();
    if (this.autoFit) {
      this.fitToContainer();
    } else {
      this.terminal.resize(this.cols, this.rows, Math.round(this.cellW), Math.round(this.cellH));
      this._syncCanvasSize();
      this.onResize?.(this.cols, this.rows, Math.round(this.cellW), Math.round(this.cellH));
    }
    this.requestRender();
  }

  setFontSize(px) {
    this.fontSize = px;
    this._measureFont();
    if (this.autoFit) {
      this.fitToContainer();
    } else {
      this.terminal.resize(this.cols, this.rows, Math.round(this.cellW), Math.round(this.cellH));
      this._syncCanvasSize();
      this.onResize?.(this.cols, this.rows, Math.round(this.cellW), Math.round(this.cellH));
    }
    this.requestRender();
  }

  setAutoFit(enabled) {
    this.autoFit = enabled;
    if (enabled) this.fitToContainer();
    this.requestRender();
  }

  setManualGrid(cols, rows) {
    this.autoFit = false;
    this.cols = Math.max(10, Math.min(240, cols));
    this.rows = Math.max(4, Math.min(120, rows));
    this.terminal.resize(this.cols, this.rows, Math.round(this.cellW), Math.round(this.cellH));
    this._syncCanvasSize();
    this.onResize?.(this.cols, this.rows, Math.round(this.cellW), Math.round(this.cellH));
    this.renderNow();
  }

  focus() {
    this.input.focus({ preventScroll: true });
  }

  _measureFont() {
    const ctx = this.ctx;
    ctx.font = `400 ${this.fontSize}px ${this.fontFamily}`;
    const m = ctx.measureText("MMMMMMMMMM");
    this.cellW = Math.max(6, Math.ceil(m.width / 10));
    this.cellH = Math.max(12, Math.ceil(this.fontSize * 1.38));
    const ascent = m.fontBoundingBoxAscent || this.fontSize * 0.8;
    const descent = m.fontBoundingBoxDescent || this.fontSize * 0.2;
    const leading = Math.max(0, this.cellH - (ascent + descent));
    this.baseline = Math.round(leading / 2 + ascent);
  }

  fitToContainer() {
    const rect = this.stage.getBoundingClientRect();
    const usableW = Math.max(100, rect.width - this.paddingX * 2);
    const usableH = Math.max(60, rect.height - this.paddingY * 2);
    const nextCols = Math.max(20, Math.min(240, Math.floor(usableW / this.cellW)));
    const nextRows = Math.max(6, Math.min(120, Math.floor(usableH / this.cellH)));
    const changed = nextCols !== this.cols || nextRows !== this.rows;
    this.cols = nextCols;
    this.rows = nextRows;
    this._syncCanvasSize();
    if (changed) {
      this.terminal.resize(this.cols, this.rows, Math.round(this.cellW), Math.round(this.cellH));
      this.onResize?.(this.cols, this.rows, Math.round(this.cellW), Math.round(this.cellH));
    }
    this.requestRender();
  }

  _syncCanvasSize() {
    const rect = this.stage.getBoundingClientRect();
    this.dpr = window.devicePixelRatio || 1;
    const w = Math.max(1, Math.floor(rect.width));
    const h = Math.max(1, Math.floor(rect.height));
    const targetW = Math.floor(w * this.dpr);
    const targetH = Math.floor(h * this.dpr);
    if (this.canvas.width !== targetW || this.canvas.height !== targetH) {
      this.canvas.width = targetW;
      this.canvas.height = targetH;
    }
  }

  requestRender() {
    this.dirty = true;
    if (!this.rafId) {
      this.rafId = requestAnimationFrame(() => {
        this.rafId = 0;
        if (this.dirty) {
          this.dirty = false;
          this.renderNow();
        }
      });
    }
  }

  renderNow() {
    const now = performance.now();
    const snap = this.terminal.snapshot(now);
    if (!snap) {
      // Synchronized output (mode 2026) is gating publication.
      return;
    }
    this.snapshot = snap;
    this._syncCanvasSize();

    const tDraw0 = performance.now();
    this._drawSnapshot(snap);
    const drawMs = performance.now() - tDraw0;

    this._updateScrollbar(snap);
    this._scheduleAnimation(now);
    this.onFrameMetrics?.(snap, drawMs);
  }

  _scheduleAnimation(now) {
    if (this.animTimer) {
      clearTimeout(this.animTimer);
      this.animTimer = 0;
    }
    const delay = this.terminal.nextFrameDelay(now);
    if (delay >= 0) {
      this.animTimer = window.setTimeout(() => {
        this.animTimer = 0;
        this.requestRender();
      }, Math.max(16, Math.min(delay, 2000)));
    }
  }

  _updateScrollbar(snap) {
    if (!this.scrollbarTrack || !this.scrollbarThumb) return;
    if (snap.flags.alternate || snap.historyRows <= 0) {
      this.scrollbarTrack.classList.remove("visible");
      return;
    }
    this.scrollbarTrack.classList.add("visible");
    const total = snap.historyRows + snap.rows;
    const trackH = this.scrollbarTrack.clientHeight || 1;
    const thumbH = Math.max(24, Math.round((snap.rows / total) * trackH));
    const maxOffset = Math.max(1, snap.historyRows);
    const ratio = 1 - snap.scrollOffset / maxOffset;
    const top = Math.round(ratio * (trackH - thumbH));
    this.scrollbarThumb.style.height = `${thumbH}px`;
    this.scrollbarThumb.style.transform = `translateY(${top}px)`;
  }

  _getImageCanvas(img) {
    const key = `${img.id}:${img.genLo}:${img.genHi}`;
    let cached = this.imageCache.get(key);
    if (cached) return cached;
    const rgba = this.terminal.imageRGBA(img.id, img.genLo, img.genHi);
    if (!rgba || rgba.length < img.width * img.height * 4) return null;
    const off = document.createElement("canvas");
    off.width = img.width;
    off.height = img.height;
    const octx = off.getContext("2d");
    octx.putImageData(new ImageData(rgba, img.width, img.height), 0, 0);
    if (this.imageCache.size > 96) {
      const oldest = this.imageCache.keys().next().value;
      this.imageCache.delete(oldest);
    }
    this.imageCache.set(key, off);
    return off;
  }

  _drawImages(ctx, snap, predicate) {
    if (!snap.images.length) return;
    const ordered = snap.images.filter(predicate).sort((a, b) => a.z - b.z);
    const cw = this.cellW;
    const ch = this.cellH;
    for (const img of ordered) {
      const sourceCanvas = this._getImageCanvas(img);
      if (!sourceCanvas) continue;
      const sx = Math.max(0, img.srcX);
      const sy = Math.max(0, img.srcY);
      const sw = Math.max(1, Math.min(img.width - sx, img.srcW || img.width));
      const sh = Math.max(1, Math.min(img.height - sy, img.srcH || img.height));

      const dx = this.paddingX + img.col * cw + img.offX;
      const dy = this.paddingY + img.row * ch + img.offY;
      let boxW = img.extentW > 0 ? img.extentW : img.columns * cw;
      let boxH = img.extentH > 0 ? img.extentH : img.rows * ch;
      let drawW = boxW;
      let drawH = boxH;

      if (!img.stretch && img.extentW === 0) {
        const aspect = sw / sh;
        if (boxW / boxH > aspect) {
          drawW = boxH * aspect;
        } else {
          drawH = boxW / aspect;
        }
      }
      ctx.drawImage(sourceCanvas, sx, sy, sw, sh, dx, dy, drawW, drawH);
    }
  }

  _drawSnapshot(snap) {
    const ctx = this.ctx;
    const dpr = this.dpr;
    const cssW = this.canvas.width / dpr;
    const cssH = this.canvas.height / dpr;
    const cw = this.cellW;
    const ch = this.cellH;
    const ox = this.paddingX;
    const oy = this.paddingY;

    ctx.save();
    ctx.scale(dpr, dpr);

    // 1. Default background fill
    const baseBg = snap.flags.reverseVideo ? snap.defaultFg : snap.defaultBg;
    ctx.fillStyle = rgbHex(baseBg);
    ctx.fillRect(0, 0, cssW, cssH);

    // Subtle viewport frame if manual grid is smaller than container
    if (!this.autoFit) {
      ctx.strokeStyle = "rgba(148, 163, 184, 0.25)";
      ctx.lineWidth = 1;
      ctx.strokeRect(ox - 0.5, oy - 0.5, snap.cols * cw + 1, snap.rows * ch + 1);
    }

    const dv = snap.dv;
    const cellsOffset = snap.cellsOffset;
    const cols = snap.cols;
    const rows = snap.rows;

    // 2. Non-default cell backgrounds (coalesced runs per row)
    for (let r = 0; r < rows; r++) {
      const y = oy + r * ch;
      let runStart = -1;
      let runColor = -1;
      for (let c = 0; c < cols; c++) {
        const off = cellsOffset + (r * cols + c) * 32;
        const bgPacked = dv.getUint32(off + 4, true);
        const isDefault = (bgPacked & 0x01000000) !== 0;
        const rgb = bgPacked & 0x00ffffff;
        if (!isDefault) {
          if (runStart === -1) {
            runStart = c;
            runColor = rgb;
          } else if (rgb !== runColor) {
            ctx.fillStyle = rgbHex(runColor);
            ctx.fillRect(ox + runStart * cw, y, (c - runStart) * cw, ch);
            runStart = c;
            runColor = rgb;
          }
        } else if (runStart !== -1) {
          ctx.fillStyle = rgbHex(runColor);
          ctx.fillRect(ox + runStart * cw, y, (c - runStart) * cw, ch);
          runStart = -1;
        }
      }
      if (runStart !== -1) {
        ctx.fillStyle = rgbHex(runColor);
        ctx.fillRect(ox + runStart * cw, y, (cols - runStart) * cw, ch);
      }
    }

    // 3. Images behind text (z < 0)
    this._drawImages(ctx, snap, (im) => im.z < 0);

    // 4. Search highlights
    if (snap.searchCount > 0) {
      const sOff = snap.searchOffset;
      for (let i = 0; i < snap.searchCount; i++) {
        const base = sOff + i * 16;
        const row = dv.getInt32(base, true);
        const start = dv.getInt32(base + 4, true);
        const end = dv.getInt32(base + 8, true);
        const isActive = dv.getUint32(base + 12, true) !== 0;
        ctx.fillStyle = isActive ? "rgba(249, 115, 22, 0.55)" : "rgba(250, 204, 21, 0.30)";
        ctx.fillRect(ox + start * cw, oy + row * ch, (end - start) * cw, ch);
      }
    }

    // 5. Selection highlights
    if (snap.selectionCount > 0) {
      const selOff = snap.selectionOffset;
      ctx.fillStyle = this.selectionColor;
      for (let i = 0; i < snap.selectionCount; i++) {
        const base = selOff + i * 12;
        const row = dv.getInt32(base, true);
        const start = dv.getInt32(base + 4, true);
        const end = dv.getInt32(base + 8, true);
        if (end > start) {
          ctx.fillRect(ox + start * cw, oy + row * ch, (end - start) * cw, ch);
        }
      }
    }

    // 6. Text glyphs + decorations + OSC 66 scaled text
    let currentFont = "";
    ctx.textBaseline = "alphabetic";
    for (let r = 0; r < rows; r++) {
      const y = oy + r * ch;
      const baseY = y + this.baseline;
      for (let c = 0; c < cols; c++) {
        const off = cellsOffset + (r * cols + c) * 32;
        const packedAttrs = dv.getUint32(off + 12, true);
        const kind = packedAttrs & 0xff;
        if (kind === 3 || kind === 4) continue; // continuation / wrapSpacer

        const underlineKind = (packedAttrs >> 8) & 0xff;
        const styleFlags = (packedAttrs >> 16) & 0xff;
        const bold = (styleFlags & 1) !== 0;
        const italic = (styleFlags & 4) !== 0;
        const conceal = (styleFlags & 16) !== 0;
        const strike = (styleFlags & 32) !== 0;
        const overline = (styleFlags & 64) !== 0;
        const blink = (styleFlags & 128) !== 0;

        const lens = dv.getUint32(off + 20, true);
        const textLen = lens & 0xffff;
        const linkLen = (lens >>> 16) & 0xffff;
        const scaleRaw = dv.getUint32(off + 28, true);

        const fg = dv.getUint32(off, true);
        const fgStr = rgbHex(fg);
        const cellSpan = kind === 2 ? 2 : 1;
        const x = ox + c * cw;

        if (scaleRaw !== 0) {
          // OSC 66 scaled text: draw once at the top-left sub-cell (subRow == 0, subCol == 0)
          const subCol = (scaleRaw >>> 18) & 63;
          const subRow = (scaleRaw >>> 24) & 7;
          if (subCol === 0 && subRow === 0 && textLen > 0 && !conceal && (!blink || this.blinkOn)) {
            const scale = scaleRaw & 7;
            const widthCells = scale * ((scaleRaw >>> 3) & 7);
            const num = (scaleRaw >>> 6) & 15;
            const den = (scaleRaw >>> 10) & 15;
            const vAlign = (scaleRaw >>> 14) & 3;
            const hAlign = (scaleRaw >>> 16) & 3;
            const fraction = den > 0 ? num / den : 1;
            const scaledFontPx = Math.max(8, Math.round(this.fontSize * scale * fraction));
            const fontSpec = `${italic ? "italic " : ""}${bold ? "700" : "400"} ${scaledFontPx}px ${this.fontFamily}`;
            ctx.font = fontSpec;
            currentFont = fontSpec;
            ctx.fillStyle = fgStr;
            const text = snap.readStr(dv.getUint32(off + 16, true), textLen);
            const boxW = widthCells * cw;
            const boxH = scale * ch;
            const measured = ctx.measureText(text);
            let drawX = x;
            if (hAlign === 1) drawX = x + boxW - measured.width;
            else if (hAlign === 2) drawX = x + (boxW - measured.width) / 2;
            const asc = measured.fontBoundingBoxAscent || scaledFontPx * 0.8;
            const desc = measured.fontBoundingBoxDescent || scaledFontPx * 0.2;
            let drawY = y + asc;
            if (vAlign === 1) drawY = y + boxH - desc;
            else if (vAlign === 2) drawY = y + (boxH + asc - desc) / 2;
            ctx.fillText(text, drawX, drawY);
          }
          continue;
        }

        const isInlineScalar = (packedAttrs & INLINE_SCALAR_BIT) !== 0;
        if ((isInlineScalar || textLen > 0) && !conceal && (!blink || this.blinkOn)) {
          let text;
          if (isInlineScalar) {
            const cp = dv.getUint32(off + 16, true);
            text = cp < 128 ? ASCII_CHARS[cp] : String.fromCodePoint(cp);
          } else {
            const textOff = dv.getUint32(off + 16, true);
            text = snap.readStr(textOff, textLen);
          }
          if (text !== " ") {
            const fontSpec = `${italic ? "italic " : ""}${bold ? "700" : "400"} ${this.fontSize}px ${this.fontFamily}`;
            if (fontSpec !== currentFont) {
              ctx.font = fontSpec;
              currentFont = fontSpec;
            }
            ctx.fillStyle = fgStr;
            ctx.fillText(text, x, baseY);
          }
        }

        // Underlines (1=single, 2=double, 3=curly, 4=dotted, 5=dashed)
        const isHoveredLink = linkLen > 0 && this.hoverLink && snap.readStr(dv.getUint32(off + 24, true), linkLen) === this.hoverLink;
        if (underlineKind > 0 || isHoveredLink) {
          const ulPacked = dv.getUint32(off + 8, true);
          const ulColor = (ulPacked & 0x01000000) !== 0 ? fgStr : rgbHex(ulPacked);
          this._drawUnderline(ctx, x, y + ch - 2, cellSpan * cw, underlineKind || 1, ulColor);
        }
        if (strike) {
          ctx.fillStyle = fgStr;
          ctx.fillRect(x, Math.round(y + ch * 0.52), cellSpan * cw, 1);
        }
        if (overline) {
          ctx.fillStyle = fgStr;
          ctx.fillRect(x, y + 1, cellSpan * cw, 1);
        }
      }
    }

    // 7. Images above text (z >= 0)
    this._drawImages(ctx, snap, (im) => im.z >= 0);

    // 8. Cursor (only when following tail and visible)
    if (snap.cursor.visible && snap.scrollOffset === 0) {
      const cx = ox + snap.cursor.col * cw;
      const cy = oy + snap.cursor.row * ch;
      const shape = snap.cursor.shape; // 0/1/2 block, 3/4 underline, 5/6 bar
      const blinking = shape === 1 || shape === 3 || shape === 5;
      if (!blinking || this.blinkOn || !this.focused) {
        const cursorHex = rgbHex(snap.cursor.color);
        ctx.fillStyle = cursorHex;
        ctx.strokeStyle = cursorHex;
        if (shape === 3 || shape === 4) {
          ctx.fillRect(cx, cy + ch - 2, cw, 2);
        } else if (shape === 5 || shape === 6) {
          ctx.fillRect(cx, cy + 1, 2, ch - 2);
        } else if (this.focused) {
          ctx.globalAlpha = 0.72;
          ctx.fillRect(cx, cy, cw, ch);
          ctx.globalAlpha = 1;
        } else {
          ctx.lineWidth = 1;
          ctx.strokeRect(cx + 0.5, cy + 0.5, cw - 1, ch - 1);
        }
      }
    }

    ctx.restore();
  }

  _drawUnderline(ctx, x, y, w, kind, color) {
    ctx.save();
    ctx.strokeStyle = color;
    ctx.fillStyle = color;
    ctx.lineWidth = 1;
    if (kind === 1) {
      ctx.fillRect(x, y, w, 1);
    } else if (kind === 2) {
      ctx.fillRect(x, y - 2, w, 1);
      ctx.fillRect(x, y, w, 1);
    } else if (kind === 3) {
      ctx.beginPath();
      const step = 3;
      const amp = 1.6;
      for (let px = 0; px <= w; px += 1) {
        const py = y - 0.5 + Math.sin(((x + px) / step) * Math.PI) * amp;
        if (px === 0) ctx.moveTo(x + px, py);
        else ctx.lineTo(x + px, py);
      }
      ctx.stroke();
    } else if (kind === 4) {
      ctx.setLineDash([1.5, 2]);
      ctx.beginPath();
      ctx.moveTo(x, y + 0.5);
      ctx.lineTo(x + w, y + 0.5);
      ctx.stroke();
    } else if (kind === 5) {
      ctx.setLineDash([4, 2.5]);
      ctx.beginPath();
      ctx.moveTo(x, y + 0.5);
      ctx.lineTo(x + w, y + 0.5);
      ctx.stroke();
    }
    ctx.restore();
  }

  _cellFromPointer(e) {
    const rect = this.canvas.getBoundingClientRect();
    const px = Math.max(0, e.clientX - rect.left - this.paddingX);
    const py = Math.max(0, e.clientY - rect.top - this.paddingY);
    const col = Math.max(0, Math.min(this.cols - 1, Math.floor(px / this.cellW)));
    const row = Math.max(0, Math.min(this.rows - 1, Math.floor(py / this.cellH)));
    const boundary = Math.max(0, Math.min(this.cols, Math.round(px / this.cellW)));
    return { row, col, boundary, pixelX: Math.max(1, Math.round(px)), pixelY: Math.max(1, Math.round(py)) };
  }

  _linkAt(row, col) {
    const snap = this.snapshot;
    if (!snap || row < 0 || row >= snap.rows || col < 0 || col >= snap.cols) return null;
    const off = snap.cellsOffset + (row * snap.cols + col) * 32;
    const lens = snap.dv.getUint32(off + 20, true);
    const linkLen = (lens >>> 16) & 0xffff;
    if (!linkLen) return null;
    return snap.readStr(snap.dv.getUint32(off + 24, true), linkLen);
  }

  _mouseModifiers(e) {
    return (e.shiftKey ? 4 : 0) | (e.altKey ? 8 : 0) | (e.ctrlKey ? 16 : 0);
  }

  _keyModifiers(e) {
    return (e.shiftKey ? 1 : 0) | (e.altKey ? 2 : 0) | (e.ctrlKey ? 4 : 0) | (e.metaKey ? 8 : 0);
  }

  _emitBytes(bytes) {
    if (bytes && bytes.length > 0) {
      this.onInputBytes?.(bytes);
    }
  }

  _bindEvents() {
    // Focus management
    this.stage.addEventListener("pointerdown", () => this.focus());

    this.input.addEventListener("focus", () => {
      this.focused = true;
      this._emitBytes(this.terminal.encodeFocus(true));
      this.requestRender();
    });

    this.input.addEventListener("blur", () => {
      this.focused = false;
      this._emitBytes(this.terminal.encodeFocus(false));
      this.requestRender();
    });

    // IME composition
    this.input.addEventListener("compositionstart", () => {
      this.composing = true;
    });
    this.input.addEventListener("compositionend", (e) => {
      this.composing = false;
      if (e.data) {
        this._emitBytes(this.terminal.encodeKey(e.data, 0, 0, 0));
      }
      this.input.value = "";
    });

    // Mobile virtual keyboards often deliver characters via `input` instead of printable `keydown`.
    this.input.addEventListener("input", (e) => {
      if (this.composing || e.isComposing) return;
      if (e.inputType === "deleteContentBackward") {
        this.terminal.followTail();
        this._emitBytes(this.terminal.encodeKey("", KEY_CODES.Backspace, 0, 0));
        this.input.value = "";
        this.requestRender();
        return;
      }
      const text = e.data || this.input.value;
      if (text) {
        this.terminal.followTail();
        this._emitBytes(this.terminal.encodeKey(text, 0, 0, 0));
        this.input.value = "";
        this.requestRender();
      }
    });

    // Paste
    this.input.addEventListener("paste", (e) => {
      e.preventDefault();
      const text = e.clipboardData?.getData("text/plain");
      if (text) {
        this.terminal.followTail();
        this._emitBytes(this.terminal.encodePaste(text));
        this.requestRender();
      }
    });

    // Keyboard input
    this.input.addEventListener("keydown", (e) => {
      if (this.composing || e.isComposing) return;

      const isMac = navigator.platform.toUpperCase().includes("MAC");
      const cmdOrCtrl = isMac ? e.metaKey : e.ctrlKey;

      // Cmd/Ctrl+F -> Find bar
      if (cmdOrCtrl && !e.shiftKey && !e.altKey && e.key.toLowerCase() === "f") {
        e.preventDefault();
        this.onOpenFind?.();
        return;
      }

      // Cmd/Ctrl+C -> Copy if selection exists (on Mac, Cmd+C always copies; on non-Mac, Ctrl+Shift+C or Ctrl+C with selection)
      if ((e.metaKey && e.key.toLowerCase() === "c") || (e.ctrlKey && e.shiftKey && e.key.toLowerCase() === "c")) {
        const copied = this.terminal.selectCopy();
        if (copied !== null && copied.length > 0) {
          e.preventDefault();
          this.onCopy?.(copied);
          return;
        }
        if (e.metaKey) return;
      }

      // Allow browser Cmd+V / Ctrl+Shift+V paste event to fire naturally
      if ((e.metaKey && e.key.toLowerCase() === "v") || (e.ctrlKey && e.shiftKey && e.key.toLowerCase() === "v")) {
        return;
      }

      // Allow browser Cmd+R / Cmd+L / Cmd+T / Cmd+W / Cmd+Shift+I
      if (e.metaKey) return;

      // Shift+PageUp / Shift+PageDown local scrollback
      if (e.shiftKey && (e.key === "PageUp" || e.key === "PageDown")) {
        e.preventDefault();
        this.terminal.scroll(e.key === "PageUp" ? Math.max(1, this.rows - 2) : -Math.max(1, this.rows - 2));
        this.requestRender();
        return;
      }

      // Ignore bare modifier presses
      if (["Shift", "Control", "Alt", "Meta", "CapsLock"].includes(e.key)) return;

      const mods = this._keyModifiers(e);
      let keyCode = KEY_CODES[e.key] ?? 0;
      let text = "";
      let shifted = 0;
      let baseLayout = 0;

      if (keyCode === 0) {
        if (e.key.length === 1) {
          keyCode = 200;
          text = e.key;
          const cp = e.key.codePointAt(0) ?? 0;
          if (e.shiftKey) shifted = cp;
          if (e.code?.startsWith("Key") && e.code.length === 4) {
            baseLayout = e.code.charCodeAt(3) + 32; // lowercase ASCII
            if (e.ctrlKey || e.altKey) text = String.fromCharCode(baseLayout);
          } else {
            baseLayout = cp;
          }
        } else {
          return;
        }
      }

      e.preventDefault();
      this.terminal.followTail();
      const bytes = this.terminal.encodeKey(text, keyCode, mods, e.repeat ? 1 : 0, shifted, baseLayout);
      this._emitBytes(bytes);
      this.input.value = "";
      this.requestRender();
    });

    // Mouse down -> either forward to TUI or start engine selection
    this.canvas.addEventListener("pointerdown", (e) => {
      this.focus();
      const pos = this._cellFromPointer(e);
      const snap = this.snapshot;

      // Cmd/Ctrl+Click on OSC 8 hyperlink
      if ((e.metaKey || e.ctrlKey) && e.button === 0) {
        const link = this._linkAt(pos.row, pos.col);
        if (link && (link.startsWith("https://") || link.startsWith("http://"))) {
          e.preventDefault();
          window.open(link, "_blank", "noopener,noreferrer");
          return;
        }
      }

      if (snap && snap.mouseMode > 0 && !e.shiftKey) {
        e.preventDefault();
        const button = e.button === 0 ? 0 : e.button === 1 ? 1 : 2;
        this.mouseButtonsDown = e.buttons;
        this.lastMouseCell = pos;
        this._emitBytes(
          this.terminal.encodeMouse(button, false, this._mouseModifiers(e), pos.col + 1, pos.row + 1, pos.pixelX, pos.pixelY)
        );
        return;
      }

      if (e.button !== 0) return;
      e.preventDefault();
      this.canvas.setPointerCapture(e.pointerId);

      // Single-finger touch swipes scroll history cleanly; a tap focuses the virtual keyboard.
      if (e.pointerType === "touch") {
        this.dragState = { mode: "touchScroll", lastY: e.clientY, remainder: 0, moved: false };
        return;
      }

      const granularity = e.altKey ? 3 : e.detail >= 3 ? 2 : e.detail === 2 ? 1 : 0;
      if (granularity === 1 || granularity === 2) {
        this.terminal.selectBegin(pos.row, pos.col, granularity);
        this.terminal.selectCommit();
        this.dragState = { mode: "granularity", granularity };
      } else {
        this.terminal.selectBegin(pos.row, pos.boundary, granularity);
        this.dragState = { mode: "drag", startRow: pos.row, startCol: pos.boundary, rectangular: e.altKey, moved: false };
      }
      this.requestRender();
    });

    this.canvas.addEventListener("pointermove", (e) => {
      const pos = this._cellFromPointer(e);
      const snap = this.snapshot;

      // OSC 8 hyperlink hover detection
      const link = this._linkAt(pos.row, pos.col);
      if (link !== this.hoverLink) {
        this.hoverLink = link;
        if (link) {
          if (this.linkTooltip) this.linkTooltip.textContent = `${link}  (⌘/Ctrl+Click to open)`;
          if (this.linkTooltip) this.linkTooltip.hidden = false;
          this.stage.style.cursor = "pointer";
        } else {
          if (this.linkTooltip) this.linkTooltip.hidden = true;
          this.stage.style.cursor = snap?.mouseMode > 0 ? "default" : "text";
        }
        this.onHoverLink?.(link);
        this.requestRender();
      }

      if (this.dragState) {
        if (this.dragState.mode === "touchScroll") {
          const dy = e.clientY - this.dragState.lastY;
          this.dragState.lastY = e.clientY;
          if (Math.abs(dy) > 2) this.dragState.moved = true;
          this.dragState.remainder += dy / Math.max(12, this.cellH);
          const lines = Math.trunc(this.dragState.remainder);
          if (lines !== 0) {
            this.dragState.remainder -= lines;
            this.terminal.scroll(lines);
            this.requestRender();
          }
          return;
        }
        if (this.dragState.mode === "drag") {
          if (pos.row !== this.dragState.startRow || pos.boundary !== this.dragState.startCol) {
            this.dragState.moved = true;
            this.terminal.selectRange(
              this.dragState.startRow,
              this.dragState.startCol,
              pos.row,
              pos.boundary,
              this.dragState.rectangular
            );
            this.requestRender();
          }
        } else {
          this.terminal.selectExtend(pos.row, pos.col);
          this.requestRender();
        }
        return;
      }

      if (snap && snap.mouseMode >= 1002 && !e.shiftKey) {
        const movedCell = !this.lastMouseCell || this.lastMouseCell.col !== pos.col || this.lastMouseCell.row !== pos.row;
        if (movedCell && (snap.mouseMode === 1003 || e.buttons > 0)) {
          this.lastMouseCell = pos;
          const btn = e.buttons & 1 ? 32 : e.buttons & 4 ? 33 : e.buttons & 2 ? 34 : 35;
          this._emitBytes(
            this.terminal.encodeMouse(btn, false, this._mouseModifiers(e), pos.col + 1, pos.row + 1, pos.pixelX, pos.pixelY)
          );
        }
      }
    });

    this.canvas.addEventListener("pointerup", (e) => {
      const pos = this._cellFromPointer(e);
      const snap = this.snapshot;

      if (this.dragState) {
        if (this.dragState.mode === "touchScroll") {
          if (!this.dragState.moved) {
            this.terminal.selectClear();
            this.focus();
          }
          this.dragState = null;
          this.requestRender();
          return;
        }
        if (this.dragState.mode === "drag" && !this.dragState.moved) {
          this.terminal.selectClear();
        } else {
          this.terminal.selectCommit();
        }
        this.dragState = null;
        this.requestRender();
        return;
      }

      if (snap && snap.mouseMode > 0 && snap.mouseMode !== 9 && !e.shiftKey) {
        const button = e.button === 0 ? 0 : e.button === 1 ? 1 : 2;
        this._emitBytes(
          this.terminal.encodeMouse(button, true, this._mouseModifiers(e), pos.col + 1, pos.row + 1, pos.pixelX, pos.pixelY)
        );
      }
    });

    this.canvas.addEventListener("pointerleave", () => {
      if (this.hoverLink) {
        this.hoverLink = null;
        if (this.linkTooltip) this.linkTooltip.hidden = true;
        this.requestRender();
      }
    });

    // Wheel -> either mouse reporting or scrollback
    this.canvas.addEventListener("wheel", (e) => {
      e.preventDefault();
      const snap = this.snapshot;
      if (snap && snap.mouseMode > 0 && !e.shiftKey) {
        const pos = this._cellFromPointer(e);
        const btn = e.deltaY < 0 ? 64 : 65;
        this._emitBytes(
          this.terminal.encodeMouse(btn, false, this._mouseModifiers(e), pos.col + 1, pos.row + 1, pos.pixelX, pos.pixelY)
        );
        return;
      }
      const deltaPixels = e.deltaMode === 1 ? e.deltaY * this.cellH : e.deltaY;
      this.wheelRemainder += deltaPixels / Math.max(12, this.cellH * 0.65);
      const lines = Math.trunc(this.wheelRemainder);
      if (lines !== 0) {
        this.wheelRemainder -= lines;
        // Negative deltaY (scroll up) scrolls back into older history (+delta)
        this.terminal.scroll(-lines);
        this.requestRender();
      }
    }, { passive: false });
  }
}
