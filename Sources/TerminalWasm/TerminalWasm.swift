#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import TerminalEngine

// MARK: - Instance table & shared output buffer

private final class WasmTerminalInstance {
  let core: TerminalEmulator
  var lastSnapshot: TerminalSnapshot?
  var pendingSearch: TerminalSearchToken?
  var lastMouseMode: Int = 0
  var lastMouseEncoding: Int = 0

  init(columns: Int, rows: Int) {
    self.core = TerminalEmulator(columns: columns, rows: rows)
    self.core.setIdentity(TerminalIdentity(name: "HelgeTerminal-Wasm", version: "0.8.2-wasm"))
    self.core.notificationsAvailable = true
  }

  func drainSelection() -> TerminalSelectionProgress {
    while true {
      let progress = core.advanceSelection()
      if case .pending = progress { continue }
      return progress
    }
  }
}

@main
enum WasmReactorEntry {
  static func main() {}
}

private enum WasmState {
  nonisolated(unsafe) static var nextHandle: Int32 = 1
  nonisolated(unsafe) static var instances: [Int32: WasmTerminalInstance] = [:]
  nonisolated(unsafe) static var outputBuffer = ContiguousArray<UInt8>()
}

private func setOutput(_ data: Data) -> Int32 {
  WasmState.outputBuffer.removeAll(keepingCapacity: true)
  WasmState.outputBuffer.append(contentsOf: data)
  return Int32(WasmState.outputBuffer.count)
}

private func setOutput(_ bytes: [UInt8]) -> Int32 {
  WasmState.outputBuffer.removeAll(keepingCapacity: true)
  WasmState.outputBuffer.append(contentsOf: bytes)
  return Int32(WasmState.outputBuffer.count)
}

private func setOutput(_ text: String) -> Int32 {
  WasmState.outputBuffer.removeAll(keepingCapacity: true)
  WasmState.outputBuffer.append(contentsOf: text.utf8)
  return Int32(WasmState.outputBuffer.count)
}

private func readString(_ ptr: UnsafePointer<UInt8>?, _ len: Int32) -> String {
  guard let ptr, len > 0 else { return "" }
  return String(decoding: UnsafeBufferPointer(start: ptr, count: Int(len)), as: UTF8.self)
}

// MARK: - Memory & shared output accessors

@_cdecl("tw_alloc")
public func tw_alloc(_ size: Int32) -> UnsafeMutableRawPointer? {
  guard size > 0 else { return nil }
  return UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
}

@_cdecl("tw_free")
public func tw_free(_ ptr: UnsafeMutableRawPointer?) {
  ptr?.deallocate()
}

@_cdecl("tw_output_ptr")
public func tw_output_ptr() -> UnsafePointer<UInt8>? {
  WasmState.outputBuffer.withUnsafeBufferPointer { $0.baseAddress }
}

@_cdecl("tw_output_len")
public func tw_output_len() -> Int32 {
  Int32(WasmState.outputBuffer.count)
}

// MARK: - Lifecycle

@_cdecl("tw_create")
public func tw_create(_ cols: Int32, _ rows: Int32) -> Int32 {
  let c = Int(cols), r = Int(rows)
  guard c > 0, r > 0, c <= 4096, r <= 4096, c <= 1_048_576 / r else { return 0 }
  let handle = WasmState.nextHandle
  WasmState.nextHandle &+= 1
  if WasmState.nextHandle <= 0 { WasmState.nextHandle = 1 }
  WasmState.instances[handle] = WasmTerminalInstance(columns: c, rows: r)
  return handle
}

@_cdecl("tw_destroy")
public func tw_destroy(_ handle: Int32) {
  WasmState.instances.removeValue(forKey: handle)
}

@_cdecl("tw_hard_reset")
public func tw_hard_reset(_ handle: Int32) {
  guard let inst = WasmState.instances[handle] else { return }
  inst.pendingSearch = nil
  inst.lastSnapshot = nil
  inst.core.hardReset()
}

// MARK: - Feed, resize, scroll, colors

