#if !os(WASI)
import Foundation
#endif
import TerminalEngine

// MARK: - Instance table & shared output buffer

private final class WasmTerminalInstance {
  let core: TerminalEmulator
  #if os(WASI)
  let snapshotScratch = WasmSnapshotScratch()
  #else
  var lastSnapshot: TerminalSnapshot?
  var lastMouseMode: Int = 0
  var lastMouseEncoding: Int = 0
  #endif
  var pendingSearch: TerminalSearchToken?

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

  var mouseMode: Int {
    #if os(WASI)
    return snapshotScratch.mouseMode
    #else
    return lastMouseMode
    #endif
  }

  var mouseEncoding: Int {
    #if os(WASI)
    return snapshotScratch.mouseEncoding
    #else
    return lastMouseEncoding
    #endif
  }

  func selectionHit(row: Int, boundary: Int) -> TerminalSelectionHit? {
    #if os(WASI)
    return snapshotScratch.selectionPresentation?.hit(row: row, boundary: boundary)
    #else
    return lastSnapshot?.selectionHit(row: row, boundary: boundary)
    #endif
  }

  var selectionRevision: UInt64 {
    #if os(WASI)
    return snapshotScratch.selectionRevision
    #else
    return lastSnapshot?.selection.revision ?? 0
    #endif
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
  #if os(WASI)
  inst.snapshotScratch.selectionPresentation = nil
  inst.snapshotScratch.selectionRevision = 0
  #else
  inst.lastSnapshot = nil
  #endif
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

// MARK: - Binary render snapshot (TWB1 v2)

@_cdecl("tw_snapshot")
public func tw_snapshot(_ handle: Int32, _ nowMs: Double) -> Int32 {
  guard let inst = WasmState.instances[handle] else { return 0 }
  let now = UInt64(max(0, nowMs))
  #if os(WASI)
  return inst.core.packWasmSnapshot(
    now: now,
    into: &WasmState.outputBuffer,
    scratch: inst.snapshotScratch) ? 1 : 0
  #else
  let (maybeSnapshot, _) = inst.core.snapshotValue(scroll: nil, now: now)
  guard let snapshot = maybeSnapshot else { return 0 }
  inst.lastSnapshot = snapshot
  inst.lastMouseMode = snapshot.modes.mouse
  inst.lastMouseEncoding = snapshot.modes.mouse_encoding ?? (snapshot.modes.sgr_mouse ? 1006 : 0)
  return 1
  #endif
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
    encoding: inst.mouseEncoding,
    x10: inst.mouseMode == 9)
  return setOutput(data)
}

// MARK: - Selection

@_cdecl("tw_select_begin")
public func tw_select_begin(_ handle: Int32, _ row: Int32, _ col: Int32, _ granularity: Int32) -> Int32 {
  guard let inst = WasmState.instances[handle],
        let hit = inst.selectionHit(row: Int(row), boundary: Int(col))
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
        let hit = inst.selectionHit(row: Int(row), boundary: Int(col))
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
        let start = inst.selectionHit(row: Int(startRow), boundary: Int(startCol)),
        let end = inst.selectionHit(row: Int(endRow), boundary: Int(endCol))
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
  guard let inst = WasmState.instances[handle] else { return -1 }
  let revision = inst.selectionRevision
  guard revision > 0 else { return -1 }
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

// MARK: - Diagnostics & side-channel events (manual JSON, zero Foundation)

private func appendJSONString(_ s: String, to out: inout ContiguousArray<UInt8>) {
  out.append(0x22) // "
  for b in s.utf8 {
    switch b {
    case 0x22: out.append(contentsOf: [0x5C, 0x22]) // \"
    case 0x5C: out.append(contentsOf: [0x5C, 0x5C]) // \\
    case 0x08: out.append(contentsOf: [0x5C, 0x62]) // \b
    case 0x0C: out.append(contentsOf: [0x5C, 0x66]) // \f
    case 0x0A: out.append(contentsOf: [0x5C, 0x6E]) // \n
    case 0x0D: out.append(contentsOf: [0x5C, 0x72]) // \r
    case 0x09: out.append(contentsOf: [0x5C, 0x74]) // \t
    case 0x00..<0x20:
      let hex: [UInt8] = [48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 97, 98, 99, 100, 101, 102]
      out.append(contentsOf: [0x5C, 0x75, 48, 48, hex[Int(b >> 4)], hex[Int(b & 0x0F)]])
    default:
      out.append(b)
    }
  }
  out.append(0x22) // "
}

private func appendJSONOptionalString(_ s: String?, to out: inout ContiguousArray<UInt8>) {
  if let s { appendJSONString(s, to: &out) } else { out.append(contentsOf: "null".utf8) }
}

@_cdecl("tw_take_events_json")
public func tw_take_events_json(_ handle: Int32) -> Int32 {
  guard let inst = WasmState.instances[handle] else { return 0 }
  let bells = inst.core.takeBells()
  let historyBytes = inst.core.historyBytes()
  let notifications = inst.core.takeNotificationRequests()
  let clipboards = inst.core.takeClipboardRequests()
  let commands = inst.core.takeCommandEvents()
  let downloads = inst.core.takeDownloads()

  WasmState.outputBuffer.removeAll(keepingCapacity: true)
  var out = WasmState.outputBuffer
  out.append(contentsOf: "{\"bells\":\(bells),\"historyBytes\":\(historyBytes),\"notifications\":[".utf8)

  for (idx, req) in notifications.enumerated() {
    if idx > 0 { out.append(0x2C) }
    let urgency = switch req.urgency {
    case .low: "low"
    case .normal: "normal"
    case .critical: "critical"
    }
    out.append(contentsOf: "{\"id\":".utf8)
    appendJSONOptionalString(req.identifier, to: &out)
    out.append(contentsOf: ",\"title\":".utf8)
    appendJSONString(req.title, to: &out)
    out.append(contentsOf: ",\"body\":".utf8)
    appendJSONString(req.body, to: &out)
    out.append(contentsOf: ",\"urgency\":\"\(urgency)\",\"closes\":\(req.closes ? "true" : "false")}".utf8)
  }

  out.append(contentsOf: "],\"clipboardWrites\":[".utf8)
  for (idx, entry) in clipboards.enumerated() {
    _ = inst.core.completeClipboardRequest(entry.0, allowed: true)
    if idx > 0 { out.append(0x2C) }
    out.append(contentsOf: "{\"id\":\(entry.0),\"text\":".utf8)
    appendJSONString(String(decoding: entry.1, as: UTF8.self), to: &out)
    out.append(0x7D)
  }

  out.append(contentsOf: "],\"commands\":[".utf8)
  for (idx, ev) in commands.enumerated() {
    if idx > 0 { out.append(0x2C) }
    let kind: String
    let exitStatus: Int?
    let directory: String?
    switch ev {
    case .promptStarted(_, let dir): kind = "promptStarted"; exitStatus = nil; directory = dir
    case .promptInputReady: kind = "promptInputReady"; exitStatus = nil; directory = nil
    case .commandStarted(let rec): kind = "commandStarted"; exitStatus = rec.exitStatus; directory = rec.directory
    case .commandFinished(let rec): kind = "commandFinished"; exitStatus = rec.exitStatus; directory = rec.directory
    }
    out.append(contentsOf: "{\"kind\":\"\(kind)\",\"exitStatus\":".utf8)
    if let exitStatus { out.append(contentsOf: "\(exitStatus)".utf8) } else { out.append(contentsOf: "null".utf8) }
    out.append(contentsOf: ",\"directory\":".utf8)
    appendJSONOptionalString(directory, to: &out)
    out.append(0x7D)
  }

  out.append(contentsOf: "],\"downloads\":[".utf8)
  for (idx, dl) in downloads.enumerated() {
    if idx > 0 { out.append(0x2C) }
    out.append(contentsOf: "{\"filename\":".utf8)
    appendJSONString(dl.suggestedFilename, to: &out)
    out.append(contentsOf: ",\"byteCount\":\(dl.data.count)}".utf8)
  }
  out.append(contentsOf: "]}".utf8)

  WasmState.outputBuffer = out
  return Int32(WasmState.outputBuffer.count)
}

@_cdecl("tw_history_bytes")
public func tw_history_bytes(_ handle: Int32) -> Double {
  Double(WasmState.instances[handle]?.core.historyBytes() ?? 0)
}
