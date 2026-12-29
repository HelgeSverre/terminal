// Built-in virtual shell, interactive TUI, Snake game, and procedural Kitty/Sixel/iTerm2 graphics generators.

const ESC = "\x1b";

// MARK: - Minimal pure-JS PNG & zlib encoders (for real Kitty f=100, Kitty o=z, iTerm2 OSC 1337)

const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    table[n] = c >>> 0;
  }
  return table;
})();

function crc32(bytes) {
  let c = 0xffffffff;
  for (let i = 0; i < bytes.length; i++) c = CRC_TABLE[(c ^ bytes[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

function adler32(bytes) {
  let a = 1, b = 0;
  for (let i = 0; i < bytes.length; i++) {
    a = (a + bytes[i]) % 65521;
    b = (b + a) % 65521;
  }
  return ((b << 16) | a) >>> 0;
}

// Synchronous RFC 1950 zlib stream using uncompressed DEFLATE blocks (works everywhere, zero async delay)
function zlibStore(raw) {
  const maxBlock = 65535;
  const blockCount = Math.max(1, Math.ceil(raw.length / maxBlock));
  const out = new Uint8Array(2 + raw.length + blockCount * 5 + 4);
  out[0] = 0x78;
  out[1] = 0x01;
  let pos = 2;
  let off = 0;
  for (let i = 0; i < blockCount; i++) {
    const len = Math.min(maxBlock, raw.length - off);
    const isFinal = i === blockCount - 1 ? 1 : 0;
    out[pos++] = isFinal;
    out[pos++] = len & 0xff;
    out[pos++] = (len >>> 8) & 0xff;
    const nlen = (~len) & 0xffff;
    out[pos++] = nlen & 0xff;
    out[pos++] = (nlen >>> 8) & 0xff;
    out.set(raw.subarray(off, off + len), pos);
    pos += len;
    off += len;
  }
  const sum = adler32(raw);
  out[pos++] = (sum >>> 24) & 0xff;
  out[pos++] = (sum >>> 16) & 0xff;
  out[pos++] = (sum >>> 8) & 0xff;
  out[pos++] = sum & 0xff;
  return out;
}

// Real DEFLATE zlib compression via browser CompressionStream when available (for testing dynamic Huffman in Swift DeflateInflater!)
async function zlibCompress(raw) {
  if (typeof CompressionStream !== "undefined") {
    try {
      const cs = new CompressionStream("deflate");
      const writer = cs.writable.getWriter();
      writer.write(raw);
      writer.close();
      const buf = await new Response(cs.readable).arrayBuffer();
      return new Uint8Array(buf);
    } catch {
      return zlibStore(raw);
    }
  }
  return zlibStore(raw);
}

function pngChunk(type, data) {
  const out = new Uint8Array(12 + data.length);
  const dv = new DataView(out.buffer);
  dv.setUint32(0, data.length, false);
  for (let i = 0; i < 4; i++) out[4 + i] = type.charCodeAt(i);
  out.set(data, 8);
  const crc = crc32(out.subarray(4, 8 + data.length));
  dv.setUint32(8 + data.length, crc, false);
  return out;
}

async function encodePNG(width, height, rgba) {
  const stride = 1 + width * 4;
  const raw = new Uint8Array(height * stride);
  for (let y = 0; y < height; y++) {
    raw[y * stride] = 0; // filter None
    raw.set(rgba.subarray(y * width * 4, (y + 1) * width * 4), y * stride + 1);
  }
  const ihdr = new Uint8Array(13);
  const dv = new DataView(ihdr.buffer);
  dv.setUint32(0, width, false);
  dv.setUint32(4, height, false);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 6; // RGBA
  const idat = await zlibCompress(raw);
  const sig = new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10]);
  const c1 = pngChunk("IHDR", ihdr);
  const c2 = pngChunk("IDAT", idat);
  const c3 = pngChunk("IEND", new Uint8Array(0));
  const out = new Uint8Array(sig.length + c1.length + c2.length + c3.length);
  out.set(sig, 0);
  out.set(c1, sig.length);
  out.set(c2, sig.length + c1.length);
  out.set(c3, sig.length + c1.length + c2.length);
  return out;
}

function toBase64(bytes) {
  let binary = "";
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    binary += String.fromCharCode(...bytes.subarray(i, i + chunk));
  }
  return btoa(binary);
}

function kittyChunks(headerParams, base64Payload) {
  const maxChunk = 4096;
  let seq = "";
  for (let i = 0; i < base64Payload.length; i += maxChunk) {
    const slice = base64Payload.slice(i, i + maxChunk);
    const more = i + maxChunk < base64Payload.length ? 1 : 0;
    if (i === 0) {
      seq += `${ESC}_G${headerParams},m=${more};${slice}${ESC}\\`;
    } else {
      seq += `${ESC}_Gm=${more};${slice}${ESC}\\`;
    }
  }
  return seq;
}

// MARK: - Procedural images

function makePlasmaRGBA(w, h, phase = 0) {
  const rgba = new Uint8Array(w * h * 4);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const nx = x / w;
      const ny = y / h;
      const v =
        Math.sin(nx * 9 + phase) +
        Math.sin(ny * 7 - phase * 0.8) +
        Math.sin((nx + ny) * 8 + phase * 1.2) +
        Math.sin(Math.hypot(nx - 0.5, ny - 0.5) * 14 - phase * 1.5);
      const r = Math.round(128 + 127 * Math.sin(v * 0.9 + 0.2));
      const g = Math.round(128 + 127 * Math.sin(v * 0.9 + 2.2));
      const b = Math.round(128 + 127 * Math.sin(v * 0.9 + 4.3));
      const idx = (y * w + x) * 4;
      rgba[idx] = r;
      rgba[idx + 1] = g;
      rgba[idx + 2] = b;
      rgba[idx + 3] = 255;
    }
  }
  return rgba;
}

function makeMandelbrotRGBA(w, h) {
  const rgba = new Uint8Array(w * h * 4);
  for (let y = 0; y < h; y++) {
    const ci = (y / h - 0.5) * 2.2;
    for (let x = 0; x < w; x++) {
      const cr = (x / w - 0.68) * 3.1;
      let zr = 0, zi = 0, iter = 0;
      const maxIter = 48;
      while (zr * zr + zi * zi <= 4 && iter < maxIter) {
        const nextR = zr * zr - zi * zi + cr;
        zi = 2 * zr * zi + ci;
        zr = nextR;
        iter++;
      }
      const idx = (y * w + x) * 4;
      if (iter === maxIter) {
        rgba[idx] = 12; rgba[idx + 1] = 15; rgba[idx + 2] = 26; rgba[idx + 3] = 255;
      } else {
        const t = iter / maxIter;
        rgba[idx] = Math.round(9 * (1 - t) * t * t * t * 255 + 40 * t);
        rgba[idx + 1] = Math.round(15 * (1 - t) * (1 - t) * t * t * 255 + 80 * t);
        rgba[idx + 2] = Math.round(8.5 * (1 - t) * (1 - t) * (1 - t) * t * 255 + 140 * t);
        rgba[idx + 3] = 255;
      }
    }
  }
  return rgba;
}