@_cdecl("tw_feed")
public func tw_feed(_ handle: Int32, _ ptr: UnsafePointer<UInt8>?, _ len: Int32, _ nowMs: Double) -> Int32 {
  guard let inst = WasmState.instances[handle], len >= 0 else { return 0 }
  let now = UInt64(max(0, nowMs))
  let total = Int(len)
  var offset = 0
  while true {
    let repeating = inst.core.hasPendingWork
    guard offset < total || repeating else { break }
    let consumed = inst.core.feed(ptr.map { $0.advanced(by: offset) }, count: total - offset, now: now)
    offset += consumed
    if consumed == 0, !repeating { break }
  }
  return Int32(offset)
}

@_cdecl("tw_resize")
public func tw_resize(_ handle: Int32, _ cols: Int32, _ rows: Int32, _ cellWidth: Int32, _ cellHeight: Int32) -> Int32 {
  guard let inst = WasmState.instances[handle] else { return 0 }
  let c = Int(cols), r = Int(rows)
  let cw = max(1, min(512, Int(cellWidth)))
  let ch = max(1, min(512, Int(cellHeight)))
  return inst.core.resize(columns: c, rows: r, cellWidth: cw, cellHeight: ch) ? 1 : 0
}

@_cdecl("tw_scroll")
public func tw_scroll(_ handle: Int32, _ delta: Int32) {
  WasmState.instances[handle]?.core.scroll(Int(delta))
}

@_cdecl("tw_follow_tail")
public func tw_follow_tail(_ handle: Int32) {
  _ = WasmState.instances[handle]?.core.followTail()
}

@_cdecl("tw_clear_display")
public func tw_clear_display(_ handle: Int32) -> Int32 {
  guard let inst = WasmState.instances[handle] else { return 0 }
  return Int32(inst.core.clearDisplay())
}

@_cdecl("tw_set_theme")
public func tw_set_theme(
  _ handle: Int32,
  _ fg: UInt32,
  _ bg: UInt32,
  _ cursor: UInt32,
  _ ansiPtr: UnsafePointer<UInt32>?
) {
  guard let inst = WasmState.instances[handle] else { return }
  var ansi = TerminalColorScheme.standardANSI
  if let ansiPtr {
    ansi = (0..<16).map { ansiPtr[$0] & 0x00FF_FFFF }
  }
  let scheme = TerminalColorScheme(
    foreground: fg & 0x00FF_FFFF,
    background: bg & 0x00FF_FFFF,
    ansi: ansi,
    cursor: cursor & 0x00FF_FFFF)
  inst.core.setColorScheme(scheme)
}

@_cdecl("tw_next_frame_delay")
public func tw_next_frame_delay(_ handle: Int32, _ nowMs: Double) -> Int32 {
  guard let inst = WasmState.instances[handle] else { return -1 }
  let now = UInt64(max(0, nowMs))
  guard let due = inst.core.nextFrameTime(now: now) else { return -1 }
  return Int32(min(Int64(Int32.max), Int64(due > now ? due - now : 0)))
}

// MARK: - Binary render snapshot (TWB1)

private struct BinaryWriter {
  var bytes: ContiguousArray<UInt8>

  init(capacity: Int) {
    bytes = ContiguousArray<UInt8>()
    bytes.reserveCapacity(capacity)
  }

  @inline(__always)
  mutating func appendU32(_ value: UInt32) {
    var le = value.littleEndian
    withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
  }

  @inline(__always)
  mutating func appendI32(_ value: Int32) {
    appendU32(UInt32(bitPattern: value))
  }

  @inline(__always)
  mutating func patchU32(at offset: Int, _ value: UInt32) {
    let le = value.littleEndian
    bytes[offset] = UInt8(truncatingIfNeeded: le)
    bytes[offset + 1] = UInt8(truncatingIfNeeded: le >> 8)
    bytes[offset + 2] = UInt8(truncatingIfNeeded: le >> 16)
    bytes[offset + 3] = UInt8(truncatingIfNeeded: le >> 24)
  }
}

