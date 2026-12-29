import type { TerminalSnapshot, WasmTerminal } from "./index.js";

export interface TerminalCanvasViewOptions {
  stage: HTMLElement;
  canvas: HTMLCanvasElement;
  input: HTMLTextAreaElement;
  terminal: WasmTerminal;
  scrollbarTrack?: HTMLElement | null;
  scrollbarThumb?: HTMLElement | null;
  linkTooltip?: HTMLElement | null;
  fontFamily?: string;
  fontSize?: number;
  paddingX?: number;
  paddingY?: number;
  selectionColor?: string;
  onInputBytes?: (bytes: Uint8Array) => void;
  onResize?: (cols: number, rows: number, cellW: number, cellH: number) => void;
  onCopy?: (text: string) => void;
  onOpenFind?: () => void;
  onFrameMetrics?: (snapshot: TerminalSnapshot, drawMs: number) => void;
  onHoverLink?: (url: string | null) => void;
}

export declare class TerminalCanvasView {
  cols: number;
  rows: number;
  cellW: number;
  cellH: number;
  fontSize: number;
  autoFit: boolean;
  snapshot: TerminalSnapshot | null;

  constructor(options: TerminalCanvasViewOptions);
  destroy(): void;
  setSelectionColor(cssColor: string): void;
  remeasureFont(): void;
  setFontSize(px: number): void;
  setAutoFit(enabled: boolean): void;
  setManualGrid(cols: number, rows: number): void;
  fitToContainer(): void;
  focus(): void;
  requestRender(): void;
  renderNow(): void;
}
