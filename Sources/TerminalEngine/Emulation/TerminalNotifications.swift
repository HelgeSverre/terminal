#if !os(WASI)
import Foundation
#endif

/// A desktop notification a program asked for with OSC 9, OSC 777 `notify`
/// or OSC 99, or its request to close one it posted. The host decides
/// whether to show it.
public struct TerminalNotificationRequest: Equatable, Sendable {
  /// When OSC 99's `o` key lets the notification be shown.
  public enum Occasion: Equatable, Sendable {
    /// Show the notification regardless of window focus or visibility.
    case always
    /// Show only when the terminal is not focused.
    case unfocused
    /// Show only when the terminal is not visible.
    case invisible
  }
  /// OSC 99's `u` key: 0 low, 1 normal, 2 critical.
  public enum Urgency: Equatable, Sendable {
    /// Low-priority notification (`u=0`).
    case low
    /// Normal-priority notification (`u=1`, default).
    case normal
    /// High-priority or critical notification (`u=2`).
    case critical
  }

  /// OSC 99's `i` key; nil for an unidentified notification, which never
  /// replaces another.
  public var identifier: String?
  /// Sanitized notification title text.
  public var title = ""
  /// Sanitized notification body text, or empty if only a title was provided.
  public var body = ""
  /// Condition under which the notification should be displayed.
  public var occasion = Occasion.always
  /// Urgency level requested by the program.
  public var urgency = Urgency.normal
  /// Clicking the notification focuses the pane (OSC 99 `a=focus`, the default).
  public var focusesOnActivation = true
  /// Clicking it sends `activationReport` to the program (`a=report`).
  public var reportsActivation = false
  /// Close the notification with `identifier` instead of posting (`p=close`).
  public var closes = false
  public var buttons: [String] = []
  public var expiryMilliseconds: Int?
  public var reportsClose = false
  public var queriesAlive = false
  public var sound: String?
  public var icon: Data?
  fileprivate var buttonPayload = ""

  /// One-based OSC 99 action index.
  public func actionReport(_ index: Int) -> Data? {
    guard reportsActivation, index > 0, index <= buttons.count else { return nil }
    return Data("\u{1b}]99;i=\(identifier ?? "0");\(index)\u{1b}\\".utf8)
  }

  public var untrackedClose: Data {
    Data("\u{1b}]99;i=\(identifier ?? "0"):p=close;untracked\u{1b}\\".utf8)
  }

  public func aliveReport(_ identifiers: [String]) -> Data {
    let ids = identifiers.prefix(64).filter { id in
      id.utf8.count <= 64 && id.utf8.allSatisfy { (33...126).contains($0) && $0 != 44 }
    }
    return Data("\u{1b}]99;i=\(identifier ?? "0"):p=alive;\(ids.joined(separator: ","))\u{1b}\\".utf8)
  }

  /// Creates an empty notification request with default options.
  public init() {}

  /// What the program reads when the user clicks a notification that asked
  /// for `a=report`. Without an identifier the protocol answers `i=0`.
  public var activationReport: Data {
    Data("\u{1b}]99;i=\(identifier ?? "0");\u{1b}\\".utf8)
  }
}

/// Reads the three notification escapes and assembles OSC 99's chunks.
/// Text is cleaned as titles are and bounded; at most `maximumAssembling`
/// chunked notifications are held at once.
struct TerminalNotificationParser {
  static let maximumTitleBytes = 1024
  static let maximumBodyBytes = 4096
  static let maximumAssembling = 4
  /// What `p=?` answers: the actions, occasions, payload types and
  /// urgencies implemented here.
  static let capabilities = "a=focus,report:o=always,unfocused,invisible:p=title,body,?,close:u=0,1,2"

  var actionsAvailable = false
  var iconsAvailable = false
  private var assembling: [(key: String, request: TerminalNotificationRequest)] = []

  mutating func reset() { assembling.removeAll() }