@inline(__always)
private func rgbFromArray(_ parts: [Int]) -> UInt32 {
  guard parts.count == 3 else { return 0 }
  let r = UInt32(min(255, max(0, parts[0])))
  let g = UInt32(min(255, max(0, parts[1])))
  let b = UInt32(min(255, max(0, parts[2])))
  return (r << 16) | (g << 8) | b
}

@inline(__always)
private func resolveColor(_ color: TerminalColor, palette: [UInt32], fallback: UInt32) -> (rgb: UInt32, isDefault: Bool) {
  switch color.packed >> 24 {
  case 2:
    return (color.packed & 0x00FF_FFFF, false)
  case 1:
    let idx = Int(color.packed & 0xFF)
    return (idx < palette.count ? palette[idx] : fallback, false)
  default:
    return (fallback, true)
  }
}

@_cdecl("tw_snapshot")
public func tw_snapshot(_ handle: Int32, _ nowMs: Double) -> Int32 {
  guard let inst = WasmState.instances[handle] else { return 0 }
  let now = UInt64(max(0, nowMs))
  let (maybeSnapshot, _) = inst.core.snapshotValue(scroll: nil, now: now)
  guard let snapshot = maybeSnapshot else { return 0 }
  inst.lastSnapshot = snapshot
  inst.lastMouseMode = snapshot.modes.mouse
  inst.lastMouseEncoding = snapshot.modes.mouse_encoding ?? (snapshot.modes.sgr_mouse ? 1006 : 0)

  let paletteRGB: [UInt32] = snapshot.palette.map(rgbFromArray)
  let defaultFg = rgbFromArray(snapshot.default_fg)
  let defaultBg = rgbFromArray(snapshot.default_bg)
  let cursorColor = snapshot.cursor_color ?? defaultFg

  let cols = snapshot.cols
  let rows = snapshot.rows.count
  let totalCells = cols * rows
  let selectionSegments = snapshot.selection.segments
  let activeSearch = snapshot.search
  let otherSearch = snapshot.search_matches
  let totalSearch = activeSearch.count + otherSearch.count
  let images = snapshot.images

  // String table accumulator
  var stringBytes = ContiguousArray<UInt8>()
  stringBytes.reserveCapacity(totalCells * 2 + 256)
  var linkIntern: [String: (offset: UInt32, len: UInt16)] = [:]

  @inline(__always)
  func internString(_ str: String) -> (offset: UInt32, len: UInt32) {
    guard !str.isEmpty else { return (0, 0) }
    let offset = UInt32(stringBytes.count)
    stringBytes.append(contentsOf: str.utf8)
    return (offset, UInt32(stringBytes.count) - offset)
  }

  @inline(__always)
  func internLink(_ str: String) -> (offset: UInt32, len: UInt16) {
    if let existing = linkIntern[str] { return existing }
    let offset = UInt32(stringBytes.count)
    let utf8 = str.utf8
    let clamped = min(utf8.count, Int(UInt16.max))
    stringBytes.append(contentsOf: utf8.prefix(clamped))
    let entry = (offset, UInt16(clamped))
    linkIntern[str] = entry
    return entry
  }

  let titleEntry = internString(snapshot.title)
  let cwdEntry = internString(snapshot.cwd ?? "")
  let pointerEntry = internString(snapshot.modes.pointer_shape ?? "")

  let headerBytes = 128
  let cellsOffset = headerBytes
  let selectionOffset = cellsOffset + totalCells * 32
  let searchOffset = selectionOffset + selectionSegments.count * 12
  let imagesOffset = searchOffset + totalSearch * 16
  let stringsOffset = imagesOffset + images.count * 80

  var writer = BinaryWriter(capacity: stringsOffset + totalCells * 2 + 256)

  // Header (32 * 4 = 128 bytes)
  writer.appendU32(0x3142_5754) // "TWB1"
  writer.appendU32(1)
  writer.appendU32(UInt32(truncatingIfNeeded: snapshot.revision))
  writer.appendU32(UInt32(truncatingIfNeeded: snapshot.revision >> 32))
  writer.appendI32(Int32(cols))
  writer.appendI32(Int32(rows))
  writer.appendI32(Int32(snapshot.history_rows))
  writer.appendI32(Int32(snapshot.scroll_offset))
  writer.appendI32(Int32(snapshot.cursor.row))
  writer.appendI32(Int32(snapshot.cursor.col))
  writer.appendI32(Int32(snapshot.cursor.shape))
  writer.appendU32(cursorColor)
  writer.appendU32(defaultFg)
  writer.appendU32(defaultBg)

  var flags: UInt32 = 0
  if snapshot.following_tail { flags |= 1 << 0 }
  if snapshot.cursor.visible { flags |= 1 << 1 }
  if snapshot.alternate { flags |= 1 << 2 }
  if snapshot.modes.reverse_video { flags |= 1 << 3 }
  if snapshot.modes.bracketed_paste { flags |= 1 << 4 }
  if snapshot.modes.focus { flags |= 1 << 5 }
  if snapshot.modes.application_cursor { flags |= 1 << 6 }
  if snapshot.modes.sgr_mouse { flags |= 1 << 7 }
  if snapshot.at_prompt { flags |= 1 << 8 }
  if snapshot.input_ready == true { flags |= 1 << 9 }
  if snapshot.selection.phase == .committed { flags |= 1 << 10 }
  if snapshot.selection.mode == .rectangular { flags |= 1 << 11 }
  writer.appendU32(flags)

  writer.appendI32(Int32(snapshot.modes.mouse))
  writer.appendI32(Int32(snapshot.modes.mouse_encoding ?? (snapshot.modes.sgr_mouse ? 1006 : 0)))
  writer.appendU32(titleEntry.offset)
  writer.appendU32(titleEntry.len)
  writer.appendU32(cwdEntry.offset)
  writer.appendU32(cwdEntry.len)
  writer.appendU32(pointerEntry.offset)
  writer.appendU32(pointerEntry.len)
  writer.appendU32(UInt32(selectionSegments.count))
  writer.appendU32(UInt32(totalSearch))
  writer.appendU32(UInt32(images.count))
  writer.appendU32(UInt32(cellsOffset))
  writer.appendU32(UInt32(selectionOffset))
  writer.appendU32(UInt32(searchOffset))
  writer.appendU32(UInt32(imagesOffset))
  writer.appendU32(UInt32(stringsOffset))
  writer.appendU32(0) // placeholder for stringsLen (offset 124)

  // Cells (32 bytes each)
  let reverseVideo = snapshot.modes.reverse_video
  for row in snapshot.rows {
    let rowFlagBits: UInt32 = row.soft_wrapped ? (1 << 24) : 0
    for cell in row.cells {
      let style = cell.style
      let resolvedFg = resolveColor(style.foreground, palette: paletteRGB, fallback: defaultFg)
      let resolvedBg = resolveColor(style.background, palette: paletteRGB, fallback: defaultBg)
      var fg = resolvedFg.rgb
      var bg = resolvedBg.rgb
      var bgIsDefault = resolvedBg.isDefault
      if style.inverse != reverseVideo {
        swap(&fg, &bg)
        bgIsDefault = false
      }
      if style.faint {
        let r = UInt32(Double((fg >> 16) & 0xFF) * 0.65)
        let g = UInt32(Double((fg >> 8) & 0xFF) * 0.65)
        let b = UInt32(Double(fg & 0xFF) * 0.65)
        fg = (r << 16) | (g << 8) | b
      }
      let bgPacked = bg | (bgIsDefault ? 0x0100_0000 : 0)
      let resolvedUL = resolveColor(style.underline_color, palette: paletteRGB, fallback: fg)
      let ulPacked = resolvedUL.rgb | (resolvedUL.isDefault ? 0x0100_0000 : 0)

      var styleBits: UInt32 = 0
      if style.bold { styleBits |= 1 << 0 }
      if style.faint { styleBits |= 1 << 1 }
      if style.italic { styleBits |= 1 << 2 }
      if style.inverse { styleBits |= 1 << 3 }
      if style.conceal { styleBits |= 1 << 4 }
      if style.strike { styleBits |= 1 << 5 }
      if style.overline { styleBits |= 1 << 6 }
      if style.blink { styleBits |= 1 << 7 }

      let packedAttrs: UInt32 =
        UInt32(cell.kind.rawValue)
        | (UInt32(min(255, max(0, style.underline))) << 8)
        | (styleBits << 16)
        | rowFlagBits

      let textEntry: (offset: UInt32, len: UInt16)
      if cell.kind != .continuation && !cell.text.isEmpty {
        let off = UInt32(stringBytes.count)
        let utf8 = cell.text.utf8
        let clamped = min(utf8.count, Int(UInt16.max))
        stringBytes.append(contentsOf: utf8.prefix(clamped))
        textEntry = (off, UInt16(clamped))
      } else {
        textEntry = (0, 0)
      }

      let linkEntry: (offset: UInt32, len: UInt16)
      if let link = cell.link, !link.isEmpty {
        linkEntry = internLink(link)
      } else {
        linkEntry = (0, 0)
      }

      writer.appendU32(fg)
      writer.appendU32(bgPacked)
      writer.appendU32(ulPacked)
      writer.appendU32(packedAttrs)
      writer.appendU32(textEntry.offset)
      writer.appendU32(UInt32(textEntry.len) | (UInt32(linkEntry.len) << 16))
      writer.appendU32(linkEntry.offset)
      writer.appendU32(cell.scale?.raw ?? 0)
    }
  }

  // Selection segments (12 bytes each)
  for seg in selectionSegments {
    writer.appendI32(Int32(seg.row))
    writer.appendI32(Int32(seg.start))
    writer.appendI32(Int32(seg.end))
  }

  // Search highlights (16 bytes each)
  for hl in otherSearch {
    writer.appendI32(Int32(hl.row))
    writer.appendI32(Int32(hl.start))
    writer.appendI32(Int32(hl.end))
    writer.appendU32(0)
  }
  for hl in activeSearch {
    writer.appendI32(Int32(hl.row))
    writer.appendI32(Int32(hl.start))
    writer.appendI32(Int32(hl.end))
    writer.appendU32(1)
  }

  // Visible images (80 bytes each)
  for img in images {
    writer.appendU32(img.image)
    writer.appendU32(UInt32(truncatingIfNeeded: img.generation))
    writer.appendU32(UInt32(truncatingIfNeeded: img.generation >> 32))
    writer.appendI32(Int32(img.width))
    writer.appendI32(Int32(img.height))
    let srcX = img.source.count > 0 ? img.source[0] : 0
    let srcY = img.source.count > 1 ? img.source[1] : 0
    let srcW = img.source.count > 2 ? img.source[2] : img.width
    let srcH = img.source.count > 3 ? img.source[3] : img.height
    writer.appendI32(Int32(srcX))
    writer.appendI32(Int32(srcY))
    writer.appendI32(Int32(srcW))
    writer.appendI32(Int32(srcH))
    writer.appendI32(Int32(img.row))
    writer.appendI32(Int32(img.col))
    writer.appendI32(Int32(img.columns))
    writer.appendI32(Int32(img.rows))
    let offX = img.offset.count > 0 ? img.offset[0] : 0
    let offY = img.offset.count > 1 ? img.offset[1] : 0
    writer.appendI32(Int32(offX))
    writer.appendI32(Int32(offY))
    let extW = img.extent.flatMap { $0.count > 0 ? $0[0] : nil } ?? 0
    let extH = img.extent.flatMap { $0.count > 1 ? $0[1] : nil } ?? 0
    writer.appendI32(Int32(extW))
    writer.appendI32(Int32(extH))
    writer.appendI32(Int32(img.z))
    var imgFlags: UInt32 = 0
    if img.natural { imgFlags |= 1 << 0 }
    if img.stretch == true { imgFlags |= 1 << 1 }
    writer.appendU32(imgFlags)
    writer.appendU32(UInt32(truncatingIfNeeded: img.placement))
  }

  // String table
  writer.patchU32(at: 124, UInt32(stringBytes.count))
  writer.bytes.append(contentsOf: stringBytes)

  WasmState.outputBuffer = writer.bytes
  return 1
}