function makeBadgeRGBA(w, h) {
  // Charcoal + warm yellow (#facc15) geometric Helge Terminal emblem
  const rgba = new Uint8Array(w * h * 4);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const idx = (y * w + x) * 4;
      const border = x < 3 || y < 3 || x >= w - 3 || y >= h - 3;
      const u = x / w, v = y / h;
      // Draw stylized ">_" mark in #facc15 on #111113 charcoal
      const chevronTop = Math.abs((v - 0.28) - (u - 0.24) * 1.1) < 0.055 && u >= 0.22 && u <= 0.44 && v <= 0.52;
      const chevronBot = Math.abs((0.72 - v) - (u - 0.24) * 1.1) < 0.055 && u >= 0.22 && u <= 0.44 && v >= 0.48;
      const underscore = v >= 0.62 && v <= 0.72 && u >= 0.52 && u <= 0.78;
      if (border) {
        rgba[idx] = 250; rgba[idx + 1] = 204; rgba[idx + 2] = 21; rgba[idx + 3] = 255;
      } else if (chevronTop || chevronBot || underscore) {
        rgba[idx] = 250; rgba[idx + 1] = 204; rgba[idx + 2] = 21; rgba[idx + 3] = 255;
      } else {
        const shade = Math.round(14 + v * 12);
        rgba[idx] = shade; rgba[idx + 1] = shade; rgba[idx + 2] = shade + 2; rgba[idx + 3] = 255;
      }
    }
  }
  return rgba;
}

function makeSixelWave(width = 216, bands = 14) {
  const palette = [
    [98, 28, 45], [100, 58, 22], [98, 86, 25], [30, 88, 52],
    [22, 78, 96], [38, 52, 98], [68, 35, 96], [96, 36, 78],
  ];
  let out = `${ESC}P0;1q"1;1;${width};${bands * 6}`;
  palette.forEach(([r, g, b], i) => { out += `#${i};2;${r};${g};${b}`; });
  for (let band = 0; band < bands; band++) {
    for (let c = 0; c < palette.length; c++) {
      let rowStr = `#${c}`;
      let any = false;
      for (let x = 0; x < width; x++) {
        let bits = 0;
        for (let dy = 0; dy < 6; dy++) {
          const y = band * 6 + dy;
          const wave = Math.sin(x * 0.045 + y * 0.06) + Math.cos(x * 0.025 - y * 0.09);
          const colorIdx = Math.abs(Math.floor((wave + 2) * 2.1 + x / 32)) % palette.length;
          if (colorIdx === c) bits |= 1 << dy;
        }
        if (bits) any = true;
        rowStr += String.fromCharCode(63 + bits);
      }
      if (any) out += rowStr + "$";
    }
    if (band < bands - 1) out += "-";
  }
  return out + `${ESC}\\`;
}

// MARK: - Static ANSI scenario payloads

export function buildColorsScenario() {
  let out = `${ESC}[2J${ESC}[H${ESC}]2;SGR & TrueColor Matrix${ESC}\\`;
  out += `${ESC}[1;38;2;94;162;255m══ SGR Attributes, 256-Color Cube & 24-bit TrueColor ══${ESC}[0m\r\n\r\n`;

  // Text attributes
  out += `  ${ESC}[1mBold${ESC}[0m  ${ESC}[2mFaint/Dim${ESC}[0m  ${ESC}[3mItalic${ESC}[0m  ${ESC}[1;3mBold Italic${ESC}[0m  ${ESC}[7mInverse${ESC}[0m  ${ESC}[9mStrikethrough${ESC}[0m  ${ESC}[53mOverline${ESC}[0m  ${ESC}[5mBlinking${ESC}[0m\r\n\r\n`;

  // All 5 underline styles with SGR 58 underline colors
  out += `  Underlines: `;
  out += `${ESC}[4:1;58;2;96;165;250mSingle${ESC}[0m  `;
  out += `${ESC}[4:2;58;2;74;222;128mDouble${ESC}[0m  `;
  out += `${ESC}[4:3;58;2;248;113;113mCurly (diagnostics)${ESC}[0m  `;
  out += `${ESC}[4:4;58;2;250;204;21mDotted${ESC}[0m  `;
  out += `${ESC}[4:5;58;2;192;132;252mDashed${ESC}[0m\r\n\r\n`;

  // 16 ANSI colors
  out += `  ANSI 0–15:  `;
  for (let i = 0; i < 8; i++) out += `${ESC}[48;5;${i}m   ${ESC}[0m`;
  out += "  ";
  for (let i = 8; i < 16; i++) out += `${ESC}[48;5;${i}m   ${ESC}[0m`;
  out += "\r\n\r\n";

  // 24-bit smooth rainbow gradient (3 rows)
  out += `  24-bit TrueColor Gradient (SGR 38;2 / 48;2):\r\n`;
  const steps = 68;
  for (let row = 0; row < 3; row++) {
    out += "  ";
    for (let i = 0; i < steps; i++) {
      const h = (i / steps) * 360;
      const l = row === 0 ? 0.62 : row === 1 ? 0.48 : 0.34;
      const [r, g, b] = hslToRgb(h, 0.88, l);
      out += `${ESC}[48;2;${r};${g};${b}m ${ESC}[0m`;
    }
    out += "\r\n";
  }
  out += "\r\n";

  // 256-color palette strip
  out += `  256-Color Extended Cube (16–231) & Grayscale (232–255):\r\n  `;
  for (let i = 16; i < 232; i++) {
    out += `${ESC}[48;5;${i}m ${ESC}[0m`;
    if ((i - 15) % 36 === 0 && i < 231) out += "\r\n  ";
  }
  out += "\r\n  ";
  for (let i = 232; i <= 255; i++) out += `${ESC}[48;5;${i}m  ${ESC}[0m`;
  out += `${ESC}[0m\r\n`;
  return out;
}

export function buildUnicodeScenario() {
  let out = `${ESC}[2J${ESC}[H${ESC}]2;Unicode 18 Width & Grapheme Test${ESC}\\`;
  out += `${ESC}[1;38;2;56;189;248m══ Unicode 18.0.0 Width & UAX #29 Grapheme Cluster Parity ══${ESC}[0m\r\n\r\n`;

  const rows = [
    ["ASCII", "Hello, WebAssembly! 0123456789", "width=1/char"],
    ["CJK Wide", "日本語のターミナル実装テスト", "2 cells/ideograph"],
    ["Hangul", "웹어셈블리 터미널 엔진", "2 cells/syllable"],
    ["ZWJ Emoji", "👨‍👩‍👧‍👦 👩🏽‍🔬 🏳️‍🌈 🐻‍❄️ 🧑‍🚀", "single clusters"],
    ["Flags", "🇳🇴 🇯🇵 🇺🇸 🇩🇪 🇬🇧 🇺🇳", "regional pairs"],
    ["Combining", "e\u0301 a\u0308 n\u0303 Z\u0336\u0308 o\u0302\u0323", "zero-width marks"],
    ["Nerd Font", "\uf07b src/  \ue755 Swift  \ue0a0 main  \uf013", "Symbols Nerd Mono"],
    ["Box Draw", "┌───┬───┐  ╔═══╦═══╗  ╭───╮", "aligned columns"],
    ["Blocks", "▁▂▃▄▅▆▇█ ░▒▓█ ▀▄▌▐", "sparklines & shade"],
  ];

  out += `  ┌────────────┬────────────────────────────────┬────────────────────┐\r\n`;
  out += `  │ ${ESC}[1mCategory${ESC}[0m   │ ${ESC}[1mSample (aligned right border)${ESC}[0m  │ ${ESC}[1mEngine Note${ESC}[0m        │\r\n`;
  out += `  ├────────────┼────────────────────────────────┼────────────────────┤\r\n`;
  for (const [cat, sample, note] of rows) {
    out += `  │ ${ESC}[36m${cat.padEnd(10)}${ESC}[0m │ ${sample}${ESC}[49G│ ${ESC}[2m${note.padEnd(18)}${ESC}[0m │\r\n`;
  }
  out += `  └────────────┴────────────────────────────────┴────────────────────┘\r\n\r\n`;
  out += `  ${ESC}[2mNotice every vertical │ bar lines up at column 49 using TerminalEngine's pinned\r\n  Unicode 18.0.0 tables inside WebAssembly (not the browser's locale data).${ESC}[0m\r\n`;
  return out;
}

