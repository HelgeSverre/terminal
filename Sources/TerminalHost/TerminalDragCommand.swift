import Foundation
import TerminalEngine

/// One OSC 72 segment. Responses are confined to the registering session.
package struct TerminalDragCommand: Sendable {
  package let fields: [String: String]
  package let payload: String
  package var type: String { fields["t"] ?? "" }
  package var route: String { fields["i"].map { ":i=" + $0 } ?? "" }

  package init?(_ wire: String) {
    let parts = wire.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
    guard let header = parts.first, header.utf8.count <= 512 else { return nil }
    var values: [String: String] = [:]
    for pair in header.split(separator: ":") {
      let components = pair.split(separator: "=", maxSplits: 1)
      guard components.count == 2, components[0].count == 1,
        values.updateValue(String(components[1]), forKey: String(components[0])) == nil else { return nil }
    }
    if let id = values["i"], !FileTransferState.validID(id) { return nil }
    for key in ["x", "y", "X", "Y", "o", "m"] {
      if let value = values[key], Int32(value) == nil && UInt32(value) == nil { return nil }
    }
    fields = values
    payload = parts.count == 2 ? String(parts[1]) : ""
    guard payload.utf8.count <= 4096 else { return nil }
  }

  package static func packet(_ metadata: String, _ payload: String = "") -> Data {
    Data("\u{1b}]72;\(metadata);\(payload)\u{1b}\\".utf8)
  }
}

extension TerminalSession {
  package func setDragHandler(_ handler: (@MainActor @Sendable (TerminalDragCommand?) -> Void)?) {
    readBroker.submit { [weak self] in
      guard let self, !self.closed else { return }
      self.dragHandler = handler
      self.installDragControl()
    }
  }

  func installDragControl() {
    guard dragHandler != nil else { core?.dragControl = nil; return }
    core?.dragControl = { [weak self] value in self?.receiveDragControl(value) }
  }

  func receiveDragControl(_ value: String?) {
    guard let handler = dragHandler else { return }
    guard let value else {
      DispatchQueue.main.async { handler(nil) }
      return
    }
    guard let command = TerminalDragCommand(value) else {
      enqueueWrite(TerminalDragCommand.packet("t=E", "EINVAL"))
      return
    }
    if command.type == "q" {
      // The query response must precede a following device-attributes reply.
      drainReplies()
      enqueueWrite(TerminalDragCommand.packet("t=q" + command.route))
      return
    }
    let cost = value.utf8.count + 512
    guard pendingDragBytes + cost <= 2 * 1024 * 1024 else {
      enqueueWrite(TerminalDragCommand.packet("t=E" + command.route, "EBUSY"))
      return
    }
    pendingDragBytes += cost
    DispatchQueue.main.async { [weak self] in
      handler(command)
      self?.readBroker.submit { [weak self] in self?.pendingDragBytes -= cost }
    }
  }
}