// MARK: - Image pixels

@_cdecl("tw_image_rgba")
public func tw_image_rgba(_ handle: Int32, _ imageId: UInt32, _ genLo: UInt32, _ genHi: UInt32) -> Int32 {
  guard let inst = WasmState.instances[handle] else { return 0 }
  let generation = UInt64(genLo) | (UInt64(genHi) << 32)
  guard let pixels = inst.core.imageRGBA(id: imageId, generation: generation) else { return 0 }
  return setOutput(pixels)
}

// MARK: - Input encoding & replies

@_cdecl("tw_take_replies")
public func tw_take_replies(_ handle: Int32) -> Int32 {
  guard let inst = WasmState.instances[handle] else { return 0 }
  let replies = inst.core.takeReplies()
  return setOutput(replies)
}

@_cdecl("tw_encode_key")
public func tw_encode_key(
  _ handle: Int32,
  _ textPtr: UnsafePointer<UInt8>?,
  _ textLen: Int32,
  _ keyCode: UInt32,
  _ modifiers: UInt32,
  _ event: UInt32,
  _ shifted: UInt32,
  _ baseLayout: UInt32
) -> Int32 {
  guard let inst = WasmState.instances[handle] else { return 0 }
  let text = readString(textPtr, textLen)
  let shiftedChar = shifted != 0 ? UnicodeScalar(shifted).map { Character(String($0)) } : nil
  let baseChar = baseLayout != 0 ? UnicodeScalar(baseLayout).map { Character(String($0)) } : nil
  let metadata = TerminalInputEncoder.KeyMetadata(
    shifted: shiftedChar,
    baseLayout: baseChar,
    associatedText: text.isEmpty ? nil : text,
    legacyText: text.isEmpty ? nil : text)
  guard let data = inst.core.input(text, key: keyCode, modifiers: modifiers, event: event, metadata: metadata) else {
    return 0
  }
  return setOutput(data)
}