export async function buildGraphicsScenario() {
  let out = `${ESC}[2J${ESC}[H${ESC}]2;Graphics Protocols in Wasm${ESC}\\`;
  out += `${ESC}[1;1H${ESC}[1;38;2;244;114;182m══ All 3 Terminal Graphics Protocols Decoded Inside WebAssembly ══${ESC}[0m`;

  // Row 3: Top gallery headers
  out += `${ESC}[3;3H${ESC}[1;36m1. Kitty Graphics (f=32, o=z zlib DEFLATE)${ESC}[0m`;
  out += `${ESC}[3;50H${ESC}[1;33m2. Kitty PNG (f=100) + 8-frame Animation${ESC}[0m`;

  // Top-left (row 4, col 3): Kitty Mandelbrot zlib-compressed RGBA
  const mandelRGBA = makeMandelbrotRGBA(216, 126);
  const mandelZ = await zlibCompress(mandelRGBA);
  out += `${ESC}[4;3H` + kittyChunks("a=T,f=32,s=216,v=126,o=z,c=26,r=7,q=2", toBase64(mandelZ));

  // Top-right (row 4, col 50): Kitty Animated Plasma (PNG frame 0 + 7 zlib frames, loop)
  const animW = 128, animH = 96;
  const f0 = await encodePNG(animW, animH, makePlasmaRGBA(animW, animH, 0));
  out += `${ESC}[4;50H` + kittyChunks("a=T,i=77,f=100,c=24,r=7,q=2", toBase64(f0));
  for (let frame = 1; frame < 8; frame++) {
    const zf = await zlibCompress(makePlasmaRGBA(animW, animH, (frame / 8) * Math.PI * 2));
    out += kittyChunks(`a=f,i=77,f=32,s=${animW},v=${animH},o=z,z=90,q=2`, toBase64(zf));
  }
  out += `${ESC}_Ga=a,i=77,s=3,v=1,q=2;${ESC}\\`;

  // Row 13: Bottom gallery headers
  out += `${ESC}[13;3H${ESC}[1;32m3. Sixel Graphics (pure Swift SixelDecoder)${ESC}[0m`;
  out += `${ESC}[13;50H${ESC}[1;35m4. iTerm2 Inline Image (OSC 1337 PNG)${ESC}[0m`;

  // Bottom-left (row 14, col 3): Sixel Wave
  out += `${ESC}[14;3H` + makeSixelWave(224, 18);

  // Bottom-right (row 14, col 50): iTerm2 OSC 1337 Inline PNG
  const badgePNG = await encodePNG(168, 96, makeBadgeRGBA(168, 96));
  out += `${ESC}[14;50H${ESC}]1337;File=name=YmFkZ2UucG5n;inline=1;width=24;height=7:${toBase64(badgePNG)}${ESC}\\`;

  out += `${ESC}[22;3H${ESC}[2mTop-right plasma animates via tw_next_frame_delay(); all 4 images decoded natively inside Wasm.${ESC}[0m\r\n`;
  return out;
}

export function buildOsc66AndLinksScenario() {
  let out = `${ESC}[2J${ESC}[H${ESC}]2;OSC 66 Scaled Text & Protocol Events${ESC}\\`;
  out += `${ESC}[1;38;2;167;139;250m══ OSC 66 Text Sizing, OSC 8 Hyperlinks & Side-Channel Protocols ══${ESC}[0m\r\n\r\n`;

  // OSC 66 scaled headlines
  out += `  ${ESC}[1;38;2;96;165;250m${ESC}]66;s=2;Helge Terminal in WebAssembly${ESC}\\${ESC}[0m\r\n\r\n`;
  out += `  ${ESC}[1;38;2;74;222;128m${ESC}]66;s=3;Swift 6.4 -> WASI${ESC}\\${ESC}[0m\r\n\r\n\r\n`;

  // OSC 8 Hyperlinks
  out += `  ${ESC}[1mClickable OSC 8 Hyperlinks${ESC}[0m (hover to inspect, ⌘/Ctrl+Click to open):\r\n`;
  out += `    • ${ESC}[38;2;94;162;255m${ESC}]8;id=swift;https://www.swift.org/documentation/articles/wasm-getting-started.html${ESC}\\Swift WebAssembly Documentation${ESC}]8;;${ESC}\\${ESC}[0m\r\n`;
  out += `    • ${ESC}[38;2;52;211;153m${ESC}]8;id=kitty;https://sw.kovidgoyal.net/kitty/graphics-protocol/${ESC}\\Kitty Graphics Protocol Spec${ESC}]8;;${ESC}\\${ESC}[0m\r\n`;
  out += `    • ${ESC}[38;2;251;191;36m${ESC}]8;id=osc66;https://sw.kovidgoyal.net/kitty/text-sizing-protocol/${ESC}\\OSC 66 Text Sizing Spec${ESC}]8;;${ESC}\\${ESC}[0m\r\n\r\n`;

  // Trigger OSC 99 notification + OSC 52 clipboard write + BEL + DA1/DSR query!
  out += `  ${ESC}[1mSide-channel events emitted right now:${ESC}[0m\r\n`;
  out += `    • ${ESC}[33mOSC 99${ESC}[0m desktop notification (watch bottom-right toast!)\r\n`;
  out += `    • ${ESC}[36mOSC 52${ESC}[0m clipboard write request (logged in Inspector)\r\n`;
  out += `    • ${ESC}[35mBEL (0x07)${ESC}[0m visual bell flash\r\n`;
  out += `    • ${ESC}[32mDA1 (CSI c)${ESC}[0m query → check Terminal Replies in Inspector\r\n`;

  out += `${ESC}]99;i=wasm-demo:u=1:d=0:p=title;Hello from Swift Wasm${ESC}\\`;
  out += `${ESC}]99;i=wasm-demo:u=1:d=1:p=body;OSC 99 parsed by TerminalEngine inside WebAssembly!${ESC}\\`;
  out += `${ESC}]52;c;${btoa("Copied via OSC 52 from Helge Terminal Wasm!")}${ESC}\\`;
  out += `\x07`;
  out += `${ESC}[c`;
  return out;
}

