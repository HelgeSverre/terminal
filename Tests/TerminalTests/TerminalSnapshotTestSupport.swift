import Foundation
import TerminalInterop
import Testing

// The owner view API publishes authoritative metadata, while the legacy ABI
// selects rows by an explicit numeric offset. Combine those two existing
// outputs for tests without teaching production a test-only snapshot mode.
enum TerminalSnapshotTestSupport {
  private final class Metadata { var value = Data() }
  private static let collect: @convention(c) (
    UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int,
    UnsafePointer<TerminalCellView>?, Int, UnsafePointer<UInt8>?, Int
  ) -> Void = { context, metadata, count, _, _, _, _ in
    guard let context, let metadata, count > 0 else { return }
    Unmanaged<Metadata>.fromOpaque(context).takeUnretainedValue().value = Data(bytes: metadata, count: count)
  }

  static func ownerSnapshot(_ terminal: OpaquePointer, now: UInt64 = 0) -> [String: Any]? {
    let capture = Metadata()
    guard helge_terminal_view_snapshot_binary(
      terminal, now, Unmanaged.passUnretained(capture).toOpaque(), collect),
      let ownerObject = try? JSONSerialization.jsonObject(with: capture.value),
      var owner = ownerObject as? [String: Any],
      let offset = owner["scroll_offset"] as? Int,
      let raw = helge_terminal_snapshot(terminal, offset, now)
    else { return nil }
    defer { helge_terminal_string_free(raw) }
    guard let numericObject = try? JSONSerialization.jsonObject(with: Data(String(cString: raw).utf8)),
          let numeric = numericObject as? [String: Any],
          let rows = numeric["rows"] else { return nil }
    owner["rows"] = rows
    return owner
  }
}

// What the C ABI oracle suites all need: bytes in, replies out, and the text
// of a snapshot.
extension TerminalSnapshotTestSupport {
  final class ByteCapture { var data = Data() }
  /// Appends what an ABI byte callback delivers to the `ByteCapture` passed as its context.
  static let collectBytes: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int) -> Void = { context, bytes, count in
    guard let context, let bytes, count > 0 else { return }
    Unmanaged<ByteCapture>.fromOpaque(context).takeUnretainedValue().data.append(bytes, count: count)
  }

  /// Feeds all of `bytes`, at most `chunk` a turn, over as many turns as the
  /// terminal asks for, then checks the document. A terminal that stops
  /// taking input with no work pending is an issue, and the result is false.
  @discardableResult
  static func feed(_ terminal: OpaquePointer, _ bytes: Data, now: UInt64 = 0, chunk: Int = .max) -> Bool {
    var offset = 0, turns = 0
    while offset < bytes.count || helge_terminal_has_work(terminal) {
      let offered = min(chunk, bytes.count - offset)
      // A bounded turn can finish deferred work without taking any of what
      // it was offered; the rest is offered again.
      let hadWork = helge_terminal_has_work(terminal)
      let used = bytes.withUnsafeBytes { raw in
        helge_terminal_feed(terminal, offered == 0 ? nil : raw.bindMemory(to: UInt8.self).baseAddress!.advanced(by: offset), offered, now)
      }
      turns += 1
      guard used >= 0, used <= offered, turns < 1_000_000,
            used > 0 || hadWork || helge_terminal_has_work(terminal) || offset == bytes.count else {
        Issue.record("helge_terminal_feed returned \(used) at offset \(offset) of \(bytes.count), turn \(turns)")
        return false
      }
      offset += used
    }
    #expect(helge_terminal_validate(terminal), "document invariants")
    return true
  }
  @discardableResult
  static func feed(_ terminal: OpaquePointer, _ text: String, now: UInt64 = 0, chunk: Int = .max) -> Bool {
    feed(terminal, Data(text.utf8), now: now, chunk: chunk)
  }

  /// Takes the replies the terminal has for its program.
  static func replies(_ terminal: OpaquePointer) -> Data {
    let capture = ByteCapture()
    helge_terminal_replies(terminal, Unmanaged.passUnretained(capture).toOpaque(), collectBytes)
    return capture.data
  }

  /// The cells of one row of a snapshot dictionary.
  static func cells(_ snapshot: [String: Any], row: Int) -> [[String: Any]] {
    (snapshot["rows"] as! [[String: Any]])[row]["cells"] as! [[String: Any]]
  }
  /// One row as text, a space for each empty cell.
  static func line(_ snapshot: [String: Any], _ row: Int) -> String {
    cells(snapshot, row: row).map { ($0["text"] as! String).isEmpty ? " " : ($0["text"] as! String) }.joined()
  }
  /// Every row's text, without the blanks around it.
  static func lines(_ snapshot: [String: Any]) -> [String] {
    (snapshot["rows"] as! [[String: Any]]).map { row in
      (row["cells"] as! [[String: Any]]).map { $0["text"] as! String }.joined().trimmingCharacters(in: .whitespaces)
    }
  }
}