@_cdecl("tw_encode_paste")
public func tw_encode_paste(_ handle: Int32, _ ptr: UnsafePointer<UInt8>?, _ len: Int32) -> Int32 {
  guard let inst = WasmState.instances[handle] else { return 0 }
  let text = readString(ptr, len)
  guard let data = inst.core.input(text, key: 1, modifiers: 0, event: 0) else { return 0 }
  return setOutput(data)
}

@_cdecl("tw_encode_focus")
public func tw_encode_focus(_ handle: Int32, _ focused: Int32) -> Int32 {
  guard let inst = WasmState.instances[handle] else { return 0 }
  guard let data = inst.core.input("", key: 2, modifiers: 0, event: focused != 0 ? 1 : 0) else { return 0 }
  return setOutput(data)
}

@_cdecl("tw_encode_mouse")
public func tw_encode_mouse(
  _ handle: Int32,
  _ button: Int32,
  _ release: Int32,
  _ modifiers: Int32,
  _ col: Int32,
  _ row: Int32,
  _ pixelX: Int32,
  _ pixelY: Int32
) -> Int32 {
  guard let inst = WasmState.instances[handle] else { return 0 }
  let data = TerminalMouseEncoder.encode(
    button: Int(button),
    release: release != 0,
    modifiers: Int(modifiers),
    column: Int(col),
    row: Int(row),
    pixelX: Int(pixelX),
    pixelY: Int(pixelY),
    encoding: inst.lastMouseEncoding,
    x10: inst.lastMouseMode == 9)
  return setOutput(data)
}

