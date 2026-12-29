export declare const MAGIC_TWB1: number;
export declare const TWB1_INLINE_SCALAR_BIT: number;

export interface WasmLoadOptions {
  onLog?: (fd: number, message: string) => void;
}

export interface WasmLoadStats {
  byteLength: number;
  fetchMs: number;
  initMs: number;
  totalMs: number;
}

export type WasmSource =
  | string
  | URL
  | Response
  | ArrayBuffer
  | ArrayBufferView
  | WebAssembly.Module;

export interface TerminalTheme {
  foreground: number;
  background: number;
  cursor: number;
  ansi?: readonly number[];
}

export interface TerminalImagePlacement {
  id: number;
  genLo: number;
  genHi: number;
  width: number;
  height: number;
  srcX: number;
  srcY: number;
  srcW: number;
  srcH: number;
  row: number;
  col: number;
  columns: number;
  rows: number;
  offX: number;
  offY: number;
  extentW: number;
  extentH: number;
  z: number;
  natural: boolean;
  stretch: boolean;
  placement: number;
}

export interface TerminalSnapshotFlags {
  followingTail: boolean;
  alternate: boolean;
  reverseVideo: boolean;
  bracketedPaste: boolean;
  focusReporting: boolean;
  applicationCursor: boolean;
  sgrMouse: boolean;
  atPrompt: boolean;
  inputReady: boolean;
  selectionCommitted: boolean;
  selectionRectangular: boolean;
}

export interface TerminalSnapshot {
  packMs: number;
  byteLength: number;
  revision: number;
  cols: number;
  rows: number;
  historyRows: number;
  scrollOffset: number;
  cursor: {
    row: number;
    col: number;
    shape: number;
    color: number;
    visible: boolean;
  };
  defaultFg: number;
  defaultBg: number;
  flags: TerminalSnapshotFlags;
  mouseMode: number;
  mouseEncoding: number;
  title: string;
  cwd: string;
  pointerShape: string;
  selectionCount: number;
  searchCount: number;
  images: TerminalImagePlacement[];
  buffer: ArrayBuffer;
  dv: DataView;
  u8: Uint8Array;
  cellsOffset: number;
  selectionOffset: number;
  searchOffset: number;
  stringsOffset: number;
  readStr(offset: number, length: number): string;
}

export interface TerminalSearchOptions {
  caseSensitive?: boolean;
  regex?: boolean;
  wholeWord?: boolean;
}

export interface TerminalSearchResult {
  total: number;
  position: number;
}

export interface TerminalEvents {
  bells: number;
  historyBytes: number;
  notifications: Array<{
    id: string | null;
    title: string;
    body: string;
    urgency: "low" | "normal" | "critical";
    closes: boolean;
  }>;
  clipboardWrites: Array<{
    id: number;
    text: string;
  }>;
  commands: Array<{
    kind: "promptStarted" | "promptInputReady" | "commandStarted" | "commandFinished";
    exitStatus: number | null;
    directory: string | null;
  }>;
  downloads: Array<{
    filename: string;
    byteCount: number;
  }>;
}

export declare function readCellText(snapshot: TerminalSnapshot, cellIndex: number): string;

export declare class WasmTerminalModule {
  readonly instance: WebAssembly.Instance;
  readonly module: WebAssembly.Module;
  readonly memory: WebAssembly.Memory;
  readonly stats: WasmLoadStats;
  readonly linearMemoryBytes: number;

  static load(source?: WasmSource, options?: WasmLoadOptions): Promise<WasmTerminalModule>;
  createTerminal(cols: number, rows: number): WasmTerminal;
}

export declare class WasmTerminal {
  readonly handle: number;

  destroy(): void;
  hardReset(): void;
  feed(input: string | Uint8Array, nowMs?: number): { consumed: number; ms: number };
  resize(cols: number, rows: number, cellWidth?: number, cellHeight?: number): boolean;
  scroll(delta: number): void;
  followTail(): void;
  clearDisplay(): number;
  setTheme(theme: TerminalTheme): void;
  nextFrameDelay(nowMs?: number): number;
  snapshot(nowMs?: number): TerminalSnapshot | null;
  imageRGBA(imageId: number, genLo: number, genHi: number): Uint8ClampedArray | null;
  takeReplies(): Uint8Array;
  encodeKey(
    text: string,
    keyCode: number,
    modifiers?: number,
    event?: number,
    shifted?: number,
    baseLayout?: number
  ): Uint8Array;
  encodePaste(text: string): Uint8Array;
  encodeFocus(focused: boolean): Uint8Array;
  encodeMouse(
    button: number,
    release: boolean,
    modifiers: number,
    col: number,
    row: number,
    pixelX: number,
    pixelY: number
  ): Uint8Array;
  selectBegin(row: number, col: number, granularity?: number): boolean;
  selectExtend(row: number, col: number): boolean;
  selectRange(
    startRow: number,
    startCol: number,
    endRow: number,
    endCol: number,
    rectangular?: boolean
  ): boolean;
  selectCommit(): boolean;
  selectClear(): void;
  selectCopy(): string | null;
  search(query: string, options?: TerminalSearchOptions): TerminalSearchResult;
  searchNavigate(older: boolean): TerminalSearchResult;
  searchClear(): void;
  takeEvents(): TerminalEvents | null;
  historyBytes(): number;
}
