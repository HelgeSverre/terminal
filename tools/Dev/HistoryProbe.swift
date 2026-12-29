import ApplicationServices
import Foundation

/// Read only the benchmark process. Never use the general pasteboard.
enum HistoryProbe {
  static var matched: Bool { ProcessInfo.processInfo.environment["TERMINAL_MATCHED_HISTORY"] == "1" }
  static var lines: Int { matched ? 4_000 : 50_000 }

  static func verify(_ value: String, count: Int) -> Bool {
    let rows = value.split(whereSeparator: \.isNewline)
    guard rows.count == count else { return false }
    return rows.enumerated().allSatisfy { index, row in
      row.trimmingCharacters(in: .whitespaces) == String(format: "Line %06d sentinel", index)
    }
  }

  static func sample(_ name: String, pid: pid_t, columns: Int, rows: Int, markers: String, wrapped: Bool) -> [String: Any] {
    var record: [String: Any] = [
      "fixture": matched ? "matched" : "fixed-input", "logical_lines_emitted": lines,
      "requested_grid": [columns, rows], "retention": "unknown",
      "verified_history_rows": NSNull(), "verified_logical_lines": NSNull(),
      "row_limit": NSNull(), "byte_limit": NSNull(), "wrapped": wrapped,
    ]
    if name != "iterm2" { record["row_limit"] = 50_000 }
    if name == "terminal" { record["byte_limit"] = 67_108_864 }
    if name == "ghostty" { record["byte_limit"] = 268_435_456 }
    // Accessibility can expose just the current viewport. Missing or partial
    // data is inconclusive. Never infer depth from the configuration.
    let log = (try? String(contentsOfFile: markers, encoding: .utf8)) ?? ""
    let encoded = log.split(whereSeparator: \.isNewline).compactMap { line -> Int? in
      guard line.hasPrefix("grid ") || line.hasPrefix("grid_") else { return nil }
      return Int(line.dropFirst(5).prefix(while: \.isNumber))
    }.first
    if let encoded { record["measured_grid"] = [encoded / 10000, encoded % 10000] }
    guard encoded == columns * 10000 + rows, columns >= 24, matched, !wrapped, name != "iterm2", AXIsProcessTrusted() else { return record }
    let root = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(root, 0.1)
    var pending = [root]
    for _ in 0..<128 {
      guard let node = pending.popLast() else { break }
      var result: CFTypeRef?
      if AXUIElementCopyAttributeValue(node, kAXValueAttribute as CFString, &result) == .success,
         let text = result as? String, verify(text, count: lines) {
        record["retention"] = "verified logical lines"
        record["verified_logical_lines"] = lines
        // ASCII sentinels end in CRLF and fit in one physical row. The
        // blank cursor line consumes the last row of the viewport.
        record["verified_history_rows"] = max(0, lines + 1 - rows)
        break
      }
      if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &result) == .success,
         let children = result as? [AXUIElement] { pending.append(contentsOf: children.prefix(128)) }
    }
    return record
  }
}