// MARK: - Selection

@_cdecl("tw_select_begin")
public func tw_select_begin(_ handle: Int32, _ row: Int32, _ col: Int32, _ granularity: Int32) -> Int32 {
  guard let inst = WasmState.instances[handle],
        let hit = inst.lastSnapshot?.selectionHit(row: Int(row), boundary: Int(col))
  else { return 0 }
  let gran: TerminalSelectionGranularity
  switch granularity {
  case 1: gran = .word
  case 2: gran = .line
  case 3: gran = .rectangular
  default: gran = .character
  }
  var progress = inst.core.beginSelection(.begin(hit, granularity: gran))
  if case .pending = progress { progress = inst.drainSelection() }
  if case .completed = progress { return 1 }
  return 0
}

@_cdecl("tw_select_extend")
public func tw_select_extend(_ handle: Int32, _ row: Int32, _ col: Int32) -> Int32 {
  guard let inst = WasmState.instances[handle],
        let hit = inst.lastSnapshot?.selectionHit(row: Int(row), boundary: Int(col))
  else { return 0 }
  var progress = inst.core.beginSelection(.extend(hit))
  if case .pending = progress { progress = inst.drainSelection() }
  if case .completed = progress { return 1 }
  return 0
}

@_cdecl("tw_select_range")
public func tw_select_range(
  _ handle: Int32,
  _ startRow: Int32,
  _ startCol: Int32,
  _ endRow: Int32,
  _ endCol: Int32,
  _ rectangular: Int32
) -> Int32 {
  guard let inst = WasmState.instances[handle],
        let start = inst.lastSnapshot?.selectionHit(row: Int(startRow), boundary: Int(startCol)),
        let end = inst.lastSnapshot?.selectionHit(row: Int(endRow), boundary: Int(endCol))
  else { return 0 }
  var progress = inst.core.beginSelection(
    .range(start: start, end: end, mode: rectangular != 0 ? .rectangular : .linear))
  if case .pending = progress { progress = inst.drainSelection() }
  if case .completed = progress { return 1 }
  return 0
}

