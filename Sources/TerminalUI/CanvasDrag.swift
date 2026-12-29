#if os(macOS)
import AppKit
import TerminalHost

/// Copy-only negotiation. A registered drag never falls through to shell paste.
@MainActor final class CanvasDrag: NSObject, NSDraggingSource {
  private weak var view: TerminalCanvasView?
  private var destination: String?
  private var source: String?
  private var hovering = false
  private var accepted = false
  private var offered: [String] = []
  private var dropped: [Data] = []
  private var gestureEvent: NSEvent?
  private var sending = false
  private var presend = Data()
  private var nativeRoute: String?
  private var pending: TerminalDragCommand?
  private var payload = ""
  private var dropVersion = 0
  var negotiating: Bool { destination != nil || hovering }
  init(view: TerminalCanvasView) { self.view = view }

  func reset() {
    destination = nil
    source = nil
    hovering = false
    clearDrop()
    endGesture()
    nativeRoute = nil
    pending = nil
    payload = ""
  }
  private func clearDrop() {
    dropVersion &+= 1
    accepted = false
    offered = []
    dropped = []
  }
  private func send(_ header: String, _ body: String = "") {
    view?.session.rawInput(TerminalDragCommand.packet(header, body))
  }
  private func coordinates(_ location: NSPoint) -> String {
    guard let view else { return "" }
    let point = view.convert(location, from: nil)
    let pixels = NativeMouseCoordinates.position(point, scale: view.scale, inset: view.insetPixels,
      width: (view.snapshot?.cols ?? 1) * view.cellWidth,
      height: (view.snapshot?.rows.count ?? 1) * view.cellHeight, yOffset: view.presentationOffsetPixels)
    let x = pixels.x - 1, y = pixels.y - 1
    return ":x=\(x / max(1, view.cellWidth)):y=\(y / max(1, view.cellHeight)):X=\(x):Y=\(y)"
  }

  func enter(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard destination != nil else { hovering = false; return .copy }
    clearDrop()
    hovering = true
    guard sender.draggingSourceOperationMask.contains(.copy) else { return [] }
    let types = sender.draggingPasteboard.types ?? []
    if types.contains(.fileURL) { offered.append("text/uri-list") }
    if types.contains(.string) { offered.append("text/plain") }
    return update(sender)
  }

  func update(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard negotiating else { return .copy }
    guard let destination, hovering, !offered.isEmpty, sender.draggingSourceOperationMask.contains(.copy) else { return [] }
    send("t=m" + destination + coordinates(sender.draggingLocation) + ":o=1", offered.joined(separator: " "))
    return accepted ? .copy : []
  }

  func leave() {
    if hovering, let destination { send("t=m" + destination + ":x=-1:y=-1:X=0:Y=0:o=0") }
    hovering = false
    clearDrop()
  }