export function buildReflowScenario() {
  let out = `${ESC}[2J${ESC}[H${ESC}]2;Reflow & Scrollback Stress${ESC}\\`;
  out += `${ESC}[1;38;2;251;191;36m══ Live Document Reflow Stress Test ══${ESC}[0m\r\n`;
  out += `${ESC}[2mTip: Uncheck "Auto-fit grid" in the Inspector and drag the Cols slider (24–160) to watch wrapped lines reflow live!${ESC}[0m\r\n\r\n`;

  const phrases = [
    "The quick brown fox jumps over the lazy dog while Swift's DocumentReflowTransaction packs logical lines cleanly across arbitrary viewport widths.",
    "Unicode-18 wide characters 日本語の折り返しテスト and emoji clusters 🚀🔥👨‍👩‍👧‍👦 stay intact across soft-wrapped boundaries without splitting continuation cells.",
    "Styled SGR runs including \x1b[1;38;2;94;162;255mTrueColor highlights\x1b[0m, \x1b[4:3;58;2;248;113;113mcurly underlines\x1b[0m, and \x1b]8;;https://example.com\x1b\\OSC 8 links\x1b]8;;\x1b\\ preserve exact metadata through resize.",
  ];
  for (let i = 1; i <= 120; i++) {
    const color = 31 + (i % 6);
    out += `${ESC}[1;${color}m[${String(i).padStart(3, "0")}]${ESC}[0m ${phrases[i % phrases.length]}\r\n`;
  }
  out += `\r\n${ESC}[1;32m✓ Populated 120 multi-line paragraphs into scrollback. Try resizing OR pressing Cmd/Ctrl+F to search "Reflow" or regex "\\[0[4-9][0-9]\\]"!${ESC}[0m\r\n`;
  return out;
}

function hslToRgb(h, s, l) {
  const c = (1 - Math.abs(2 * l - 1)) * s;
  const x = c * (1 - Math.abs(((h / 60) % 2) - 1));
  const m = l - c / 2;
  let r = 0, g = 0, b = 0;
  if (h < 60) [r, g, b] = [c, x, 0];
  else if (h < 120) [r, g, b] = [x, c, 0];
  else if (h < 180) [r, g, b] = [0, c, x];
  else if (h < 240) [r, g, b] = [0, x, c];
  else if (h < 300) [r, g, b] = [x, 0, c];
  else [r, g, b] = [c, 0, x];
  return [Math.round((r + m) * 255), Math.round((g + m) * 255), Math.round((b + m) * 255)];
}

// MARK: - Interactive Alt-Screen TUI (Mouse + Keyboard + Synchronized Output 2026)

class InteractiveTUI {
  constructor(shell) {
    this.shell = shell;
    this.tab = 0;
    this.tabs = ["Overview", "Mouse Lab", "Sync 2026"];
    this.hover = null;
    this.clicks = 0;
    this.slider = 62;
    this.samples = Array.from({ length: 36 }, (_, i) => Math.round(35 + 25 * Math.sin(i * 0.35)));
    this.lastEvent = "Move mouse or click buttons/tabs (q or Esc to exit)";
    this.timer = 0;
  }

  start() {
    this.shell.emit(`${ESC}[?1049h${ESC}[?25l${ESC}[?1000h${ESC}[?1003h${ESC}[?1006h${ESC}]2;Interactive TUI (Alt-Screen + SGR Mouse)${ESC}\\`);
    this.render();
    this.timer = window.setInterval(() => {
      this.samples.shift();
      const next = Math.max(5, Math.min(95, this.slider + Math.round((Math.random() - 0.5) * 28)));
      this.samples.push(next);
      this.render();
    }, 180);
  }

  stop() {
    if (this.timer) {
      clearInterval(this.timer);
      this.timer = 0;
    }
    this.shell.emit(`${ESC}[?1006l${ESC}[?1003l${ESC}[?1000l${ESC}[?25h${ESC}[?1049l`);
    this.shell.activeApp = null;
    this.shell.prompt();
  }

  onResize() {
    this.render();
  }