@_cdecl("tw_select_commit")
public func tw_select_commit(_ handle: Int32) -> Int32 {
  guard let inst = WasmState.instances[handle] else { return 0 }
  var progress = inst.core.beginSelection(.commit)
  if case .pending = progress { progress = inst.drainSelection() }
  if case .completed = progress { return 1 }
  return 0
}

@_cdecl("tw_select_clear")
public func tw_select_clear(_ handle: Int32) {
  guard let inst = WasmState.instances[handle] else { return }
  inst.core.cancelSelection()
  _ = inst.core.beginSelection(.clear)
}

@_cdecl("tw_select_copy")
public func tw_select_copy(_ handle: Int32) -> Int32 {
  guard let inst = WasmState.instances[handle],
        let revision = inst.lastSnapshot?.selection.revision,
        revision > 0
  else { return -1 }
  var progress = inst.core.beginSelection(.copy(expectedSelectionRevision: revision))
  if case .pending = progress { progress = inst.drainSelection() }
  if case .completed(let text) = progress, let text {
    return setOutput(text)
  }
  return -1
}

// MARK: - Search

@_cdecl("tw_search")
public func tw_search(
  _ handle: Int32,
  _ ptr: UnsafePointer<UInt8>?,
  _ len: Int32,
  _ caseSensitive: Int32,
  _ regex: Int32,
  _ wholeWord: Int32
) -> Int32 {
  guard let inst = WasmState.instances[handle] else { return -1 }
  inst.pendingSearch = nil
  inst.core.clearSearch()
  let query = readString(ptr, len)
  guard !query.isEmpty, query.utf8.count <= 4096 else { return -1 }
  let options = TerminalSearchOptions(
    caseSensitive: caseSensitive != 0,
    wholeWord: wholeWord != 0,
    regularExpression: regex != 0)
  guard let token = inst.core.createSearch(query, options: options) else { return -1 }
  while true {
    var status = inst.core.fillSearch(token)
    if status == .working { status = TerminalEmulator.stepSearch(token) }
    switch status {
    case .working, .needsPage:
      continue
    case .complete:
      switch inst.core.acceptSearch(token) {
      case .found:
        return Int32(inst.core.searchPosition()?.total ?? 0)
      case .missing:
        return 0
      case .resourceLimit:
        return -2
      case .changed, .working, .needsPage:
        return 0
      }
    case .resourceLimit:
      return -2
    case .changed:
      return 0
    }
  }
}