  func drop(_ sender: NSDraggingInfo) -> Bool {
    guard hovering, accepted, let destination, sender.draggingSourceOperationMask.contains(.copy) else { return false }
    hovering = false
    var result: [Data] = []
    var remaining = 1024 * 1024
    for mime in offered {
      let value: String
      if mime == "text/uri-list" {
        guard let files = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
          options: [.urlReadingFileURLsOnly: true]) as? [URL], files.count <= 256 else { return false }
        value = files.map(\.absoluteString).joined(separator: "\r\n") + "\r\n"
      } else {
        guard let text = sender.draggingPasteboard.string(forType: .string) else { return false }
        value = text
      }
      guard value.utf8.count <= remaining else { clearDrop(); send("t=R" + destination, "EFBIG"); return false }
      result.append(Data(value.utf8))
      remaining -= value.utf8.count
    }
    dropped = result
    let version = dropVersion
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
      if self?.dropVersion == version { self?.clearDrop() }
    }
    send("t=M" + destination + coordinates(sender.draggingLocation) + ":o=1", offered.joined(separator: " "))
    return true
  }

  private func reply(_ command: TerminalDragCommand) {
    guard let destination, command.route == destination else { return }
    guard let index = command.fields["x"].flatMap(Int.init) else { clearDrop(); return }
    guard index > 0, index <= dropped.count, command.fields["y"] == nil, command.fields["Y"] == nil else {
      send("t=R" + destination + ":x=\(index)", "EINVAL")
      clearDrop()
      return
    }
    let data = dropped[index - 1]
    var packets = Data()
    var offset = 0
    repeat {
      let end = min(data.count, offset + 3072)
      let encoded = data.subdata(in: offset..<end).base64EncodedString()
      packets.append(TerminalDragCommand.packet("t=r" + destination + ":x=\(index):m=\(end < data.count ? 1 : 0)", encoded))
      offset = end
    } while offset < data.count
    view?.session.rawInput(packets)
  }

  func receive(_ command: TerminalDragCommand?) {
    guard let command else { reset(); return }
    let first = pending ?? command
    let limit = first.type == "p" && sending ? 89_478_488 : 4096
    guard payload.utf8.count + command.payload.utf8.count <= limit else {
      send("t=E" + first.route, "EFBIG")
      reset()
      return
    }
    payload += command.payload
    if command.fields["m"] == "1" { pending = first; return }
    let text = payload
    payload = ""
    pending = nil
    let route = first.route
    switch first.type {
    case "a":
      if first.fields["x"] != "1" { clearDrop(); destination = route }
    case "A":
      if destination == route { destination = nil; clearDrop() }
    case "m":
      guard hovering, destination == route else { return }
      let requested = text.split(separator: " ").map(String.init)
      accepted = first.fields["o"] == "1" && (requested.isEmpty || requested.contains { offered.contains($0) })
    case "r": reply(first)
    case "o":
      if first.fields["x"] == "1" { source = route; return }
      if first.fields["x"] == "2" { endGesture(); source = nil; return }
      guard source == route, gestureEvent != nil else { send("t=E" + route, "EPERM"); return }
      guard ["1", "3"].contains(first.fields["o"] ?? ""), text == "text/plain" else {
        send("t=E" + route, "ENOSYS"); endGesture(); return
      }
      sending = true
    case "p":
      guard source == route, sending, first.fields["x"] == "0" else { send("t=E" + route, "EINVAL"); return }
      let padded = text + String(repeating: "=", count: (4 - text.utf8.count % 4) % 4)
      guard let data = Data(base64Encoded: padded), data.count <= 64 * 1024 * 1024 - presend.count else {
        send("t=E" + route, "EFBIG"); endGesture(); return
      }
      presend.append(data)
    case "P":
      guard source == route, first.fields["x"] == "-1" else { send("t=E" + route, "ENOSYS"); return }
      start(route)
    default: send("t=E" + route, "EINVAL"); endGesture()
    }
  }

  func gesture(_ event: NSEvent) -> Bool {
    guard let source, event.type == .leftMouseDragged else { return false }
    if gestureEvent == nil {
      gestureEvent = event
      send("t=o" + source + coordinates(event.locationInWindow))
    }
    return true
  }
  func endGesture() {
    gestureEvent = nil
    sending = false
    presend = Data()
    pending = nil
    payload = ""
  }

  private func start(_ route: String) {
    defer { endGesture() }
    guard sending, let view, let event = gestureEvent, event.window === view.window,
      view.window?.isKeyWindow == true, NSEvent.pressedMouseButtons & 1 != 0,
      let text = String(data: presend, encoding: .utf8), !text.isEmpty else {
      send("t=E" + route, "EPERM")
      return
    }
    let item = NSDraggingItem(pasteboardWriter: text as NSString)
    let origin = view.convert(event.locationInWindow, from: nil)
    item.setDraggingFrame(NSRect(origin: origin, size: NSSize(width: 32, height: 32)),
      contents: NSImage(systemSymbolName: "doc.text", accessibilityDescription: "Text"))
    nativeRoute = route
    view.beginDraggingSession(with: [item], event: event, source: self)
    send("t=E" + route, "OK")
  }
  func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
    .copy
  }
  func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
    guard let nativeRoute else { return }
    if operation == .copy { send("t=e" + nativeRoute + ":x=3") }
    send("t=e" + nativeRoute + ":x=4:y=\(operation == .copy ? 0 : 1)")
    self.nativeRoute = nil
  }
}
#endif
