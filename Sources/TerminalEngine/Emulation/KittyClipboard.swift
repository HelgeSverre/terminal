import Foundation

/// One representation of clipboard contents: a MIME type and its bytes.
package struct ClipboardItem: Equatable, Sendable {
  /// The MIME type of text, which OSC 52 writes and C hosts receive.
  package static let plainText = "text/plain"
  package let mime: String
  package let data: Data
  package init(mime: String, data: Data) { self.mime = mime; self.data = data }
  package static func text(_ data: Data) -> Self { Self(mime: plainText, data: data) }
}

extension [ClipboardItem] {
  /// The text among the items, or nothing.
  package var plainText: Data { first { $0.mime == ClipboardItem.plainText }?.data ?? Data() }
}

/// A program's request to read the clipboard with Kitty's OSC 5522. With
/// `types` nil it asks only which MIME types are there.
package struct ClipboardReadRequest: Equatable, Sendable {
  package let types: [String]?
  /// The one-time password of a paste event, when the program sent one
  /// with a name, as the protocol requires.
  package let password: String?
}

/// Kitty's clipboard protocol, OSC 5522: chunked writes of any MIME types
/// and reads, which the host answers. Writes are bounded as OSC 52's are.
package struct KittyClipboard {
  package static let maximumBytes = OSC52Decoder.maximumDecodedBytes
  static let maximumTypes = 32

  private enum Write { case idle, failed, receiving([ClipboardItem], aliases: [(target: String, alias: String)], bytes: Int) }
  private var write = Write.idle

  enum Outcome: Equatable {
    case none
    case reply(String)
    case write([ClipboardItem])
    case read(ClipboardReadRequest)
  }

  mutating func reset() { write = .idle }

  mutating func consume(_ value: String) -> Outcome {
    let parts = value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
    var fields: [Substring: Substring] = [:]
    for field in parts[0].split(separator: ":") {
      guard let equals = field.firstIndex(of: "=") else { continue }
      fields[field[..<equals]] = field[field.index(after: equals)...]
    }
    let payload = parts.count > 1 ? parts[1] : ""
    switch fields["type"] {
    case "write":
      // macOS has one clipboard; there is no primary selection.
      guard fields["loc"] != "primary" else { write = .failed; return .reply(Self.status("write", "ENOSYS")) }
      write = .receiving([], aliases: [], bytes: 0)
      return .none
    case "wdata":
      guard case .receiving(var items, let aliases, var bytes) = write else { return .none }
      guard let encodedType = fields["mime"] else {
        // The end of the transmission.
        write = .idle
        var all = items
        for (target, alias) in aliases {
          if let data = items.first(where: { $0.mime == target })?.data, !all.contains(where: { $0.mime == alias }) {
            all.append(ClipboardItem(mime: alias, data: data))
          }
        }
        return all.isEmpty ? .reply(Self.status("write", "DONE")) : .write(all)
      }
      guard let mime = Self.text(encodedType), let chunk = Data(base64Encoded: String(payload)) else {
        write = .failed
        return .reply(Self.status("write", "EINVAL"))
      }
      bytes += chunk.count
      guard bytes <= Self.maximumBytes else { write = .failed; return .reply(Self.status("write", "EFBIG")) }
      if let last = items.last, last.mime == mime {
        items[items.count - 1] = ClipboardItem(mime: mime, data: last.data + chunk)
      } else {
        guard items.count < Self.maximumTypes else { write = .failed; return .reply(Self.status("write", "EINVAL")) }
        items.append(ClipboardItem(mime: mime, data: chunk))
      }
      write = .receiving(items, aliases: aliases, bytes: bytes)
      return .none
    case "walias":
      guard case .receiving(let items, var aliases, let bytes) = write else { return .none }
      guard let target = fields["mime"].flatMap(Self.text), let list = Self.text(payload) else {
        write = .failed
        return .reply(Self.status("write", "EINVAL"))
      }
      for alias in list.split(whereSeparator: \.isWhitespace).prefix(Self.maximumTypes) {
        aliases.append((target, String(alias)))
      }
      write = .receiving(items, aliases: aliases, bytes: bytes)
      return .none
    case "read":
      guard fields["loc"] != "primary" else { return .reply(Self.status("read", "ENOSYS")) }
      guard let list = Self.text(payload) else { return .reply(Self.status("read", "EINVAL")) }
      let types = list.split(whereSeparator: \.isWhitespace).prefix(Self.maximumTypes).map(String.init)
      guard !types.isEmpty else { return .reply(Self.status("read", "EINVAL")) }
      // A password counts only with a name, as the protocol requires.
      let password = fields["name"] == nil ? nil : fields["pw"].flatMap(Self.text)
      return .read(ClipboardReadRequest(types: types == ["."] ? nil : types, password: password))
    default:
      return .none
    }
  }

  /// The answer to a read: the MIME types there are (`types`), the data
  /// asked for, or a refusal (`nil`), in 4096-byte chunks.
  package static func readReply(types: [String]) -> Data { readReply(items: listing(types)) }
  package static func readReply(items: [ClipboardItem]?, password: String? = nil) -> Data {
    guard let items else { return Data(status("read", "EPERM").utf8) }
    let pw = password.map { ":pw=\(Data($0.utf8).base64EncodedString())" } ?? ""
    var reply = "\u{1b}]5522;type=read:status=OK\(pw)\u{1b}\\"
    for item in items {
      let mime = Data(item.mime.utf8).base64EncodedString()
      var offset = 0
      repeat {
        let chunk = item.data[item.data.startIndex + offset ..< item.data.startIndex + min(item.data.count, offset + 4096)]
        reply += "\u{1b}]5522;type=read:status=DATA:mime=\(mime)\(pw);\(Data(chunk).base64EncodedString())\u{1b}\\"
        offset += 4096
      } while offset < item.data.count
    }
    reply += "\u{1b}]5522;type=read:status=DONE\(pw)\u{1b}\\"
    return Data(reply.utf8)
  }
  /// What a program in mode 5522 receives when the user pastes: the MIME
  /// types on the clipboard and a password that reads them once, unasked.
  package static func pasteAnnouncement(types: [String], password: String) -> Data {
    readReply(items: listing(types), password: password)
  }
  static func writeReply(allowed: Bool) -> String { status("write", allowed ? "DONE" : "EPERM") }

  /// The MIME types on the clipboard, as the protocol lists them.
  private static func listing(_ types: [String]) -> [ClipboardItem] {
    [ClipboardItem(mime: ".", data: Data(types.joined(separator: " ").utf8))]
  }
  static func status(_ type: String, _ status: String) -> String {
    "\u{1b}]5522;type=\(type):status=\(status)\u{1b}\\"
  }
  private static func text(_ base64: Substring) -> String? {
    Data(base64Encoded: String(base64)).flatMap { String(data: $0, encoding: .utf8) }
  }
}