@_cdecl("tw_search_navigate")
public func tw_search_navigate(_ handle: Int32, _ older: Int32) -> Int32 {
  guard let inst = WasmState.instances[handle],
        let pos = inst.core.navigateSearch(older: older != 0)
  else { return 0 }
  return Int32(pos.position)
}

@_cdecl("tw_search_position")
public func tw_search_position(_ handle: Int32) -> Int32 {
  Int32(WasmState.instances[handle]?.core.searchPosition()?.position ?? 0)
}

@_cdecl("tw_search_total")
public func tw_search_total(_ handle: Int32) -> Int32 {
  Int32(WasmState.instances[handle]?.core.searchPosition()?.total ?? 0)
}

@_cdecl("tw_search_clear")
public func tw_search_clear(_ handle: Int32) {
  guard let inst = WasmState.instances[handle] else { return }
  inst.pendingSearch = nil
  inst.core.clearSearch()
}

// MARK: - Diagnostics & side-channel events

private struct WasmEventsPayload: Encodable {
  struct NotificationItem: Encodable {
    let id: String?
    let title: String
    let body: String
    let urgency: String
    let closes: Bool
  }
  struct ClipboardItemPayload: Encodable {
    let id: UInt64
    let text: String
  }
  struct CommandEventPayload: Encodable {
    let kind: String
    let exitStatus: Int?
    let directory: String?
  }
  struct DownloadPayload: Encodable {
    let filename: String
    let byteCount: Int
  }
  let bells: UInt32
  let historyBytes: UInt64
  let notifications: [NotificationItem]
  let clipboardWrites: [ClipboardItemPayload]
  let commands: [CommandEventPayload]
  let downloads: [DownloadPayload]
}

@_cdecl("tw_take_events_json")
public func tw_take_events_json(_ handle: Int32) -> Int32 {
  guard let inst = WasmState.instances[handle] else { return 0 }
  let bells = inst.core.takeBells()
  let notifications = inst.core.takeNotificationRequests().map { req -> WasmEventsPayload.NotificationItem in
    let urgency = switch req.urgency {
    case .low: "low"
    case .normal: "normal"
    case .critical: "critical"
    }
    return .init(id: req.identifier, title: req.title, body: req.body, urgency: urgency, closes: req.closes)
  }
  let clipboards = inst.core.takeClipboardRequests().map { (id, data) -> WasmEventsPayload.ClipboardItemPayload in
    _ = inst.core.completeClipboardRequest(id, allowed: true)
    return .init(id: id, text: String(decoding: data, as: UTF8.self))
  }
  let commands = inst.core.takeCommandEvents().map { ev -> WasmEventsPayload.CommandEventPayload in
    switch ev {
    case .promptStarted(_, let dir): return .init(kind: "promptStarted", exitStatus: nil, directory: dir)
    case .promptInputReady: return .init(kind: "promptInputReady", exitStatus: nil, directory: nil)
    case .commandStarted(let rec): return .init(kind: "commandStarted", exitStatus: rec.exitStatus, directory: rec.directory)
    case .commandFinished(let rec): return .init(kind: "commandFinished", exitStatus: rec.exitStatus, directory: rec.directory)
    }
  }
  let downloads = inst.core.takeDownloads().map {
    WasmEventsPayload.DownloadPayload(filename: $0.suggestedFilename, byteCount: $0.data.count)
  }
  let payload = WasmEventsPayload(
    bells: bells,
    historyBytes: inst.core.historyBytes(),
    notifications: notifications,
    clipboardWrites: clipboards,
    commands: commands,
    downloads: downloads)
  guard let json = try? JSONEncoder().encode(payload) else { return 0 }
  return setOutput(json)
}

@_cdecl("tw_history_bytes")
public func tw_history_bytes(_ handle: Int32) -> Double {
  Double(WasmState.instances[handle]?.core.historyBytes() ?? 0)
}
