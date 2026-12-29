#if !os(WASI)
import Foundation
#endif

/// One representation of clipboard contents: a MIME type and its bytes.
package struct ClipboardItem: Equatable, Sendable {
  /// The MIME type of text, which OSC 52 writes and C hosts receive.
  package static let plainText = "text/plain"
  package let mime: String
  package var data: Data
  package init(mime: String, data: Data) { self.mime = mime; self.data = data }
  package static func text(_ data: Data) -> Self { Self(mime: plainText, data: data) }
}

extension [ClipboardItem] {
  /// The text among the items, or nothing.
  package var plainText: Data { first { $0.mime == ClipboardItem.plainText }?.data ?? Data() }
}

/// Kitty's clipboard protocol, OSC 5522: chunked writes of any MIME types
/// and reads, which the host answers. Writes and reads have separate limits.
package struct KittyClipboard {
  package static let maximumBytes = 64 * 1024 * 1024
  package static let maximumReadBytes = 1024 * 1024
  package struct Credential: Equatable, Hashable, Sendable {
    package let name: String
    package let secret: String
  }
  private(set) var credential: Credential?
  static let maximumTypes = 32

  /// A program's request to read the clipboard. With `types` nil it asks
  /// only which MIME types are there.
  package struct Read: Equatable, Sendable {
    package let types: [String]?
    /// The one-time password of a paste event, when the program sent one
    /// with a name, as the protocol requires.
    package let password: String?
    package var credential: Credential? = nil
  }

  private final class Transfer {
    var items: [ClipboardItem] = []
    var aliases: [(target: String, alias: String)] = []
    var bytes = 0
  }
  private enum Write { case idle, failed, receiving(Transfer) }
  private var write = Write.idle

  enum Outcome: Equatable {
    case none
    case reply(String)
    case write([ClipboardItem])
    case read(Read)
  }

  mutating func reset() { write = .idle; credential = nil }

  mutating func consume(_ value: String) -> Outcome {
    let parts = value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
    var fields: [Substring: Substring] = [:]
    for field in parts[0].split(separator: ":") {
      guard let equals = field.firstIndex(of: "=") else { continue }
      fields[field[..<equals]] = field[field.index(after: equals)...]
    }
    let payload = parts.count > 1 ? parts[1] : ""
    func identity() -> Credential? {
      guard let name = fields["name"].flatMap(Self.text), (1...128).contains(name.utf8.count),
        name.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }),
        let secret = fields["pw"].flatMap(Self.text), (1...256).contains(secret.utf8.count) else { return nil }
      return Credential(name: name, secret: secret)
    }
    switch fields["type"] {
    case "write":
      // macOS has one clipboard; there is no primary selection.
      guard fields["loc"] != "primary" else { write = .failed; return .reply(Self.status("write", "ENOSYS")) }
      credential = identity()
      write = .receiving(Transfer())
      return .none
    case "wdata":
      guard case .receiving(let transfer) = write else { return .none }
      guard let encodedType = fields["mime"] else {
        // The end of the transmission.
        write = .idle
        let items = transfer.items
        var all = items
        for (target, alias) in transfer.aliases {
          if let data = items.first(where: { $0.mime == target })?.data, !all.contains(where: { $0.mime == alias }) {
            transfer.bytes += data.count
            guard transfer.bytes <= Self.maximumBytes else { return .reply(Self.status("write", "EFBIG")) }
            all.append(ClipboardItem(mime: alias, data: data))
          }
        }
        return all.isEmpty ? .reply(Self.status("write", "DONE")) : .write(all)
      }
      guard let mime = Self.text(encodedType), (1...255).contains(mime.utf8.count), let chunk = Data(base64Encoded: String(payload)) else {
        write = .failed
        return .reply(Self.status("write", "EINVAL"))
      }
      transfer.bytes += chunk.count
      guard transfer.bytes <= Self.maximumBytes else { write = .failed; return .reply(Self.status("write", "EFBIG")) }
      let count = transfer.items.count
      if transfer.items.last?.mime == mime {
        transfer.items[count - 1].data.append(contentsOf: chunk)
      } else {
        guard count + transfer.aliases.count < Self.maximumTypes else {
          write = .failed
          return .reply(Self.status("write", "EINVAL"))
        }
        transfer.items.append(ClipboardItem(mime: mime, data: chunk))
      }
      return .none
    case "walias":
      guard case .receiving(let transfer) = write else { return .none }
      guard let target = fields["mime"].flatMap(Self.text), target.utf8.count <= 255, let list = Self.text(payload) else {
        write = .failed
        return .reply(Self.status("write", "EINVAL"))
      }
      for alias in list.split(whereSeparator: \.isWhitespace).prefix(Self.maximumTypes) {
        guard transfer.aliases.count + transfer.items.count < Self.maximumTypes, alias.utf8.count <= 255 else {
          write = .failed
          return .reply(Self.status("write", "EINVAL"))
        }
        transfer.aliases.append((target, String(alias)))
      }
      return .none
    case "read":
      guard fields["loc"] != "primary" else { return .reply(Self.status("read", "ENOSYS")) }
      guard let list = Self.text(payload) else { return .reply(Self.status("read", "EINVAL")) }
      let types = list.split(whereSeparator: \.isWhitespace).prefix(Self.maximumTypes).map(String.init)
      guard !types.isEmpty, types.allSatisfy({ $0.utf8.count <= 255 }) else { return .reply(Self.status("read", "EINVAL")) }
      // A password counts only with a name, as the protocol requires.
      let program = identity()
      return .read(Read(types: types == ["."] ? nil : types, password: program?.secret, credential: program))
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
    var reply = Data("\u{1b}]5522;type=read:status=OK\(pw)\u{1b}\\".utf8)
    for item in items {
      let mime = Data(item.mime.utf8).base64EncodedString()
      var offset = 0
      repeat {
        let chunk = item.data[item.data.startIndex + offset ..< item.data.startIndex + min(item.data.count, offset + 4096)]
        reply.append(contentsOf: "\u{1b}]5522;type=read:status=DATA:mime=\(mime)\(pw);\(Data(chunk).base64EncodedString())\u{1b}\\".utf8)
        offset += 4096
      } while offset < item.data.count
    }
    reply.append(contentsOf: "\u{1b}]5522;type=read:status=DONE\(pw)\u{1b}\\".utf8)
    return reply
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