  /// iTerm2's `OSC 9 ; text`. ConEmu uses OSC 9 with a numeric first field
  /// (`9;4;…` is a progress report), which is not a notification.
  func osc9(_ value: String) -> TerminalNotificationRequest? {
    let digits = value.utf8.prefix { (0x30...0x39).contains($0) }
    if !digits.isEmpty, value.utf8.count == digits.count || value.utf8.dropFirst(digits.count).first == 0x3b {
      return nil
    }
    return Self.finished(title: value, body: "")
  }

  /// urxvt's `OSC 777 ; notify ; title ; body`.
  func osc777(_ value: String) -> TerminalNotificationRequest? {
    let fields = value.split(separator: ";", maxSplits: 2, omittingEmptySubsequences: false)
    guard fields.first == "notify", fields.count >= 2 else { return nil }
    return Self.finished(title: String(fields[1]), body: fields.count > 2 ? String(fields[2]) : "")
  }

  /// Kitty's `OSC 99 ; metadata ; payload`: a finished notification or a
  /// close request, and the answer to a `p=?` query.
  mutating func osc99(_ value: String) -> (request: TerminalNotificationRequest?, reply: String?) {
    let parts = value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
    var identifier: String?
    var done = true, base64 = false
    var payloadType = "title"
    var expiry: Int?, reportsClose: Bool?, sound: String?
    var actions: Substring?, occasion: TerminalNotificationRequest.Occasion?, urgency: TerminalNotificationRequest.Urgency?
    for field in parts[0].split(separator: ":") {
      guard let equals = field.firstIndex(of: "=") else { continue }
      let key = field[..<equals], value = field[field.index(after: equals)...]
      switch key {
      case "i":
        // An identifier is a short token; anything else is not a notification
        // this terminal can track, so the escape is ignored.
        guard value.utf8.count <= 64, value.utf8.allSatisfy({ byte in
          (0x30...0x39).contains(byte) || (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte)
            || byte == 0x2d || byte == 0x2e || byte == 0x2b || byte == 0x5f
        }) else { return (nil, nil) }
        // i=0 is reserved by the protocol for "no identifier".
        identifier = value.isEmpty || value == "0" ? nil : String(value)
      case "c": reportsClose = value == "1"
      case "w": if let ms = Int(value), (-1...86_400_000).contains(ms) { expiry = ms }
      case "s":
        if value.utf8.count <= 128, let data = Data(base64Encoded: String(value)) {
          sound = String(data: data, encoding: .utf8).map { TerminalEmulator.sanitizedText($0, limit: 64) }
        }
      case "d": done = value != "0"
      case "e": base64 = value == "1"
      case "p": payloadType = String(value)
      case "a": actions = value
      case "o":
        switch value {
        case "unfocused": occasion = .unfocused
        case "invisible": occasion = .invisible
        default: occasion = .always
        }
      case "u":
        switch value {
        case "0": urgency = .low
        case "2": urgency = .critical
        default: urgency = .normal
        }
      default: break
      }
    }
    let key = identifier ?? ""
    switch payloadType {
    case "?":
      let echo = identifier.map { "i=\($0):" } ?? ""
      let payloads = "title,body,?,close" + (actionsAvailable ? ",buttons,alive" : "") + (iconsAvailable ? ",icon" : "")
      let capabilities = actionsAvailable || iconsAvailable
        ? "a=focus,report:o=always,unfocused,invisible:p=\(payloads):u=0,1,2" + (actionsAvailable ? ":c=1:w=1:s=system,silent" : "")
        : Self.capabilities
      return (nil, "\u{1b}]99;\(echo)p=?;\(capabilities)\u{1b}\\")
    case "close":
      guard let identifier else { return (nil, nil) }
      assembling.removeAll { $0.key == key }
      var request = TerminalNotificationRequest()
      request.identifier = identifier
      request.closes = true
      return (request, nil)
    case "alive" where actionsAvailable:
      var query = TerminalNotificationRequest()
      query.identifier = identifier
      query.queriesAlive = true
      return (query, nil)
    case "buttons" where actionsAvailable, "icon" where iconsAvailable:
      break
    case "title", "body":
      break
    default:
      // Icons, buttons and later payload types are ignored, as the
      // protocol asks, but a chunk still finishes its notification.
      if done, let index = assembling.firstIndex(where: { $0.key == key }) {
        return (Self.finish(assembling.remove(at: index).request), nil)
      }
      return (nil, nil)
    }
    var text = parts.count > 1 ? String(parts[1]) : ""
    var iconChunk: Data?
    if payloadType == "icon" {
      guard base64, let data = Data(base64Encoded: text) else {
        assembling.removeAll { $0.key == key }
        return (nil, nil)
      }
      iconChunk = data
    } else if base64 {
      guard let data = Data(base64Encoded: text), let decoded = String(data: data, encoding: .utf8) else { return (nil, nil) }
      text = decoded
    }
    var request: TerminalNotificationRequest
    if let index = assembling.firstIndex(where: { $0.key == key }) {
      request = assembling.remove(at: index).request
    } else {
      request = TerminalNotificationRequest()
      request.identifier = identifier
    }
    if let expiry { request.expiryMilliseconds = expiry }
    if let reportsClose { request.reportsClose = reportsClose }
    if let sound { request.sound = sound }
    if let iconChunk {
      var bytes = request.icon ?? Data()
      guard bytes.count + iconChunk.count <= 256 * 1024 else { return (nil, nil) }
      bytes.append(contentsOf: iconChunk)
      request.icon = bytes
    } else if payloadType == "buttons" {
      guard request.buttonPayload.utf8.count + text.utf8.count <= 1024 else { return (nil, nil) }
      request.buttonPayload += text
      request.buttons = request.buttonPayload.split(separator: "\u{2028}").prefix(4).map {
        TerminalEmulator.sanitizedText(String($0), limit: 128)
      }
    } else if payloadType == "title" {
      request.title = TerminalEmulator.sanitizedText(request.title + text, limit: Self.maximumTitleBytes)
    } else {
      request.body = TerminalEmulator.sanitizedText(request.body + text, limit: Self.maximumBodyBytes)
    }
    if let actions {
      for action in actions.split(separator: ",") {
        switch action {
        case "focus": request.focusesOnActivation = true
        case "-focus": request.focusesOnActivation = false
        case "report": request.reportsActivation = true
        case "-report": request.reportsActivation = false
        default: break
        }
      }
    }
    if let occasion { request.occasion = occasion }
    if let urgency { request.urgency = urgency }
    guard done else {
      if assembling.count == Self.maximumAssembling { assembling.removeFirst() }
      assembling.append((key, request))
      return (nil, nil)
    }
    return (Self.finish(request), nil)
  }

  /// A notification with no title takes its body as the title; one with
  /// neither is not shown.
  private static func finish(_ request: TerminalNotificationRequest) -> TerminalNotificationRequest? {
    var request = request
    request.buttonPayload = ""
    if let icon = request.icon, !icon.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
      !icon.starts(with: [255, 216, 255]), !icon.starts(with: "GIF8".utf8) { request.icon = nil }
    if request.title.isEmpty { request.title = request.body; request.body = "" }
    return request.title.isEmpty ? nil : request
  }

  /// A notification from text, cleaned like a title and bounded.
  private static func finished(title: String, body: String) -> TerminalNotificationRequest? {
    var request = TerminalNotificationRequest()
    request.title = TerminalEmulator.sanitizedText(title, limit: maximumTitleBytes)
    request.body = TerminalEmulator.sanitizedText(body, limit: maximumBodyBytes)
    return finish(request)
  }
}

extension TerminalEmulator {
  package func setNotificationFeatures(actions: Bool, icons: Bool) {
    notificationParser.actionsAvailable = actions
    notificationParser.iconsAvailable = icons
  }
}