  onInput(text) {
    // Parse SGR mouse: ESC [ < btn ; x ; y (M|m)
    const mouseRe = /\x1b\[<(\d+);(\d+);(\d+)([Mm])/g;
    let m;
    let handledMouse = false;
    while ((m = mouseRe.exec(text)) !== null) {
      handledMouse = true;
      const btn = Number(m[1]);
      const col = Number(m[2]);
      const row = Number(m[3]);
      const press = m[4] === "M";
      this.hover = { col, row };

      if (btn === 64) {
        this.slider = Math.min(100, this.slider + 4);
        this.lastEvent = `Wheel UP at (${col},${row}) → load ${this.slider}%`;
      } else if (btn === 65) {
        this.slider = Math.max(0, this.slider - 4);
        this.lastEvent = `Wheel DOWN at (${col},${row}) → load ${this.slider}%`;
      } else if (press && btn === 0) {
        this.clicks++;
        // Check tabs on row 3
        if (row === 3) {
          if (col >= 3 && col <= 14) this.tab = 0;
          else if (col >= 16 && col <= 28) this.tab = 1;
          else if (col >= 30 && col <= 42) this.tab = 2;
        }
        // Check action buttons on row 15
        if (row === 15) {
          if (col >= 4 && col <= 21) {
            this.shell.emit(`${ESC}]99;i=tui:d=1;TUI Button Clicked (#${this.clicks})${ESC}\\`);
            this.lastEvent = "Triggered OSC 99 notification!";
          } else if (col >= 24 && col <= 38) {
            this.shell.emit("\x07");
            this.lastEvent = "Triggered BEL visual flash!";
          } else if (col >= 41 && col <= 54) {
            this.stop();
            return;
          }
        }
        // Check slider bar on row 12
        if (row === 12 && col >= 12 && col <= 52) {
          this.slider = Math.round(((col - 12) / 40) * 100);
          this.lastEvent = `Slider set to ${this.slider}%`;
        } else if (row !== 15) {
          this.lastEvent = `Click #${this.clicks} at col=${col}, row=${row}`;
        }
      } else if (btn === 35) {
        this.lastEvent = `Hover col=${col}, row=${row}`;
      }
      this.render();
    }
    if (handledMouse) return;

    if (text === "q" || text === "Q" || text === "\x03" || text === "\x1b") {
      this.stop();
      return;
    }
    if (text === "\t" || text === "\x1b[C") {
      this.tab = (this.tab + 1) % this.tabs.length;
      this.lastEvent = `Switched to tab: ${this.tabs[this.tab]}`;
    } else if (text === "\x1b[D") {
      this.tab = (this.tab + this.tabs.length - 1) % this.tabs.length;
      this.lastEvent = `Switched to tab: ${this.tabs[this.tab]}`;
    } else if (text === "+" || text === "=" || text === "\x1b[A") {
      this.slider = Math.min(100, this.slider + 5);
      this.lastEvent = `Slider → ${this.slider}%`;
    } else if (text === "-" || text === "\x1b[B") {
      this.slider = Math.max(0, this.slider - 5);
      this.lastEvent = `Slider → ${this.slider}%`;
    }
    this.render();
  }

  render() {
    const cols = Math.max(58, this.shell.cols);
    const rows = Math.max(19, this.shell.rows);
    const inner = cols - 2;
    const sparks = "▁▂▃▄▅▆▇█";

    // Synchronized Output (DEC mode 2026) prevents half-painted frames!
    let out = `${ESC}[?2026h${ESC}[H${ESC}[0m`;
    out += `${ESC}[38;2;250;204;21m╭${"─".repeat(inner)}╮${ESC}[0m\r\n`;
    const header = ` HELGE TERMINAL WASM — INTERACTIVE TUI (ALT-SCREEN + SGR MOUSE + SYNC 2026)`;
    out += `${ESC}[38;2;250;204;21m│${ESC}[1;38;2;230;230;230m${header.slice(0, inner).padEnd(inner)}${ESC}[0;38;2;250;204;21m│${ESC}[0m\r\n`;

    // Row 3: Tabs
    let tabLine = " ";
    this.tabs.forEach((name, idx) => {
      const label = ` ${idx + 1}. ${name} `;
      tabLine += idx === this.tab
        ? `${ESC}[1;48;2;250;204;21;38;2;10;10;11m${label}${ESC}[0m `
        : `${ESC}[48;2;27;28;31;38;2;180;181;186m${label}${ESC}[0m `;
    });
    out += `${ESC}[38;2;250;204;21m│${ESC}[0m${tabLine}${ESC}[${cols}G${ESC}[38;2;250;204;21m│${ESC}[0m\r\n`;
    out += `${ESC}[38;2;250;204;21m├${"─".repeat(inner)}┤${ESC}[0m\r\n`;

    // Body rows 5..17
    for (let r = 5; r <= rows - 2; r++) {
      out += `${ESC}[${r};1H${ESC}[38;2;250;204;21m│${ESC}[0m${" ".repeat(inner)}${ESC}[${r};${cols}H${ESC}[38;2;250;204;21m│${ESC}[0m`;
    }

    if (this.tab === 0) {
      out += `${ESC}[6;4H${ESC}[1;38;2;250;204;21mLive Sparkline (Mode 2026 Atomic Frames)${ESC}[0m`;
      let graph = "";
      for (const s of this.samples) {
        const ch = sparks[Math.min(7, Math.floor((s / 100) * 8))];
        const col = s > 75 ? "248;113;113" : s > 45 ? "250;204;21" : "74;222;128";
        graph += `${ESC}[38;2;${col}m${ch}`;
      }
      out += `${ESC}[8;4H[${graph}${ESC}[0m]  latest=${String(this.samples[this.samples.length - 1]).padStart(2)}%`;
      out += `${ESC}[10;4H${ESC}[2mClick or scroll wheel on the bar below (or press ↑/↓):${ESC}[0m`;
      const filled = Math.round((this.slider / 100) * 40);
      out += `${ESC}[12;4HLoad:  [${ESC}[38;2;250;204;21m${"█".repeat(filled)}${ESC}[38;2;34;35;38m${"░".repeat(40 - filled)}${ESC}[0m] ${String(this.slider).padStart(3)}%`;
    } else if (this.tab === 1) {
      out += `${ESC}[6;4H${ESC}[1;38;2;250;204;21mSGR Mouse Tracking Lab (?1000h + ?1003h + ?1006h)${ESC}[0m`;
      out += `${ESC}[8;4HPointer: ${this.hover ? `col=${this.hover.col}, row=${this.hover.row}` : "Move mouse across canvas"}`;
      out += `${ESC}[9;4HTotal clicks: ${ESC}[1;33m${this.clicks}${ESC}[0m   (Hold Shift to bypass mouse reporting for text selection)`;
      if (this.hover && this.hover.row >= 6 && this.hover.row <= rows - 3 && this.hover.col >= 3 && this.hover.col <= cols - 2) {
        out += `${ESC}[${this.hover.row};${this.hover.col}H${ESC}[48;2;250;204;21;38;2;10;10;11m+${ESC}[0m`;
      }
    } else {
      out += `${ESC}[6;4H${ESC}[1;38;2;250;204;21mSynchronized Output (DEC Private Mode 2026)${ESC}[0m`;
      out += `${ESC}[8;4HEvery frame of this TUI is wrapped in ${ESC}[33mCSI ? 2026 h ... CSI ? 2026 l${ESC}[0m.`;
      out += `${ESC}[9;4HWhile 2026 is active, ${ESC}[33mtw_snapshot()${ESC}[0m returns 0 so the canvas never tears.`;
      out += `${ESC}[11;4HGrid: ${cols}×${rows}   Tabs: ←/→ or click   Quit: q / Esc`;
    }

    // Row 15: Clickable buttons
    const hoverBtn1 = this.hover?.row === 15 && this.hover.col >= 4 && this.hover.col <= 21;
    const hoverBtn2 = this.hover?.row === 15 && this.hover.col >= 24 && this.hover.col <= 38;
    const hoverBtn3 = this.hover?.row === 15 && this.hover.col >= 41 && this.hover.col <= 54;
    out += `${ESC}[15;4H${hoverBtn1 ? `${ESC}[48;2;250;204;21;38;2;10;10;11m` : `${ESC}[48;2;27;28;31;38;2;230;230;230m`} [ Notify OSC99 ] ${ESC}[0m`;
    out += `  ${hoverBtn2 ? `${ESC}[48;2;250;204;21;38;2;10;10;11m` : `${ESC}[48;2;27;28;31;38;2;250;204;21m`} [ Ring Bell ] ${ESC}[0m`;
    out += `  ${hoverBtn3 ? `${ESC}[48;2;239;68;68;38;2;255;255;255m` : `${ESC}[48;2;27;28;31;38;2;248;113;113m`} [ Exit TUI ] ${ESC}[0m`;

    // Footer status
    out += `${ESC}[${rows - 1};4H${ESC}[2mEvent: ${this.lastEvent.slice(0, inner - 10)}${ESC}[0m`;
    out += `${ESC}[${rows};1H${ESC}[38;2;250;204;21m╰${"─".repeat(inner)}╯${ESC}[0m`;
    out += `${ESC}[?2026l`;
    this.shell.emit(out);
  }
}

// MARK: - Playable Alt-Screen Snake Game

class SnakeGame {
  constructor(shell) {
    this.shell = shell;
    this.timer = 0;
    this.reset();
  }

  reset() {
    this.w = Math.max(24, Math.min(44, Math.floor((this.shell.cols - 6) / 2)));
    this.h = Math.max(12, Math.min(22, this.shell.rows - 6));
    const cx = Math.floor(this.w / 2), cy = Math.floor(this.h / 2);
    this.snake = [{ x: cx, y: cy }, { x: cx - 1, y: cy }, { x: cx - 2, y: cy }];
    this.dir = { x: 1, y: 0 };
    this.nextDir = { x: 1, y: 0 };
    this.score = 0;
    this.gameOver = false;
    this.placeFood();
  }

  placeFood() {
    for (let tries = 0; tries < 200; tries++) {
      const fx = Math.floor(Math.random() * this.w);
      const fy = Math.floor(Math.random() * this.h);
      if (!this.snake.some((s) => s.x === fx && s.y === fy)) {
        this.food = { x: fx, y: fy };
        return;
      }
    }
    this.food = { x: 0, y: 0 };
  }

  start() {
    this.shell.emit(`${ESC}[?1049h${ESC}[?25l${ESC}]2;Snake (Alt-Screen Game in Wasm)${ESC}\\`);
    this.render();
    this.timer = window.setInterval(() => this.tick(), 110);
  }

  stop() {
    if (this.timer) { clearInterval(this.timer); this.timer = 0; }
    this.shell.emit(`${ESC}[?25h${ESC}[?1049l`);
    this.shell.activeApp = null;
    this.shell.prompt();
  }

  onResize() {
    this.render();
  }

  onInput(text) {
    if (text === "q" || text === "Q" || text === "\x03" || text === "\x1b") { this.stop(); return; }
    if (this.gameOver && (text === "r" || text === "R" || text === "\r" || text === " ")) {
      this.reset();
      this.render();
      return;
    }
    if ((text === "\x1b[A" || text === "w" || text === "k") && this.dir.y !== 1) this.nextDir = { x: 0, y: -1 };
    else if ((text === "\x1b[B" || text === "s" || text === "j") && this.dir.y !== -1) this.nextDir = { x: 0, y: 1 };
    else if ((text === "\x1b[D" || text === "a" || text === "h") && this.dir.x !== 1) this.nextDir = { x: -1, y: 0 };
    else if ((text === "\x1b[C" || text === "d" || text === "l") && this.dir.x !== -1) this.nextDir = { x: 1, y: 0 };
  }

  tick() {
    if (this.gameOver) return;
    this.dir = this.nextDir;
    const head = { x: this.snake[0].x + this.dir.x, y: this.snake[0].y + this.dir.y };
    if (head.x < 0 || head.x >= this.w || head.y < 0 || head.y >= this.h || this.snake.some((s) => s.x === head.x && s.y === head.y)) {
      this.gameOver = true;
      this.shell.emit("\x07");
      this.render();
      return;
    }
    this.snake.unshift(head);
    if (head.x === this.food.x && head.y === this.food.y) {
      this.score += 10;
      this.placeFood();
    } else {
      this.snake.pop();
    }
    this.render();
  }

  render() {
    let out = `${ESC}[?2026h${ESC}[H${ESC}[2J`;
    out += `  ${ESC}[1;38;2;74;222;128mSNAKE${ESC}[0m   Score: ${ESC}[1;33m${this.score}${ESC}[0m   ${ESC}[2mArrows/WASD to steer · r restart · q quit${ESC}[0m\r\n`;
    out += `  ${ESC}[38;2;100;116;139m┌${"──".repeat(this.w)}┐${ESC}[0m\r\n`;
    const bodySet = new Set(this.snake.slice(1).map((s) => `${s.x},${s.y}`));
    const head = this.snake[0];
    for (let y = 0; y < this.h; y++) {
      let line = `  ${ESC}[38;2;100;116;139m│${ESC}[0m`;
      for (let x = 0; x < this.w; x++) {
        if (x === head.x && y === head.y) line += `${ESC}[48;2;74;222;128;38;2;15;23;42m◉ ${ESC}[0m`;
        else if (bodySet.has(`${x},${y}`)) line += `${ESC}[48;2;34;197;94m  ${ESC}[0m`;
        else if (x === this.food.x && y === this.food.y) line += `${ESC}[38;2;248;113;113m🍎${ESC}[0m`;
        else line += "  ";
      }
      line += `${ESC}[38;2;100;116;139m│${ESC}[0m\r\n`;
      out += line;
    }
    out += `  ${ESC}[38;2;100;116;139m└${"──".repeat(this.w)}┘${ESC}[0m\r\n`;
    if (this.gameOver) {
      out += `\r\n  ${ESC}[1;38;2;248;113;113mGAME OVER!${ESC}[0m Final score: ${ESC}[1;33m${this.score}${ESC}[0m — press ${ESC}[1mr${ESC}[0m to play again or ${ESC}[1mq${ESC}[0m to exit.`;
    }
    out += `${ESC}[?2026l`;
    this.shell.emit(out);
  }
}

// MARK: - Virtual In-Browser Shell

const VIRTUAL_FILES = {
  "README.md": [
    "# Helge Terminal — WebAssembly Experiment",
    "",
    "You are interacting with the real Swift `TerminalEngine` compiled to",
    "`wasm32-unknown-wasip1` (using FoundationEssentials, no ICU).",
    "",
    "Try commands: neofetch, colors, unicode, graphics, osc66, tui, snake, reflow, bench",
  ].join("\n"),
  "architecture.txt": [
    "Swift TerminalEngine (~18.5k LOC)  -->  TerminalWasm.wasm (binary TWB1 snapshots)",
    "Browser JS Host (Canvas 2D + WASI) -->  Zero-JSON cell rendering + Kitty/Sixel/iTerm2",
    "Optional Local PTY Bridge          -->  ws://127.0.0.1:8787/pty via `just wasm-demo`",
  ].join("\n"),
  "notes.log": [
    "[INFO] Pure-Swift RFC 1951 DEFLATE inflater active (Compression.framework replaced)",
    "[INFO] Unicode 18.0.0 grapheme & width tables compiled into Wasm linear memory",
    "[INFO] Thompson NFA search engine ready (press Cmd/Ctrl+F)",
  ].join("\n"),
};

const COMMAND_LIST = [
  "help", "neofetch", "colors", "unicode", "graphics", "osc66", "tui", "snake",
  "reflow", "bench", "ls", "cat", "echo", "pwd", "date", "uname", "history", "clear", "reset",
];

export class WasmVirtualShell {
  constructor({ emit, onBench, getStats }) {
    this.emit = emit;
    this.onBench = onBench;
    this.getStats = getStats;
    this.cols = 80;
    this.rows = 24;
    this.cwd = "~/wasm-terminal";
    this.line = "";
    this.cursor = 0;
    this.history = [];
    this.historyIdx = -1;
    this.activeApp = null;
  }

  resize(cols, rows) {
    this.cols = cols;
    this.rows = rows;
    this.activeApp?.onResize?.();
  }

  stopActiveApp() {
    if (this.activeApp) {
      this.activeApp.stop();
    }
  }

  welcome() {
    this.stopActiveApp();
    const stats = this.getStats?.() || {};
    const sizeLabel = stats.wasmMB ? `${stats.wasmMB} MB` : "loaded";
    const initLabel = stats.initMs ? `${stats.initMs.toFixed(0)} ms` : "ready";
    let out = `${ESC}[2J${ESC}[H${ESC}]2;Helge Terminal (Wasm Shell)${ESC}\\`;
    out += `${ESC}]7;file://wasm.local/Users/demo/wasm-terminal${ESC}\\`;
    if (this.cols >= 70) {
      out += `${ESC}[1;38;2;250;204;21m╭────────────────────────────────────────────────────────────────────╮${ESC}[0m\r\n`;
      out += `${ESC}[1;38;2;250;204;21m│${ESC}[0m  ${ESC}[1;38;2;250;204;21m>_${ESC}[0m  ${ESC}[1;38;2;230;230;230mHelge Terminal — Swift TerminalEngine in WebAssembly${ESC}[0m          ${ESC}[1;38;2;250;204;21m│${ESC}[0m\r\n`;
      out += `${ESC}[1;38;2;250;204;21m│${ESC}[0m      ${ESC}[2mObel Mono · wasm32-unknown-wasip1 · ${sizeLabel} · Init: ${initLabel}${ESC}[0m${ESC}[70G${ESC}[1;38;2;250;204;21m│${ESC}[0m\r\n`;
      out += `${ESC}[1;38;2;250;204;21m╰────────────────────────────────────────────────────────────────────╯${ESC}[0m\r\n\r\n`;
      out += `  Type ${ESC}[1;38;2;250;204;21mhelp${ESC}[0m, ${ESC}[1;38;2;250;204;21mneofetch${ESC}[0m, ${ESC}[1;38;2;250;204;21mgraphics${ESC}[0m, ${ESC}[1;38;2;250;204;21mtui${ESC}[0m, ${ESC}[1;38;2;250;204;21msnake${ESC}[0m, ${ESC}[1;38;2;250;204;21mbench${ESC}[0m — or click a scenario above.\r\n\r\n`;
    } else {
      const inner = Math.max(24, Math.min(this.cols - 2, 54));
      const bar = "─".repeat(inner);
      const titleLine = inner >= 40 ? " >_  Helge Terminal (Swift Wasm)" : " >_  Helge Terminal";
      const metaLine = inner >= 40
        ? `     wasm32-wasip1 · ${sizeLabel} · ${initLabel}`
        : `     ${sizeLabel} · Init ${initLabel}`;
      out += `${ESC}[1;38;2;250;204;21m╭${bar}╮${ESC}[0m\r\n`;
      out += `${ESC}[1;38;2;250;204;21m│${ESC}[0m${ESC}[1;38;2;230;230;230m${titleLine.slice(0, inner).padEnd(inner)}${ESC}[0m${ESC}[1;38;2;250;204;21m│${ESC}[0m\r\n`;
      out += `${ESC}[1;38;2;250;204;21m│${ESC}[0m${ESC}[2m${metaLine.slice(0, inner).padEnd(inner)}${ESC}[0m${ESC}[1;38;2;250;204;21m│${ESC}[0m\r\n`;
      out += `${ESC}[1;38;2;250;204;21m╰${bar}╯${ESC}[0m\r\n\r\n`;
      out += `Type ${ESC}[1;38;2;250;204;21mhelp${ESC}[0m, ${ESC}[1;38;2;250;204;21mgraphics${ESC}[0m, ${ESC}[1;38;2;250;204;21mtui${ESC}[0m, ${ESC}[1;38;2;250;204;21mbench${ESC}[0m or tap a scenario.\r\n\r\n`;
    }
    this.emit(out);
    this.prompt();
  }

  prompt(exitCode = null) {
    let seq = "";
    if (exitCode !== null) seq += `${ESC}]133;D;${exitCode}${ESC}\\`;
    seq += `${ESC}]133;A${ESC}\\`;
    seq += `${ESC}[1;38;2;250;204;21mhelge@wasm${ESC}[0m ${ESC}[38;2;142;143;150m\uf07b${ESC}[0m ${ESC}[38;2;96;165;250m${this.cwd}${ESC}[0m ${ESC}[1;38;2;250;204;21m❯${ESC}[0m `;
    seq += `${ESC}]133;B${ESC}\\`;
    this.line = "";
    this.cursor = 0;
    this.historyIdx = -1;
    this.emit(seq);
  }

  _redrawLine() {
    let out = `\r${ESC}[K${ESC}[1;38;2;250;204;21mhelge@wasm${ESC}[0m ${ESC}[38;2;142;143;150m\uf07b${ESC}[0m ${ESC}[38;2;96;165;250m${this.cwd}${ESC}[0m ${ESC}[1;38;2;250;204;21m❯${ESC}[0m ${this.line}`;
    const back = this.line.length - this.cursor;
    if (back > 0) out += `${ESC}[${back}D`;
    this.emit(out);
  }

  onInputBytes(bytes) {
    const text = new TextDecoder().decode(bytes);
    if (this.activeApp) {
      this.activeApp.onInput(text);
      return;
    }

    // Handle bracketed paste markers cleanly if enabled
    const cleaned = text.replace(/\x1b\[200~/g, "").replace(/\x1b\[201~/g, "");

    // Special escape sequences
    if (cleaned === "\x1b[A") { // Up
      if (this.history.length) {
        this.historyIdx = this.historyIdx < 0 ? this.history.length - 1 : Math.max(0, this.historyIdx - 1);
        this.line = this.history[this.historyIdx];
        this.cursor = this.line.length;
        this._redrawLine();
      }
      return;
    }
    if (cleaned === "\x1b[B") { // Down
      if (this.historyIdx >= 0) {
        this.historyIdx++;
        if (this.historyIdx >= this.history.length) {
          this.historyIdx = -1;
          this.line = "";
        } else {
          this.line = this.history[this.historyIdx];
        }
        this.cursor = this.line.length;
        this._redrawLine();
      }
      return;
    }
    if (cleaned === "\x1b[D") { // Left
      if (this.cursor > 0) { this.cursor--; this.emit(`${ESC}[D`); }
      return;
    }
    if (cleaned === "\x1b[C") { // Right
      if (this.cursor < this.line.length) { this.cursor++; this.emit(`${ESC}[C`); }
      return;
    }
    if (cleaned === "\x1b[H" || cleaned === "\x01") { // Home / Ctrl+A
      this.cursor = 0; this._redrawLine(); return;
    }
    if (cleaned === "\x1b[F" || cleaned === "\x05") { // End / Ctrl+E
      this.cursor = this.line.length; this._redrawLine(); return;
    }
    if (cleaned === "\x1b[3~") { // Delete
      if (this.cursor < this.line.length) {
        this.line = this.line.slice(0, this.cursor) + this.line.slice(this.cursor + 1);
        this._redrawLine();
      }
      return;
    }

    for (const ch of cleaned) {
      const code = ch.charCodeAt(0);
      if (ch === "\r" || ch === "\n") {
        const cmd = this.line;
        this.emit(`\r\n${ESC}]133;C${ESC}\\`);
        this.executeCommand(cmd);
        return;
      } else if (code === 127 || code === 8) { // Backspace
        if (this.cursor > 0) {
          this.line = this.line.slice(0, this.cursor - 1) + this.line.slice(this.cursor);
          this.cursor--;
          this._redrawLine();
        }
      } else if (code === 3) { // Ctrl+C
        this.emit("^C\r\n");
        this.prompt(130);
        return;
      } else if (code === 12) { // Ctrl+L
        this.emit(`${ESC}[2J${ESC}[H`);
        this.prompt();
        return;
      } else if (code === 21) { // Ctrl+U
        this.line = this.line.slice(this.cursor);
        this.cursor = 0;
        this._redrawLine();
      } else if (code === 11) { // Ctrl+K
        this.line = this.line.slice(0, this.cursor);
        this._redrawLine();
      } else if (ch === "\t") { // Tab autocomplete
        const matches = COMMAND_LIST.filter((c) => c.startsWith(this.line));
        if (matches.length === 1) {
          this.line = matches[0];
          this.cursor = this.line.length;
          this._redrawLine();
        } else if (matches.length > 1) {
          this.emit(`\r\n${matches.join("  ")}\r\n`);
          this._redrawLine();
        }
      } else if (code >= 32) {
        this.line = this.line.slice(0, this.cursor) + ch + this.line.slice(this.cursor);
        this.cursor += ch.length;
        this._redrawLine();
      }
    }
  }

  async runScenario(name) {
    this.stopActiveApp();
    switch (name) {
      case "welcome": this.welcome(); break;
      case "colors": this.emit(buildColorsScenario() + "\r\n"); this.prompt(0); break;
      case "unicode": this.emit(buildUnicodeScenario() + "\r\n"); this.prompt(0); break;
      case "graphics": this.emit((await buildGraphicsScenario()) + "\r\n"); this.prompt(0); break;
      case "osc66": this.emit(buildOsc66AndLinksScenario() + "\r\n"); this.prompt(0); break;
      case "reflow": this.emit(buildReflowScenario() + "\r\n"); this.prompt(0); break;
      case "tui":
        this.activeApp = new InteractiveTUI(this);
        this.activeApp.start();
        break;
      case "snake":
        this.activeApp = new SnakeGame(this);
        this.activeApp.start();
        break;
      case "bench":
        await this.onBench?.(5);
        this.prompt(0);
        break;
    }
  }

  async executeCommand(raw) {
    const trimmed = raw.trim();
    if (!trimmed) { this.prompt(); return; }
    this.history.push(trimmed);
    const parts = trimmed.split(/\s+/);
    const cmd = parts[0];
    const args = parts.slice(1);

    switch (cmd) {
      case "help":
        this.emit(
          `${ESC}[1mBuilt-in Wasm Shell Commands:${ESC}[0m\r\n` +
          `  ${ESC}[36mneofetch${ESC}[0m      System & Wasm engine summary with inline Kitty graphic\r\n` +
          `  ${ESC}[36mcolors${ESC}[0m        16/256/24-bit TrueColor, SGR attributes, all 5 underline styles\r\n` +
          `  ${ESC}[36municode${ESC}[0m       Unicode 18.0.0 width & grapheme cluster alignment table\r\n` +
          `  ${ESC}[36mgraphics${ESC}[0m      Kitty (zlib + PNG + animation) + Sixel + iTerm2 inline PNG\r\n` +
          `  ${ESC}[36mosc66${ESC}[0m         OSC 66 scaled text, OSC 8 links, OSC 99 toast, OSC 52, BEL\r\n` +
          `  ${ESC}[36mtui${ESC}[0m           Interactive alt-screen TUI with SGR mouse & Sync 2026\r\n` +
          `  ${ESC}[36msnake${ESC}[0m         Playable alt-screen Snake game\r\n` +
          `  ${ESC}[36mreflow${ESC}[0m        120 wrapped paragraphs for live resize/reflow & regex search\r\n` +
          `  ${ESC}[36mbench [MB]${ESC}[0m    Throughput benchmark directly into Wasm tw_feed()\r\n` +
          `  ${ESC}[36mls / cat${ESC}[0m      Inspect virtual files (${Object.keys(VIRTUAL_FILES).join(", ")})\r\n` +
          `  ${ESC}[36mclear / reset${ESC}[0m Clear screen or hard-reset emulator state\r\n`
        );
        this.prompt(0);
        return;

      case "neofetch": {
        const stats = this.getStats?.() || {};
        const badge = await encodePNG(128, 96, makeBadgeRGBA(128, 96));
        let out = "\r\n  " + kittyChunks("a=T,f=100,c=16,r=6,q=2", toBase64(badge));
        const info = [
          `${ESC}[1;38;2;250;204;21mhelge${ESC}[0m@${ESC}[1;38;2;230;230;230mterminal-wasm${ESC}[0m`,
          `─────────────────────────────`,
          `${ESC}[1;38;2;250;204;21mEngine:${ESC}[0m   Swift 6.4.4 TerminalEngine`,
          `${ESC}[1;38;2;250;204;21mFont:${ESC}[0m     Obel Mono + Symbols Nerd Mono`,
          `${ESC}[1;38;2;250;204;21mRuntime:${ESC}[0m  ${stats.wasmMB || "?"} MB binary · ${stats.memMB || "?"} MB heap`,
          `${ESC}[1;38;2;250;204;21mGrid:${ESC}[0m     ${this.cols}×${this.rows} · Unicode 18.0.0`,
        ];
        out += `${ESC}[5A`;
        info.forEach((line) => { out += `${ESC}[21G${line}\r\n`; });
        out += "\r\n";
        this.emit(out);
        this.prompt(0);
        return;
      }

      case "colors": await this.runScenario("colors"); return;
      case "unicode": await this.runScenario("unicode"); return;
      case "graphics": case "kitty": case "sixel": case "inline": await this.runScenario("graphics"); return;
      case "osc66": case "links": case "scale": await this.runScenario("osc66"); return;
      case "tui": await this.runScenario("tui"); return;
      case "snake": await this.runScenario("snake"); return;
      case "reflow": await this.runScenario("reflow"); return;

      case "bench": {
        const mb = Math.max(1, Math.min(25, Number(args[0]) || 5));
        await this.onBench?.(mb);
        this.prompt(0);
        return;
      }

      case "ls":
        this.emit(Object.keys(VIRTUAL_FILES).map((f) => `${ESC}[36m${f}${ESC}[0m`).join("   ") + "\r\n");
        this.prompt(0);
        return;

      case "cat": {
        const name = args[0];
        if (!name || !VIRTUAL_FILES[name]) {
          this.emit(`${ESC}[31mcat: ${name || "(missing)"}: No such file${ESC}[0m\r\n`);
          this.prompt(1);
        } else {
          this.emit(VIRTUAL_FILES[name].replace(/\n/g, "\r\n") + "\r\n");
          this.prompt(0);
        }
        return;
      }

      case "echo":
        this.emit(args.join(" ") + "\r\n");
        this.prompt(0);
        return;

      case "pwd":
        this.emit(`/Users/demo/wasm-terminal\r\n`);
        this.prompt(0);
        return;

      case "date":
        this.emit(new Date().toString() + "\r\n");
        this.prompt(0);
        return;

      case "uname":
        this.emit("WASI wasm32 HelgeTerminal-Engine 6.4.4-swift-wasm\r\n");
        this.prompt(0);
        return;

      case "history":
        this.history.forEach((h, i) => this.emit(`  ${String(i + 1).padStart(3)}  ${h}\r\n`));
        this.prompt(0);
        return;

      case "clear":
        this.emit(`${ESC}[2J${ESC}[H`);
        this.prompt(0);
        return;

      case "reset":
        this.emit(`${ESC}c`);
        this.welcome();
        return;

      default:
        this.emit(`${ESC}[31mzsh(wasm): command not found: ${cmd}${ESC}[0m  (try ${ESC}[36mhelp${ESC}[0m)\r\n`);
        this.prompt(127);
    }
  }
}
