#if os(macOS)
import AppKit
import TerminalEngine
import TerminalHost
import UniformTypeIdentifiers

package enum ClipboardAccessDecision {
  case allow, deny
}

/// The user's answer to a program that asks to read the clipboard.
public enum ClipboardReadAnswer: Sendable {
  /// Refuse the read request.
  case deny
  /// Allow this single read request.
  case allowOnce
  /// Allow this and all subsequent read requests without prompting again.
  case alwaysAllow
}

/// Manages OSC 52 and OSC 5522 clipboard access policy and host pasteboard
/// reads and writes for `TerminalCanvasView`.
public final class ClipboardAccess {
  package typealias DecisionHandler = (
    ClipboardWriteRequest, NSWindow?, @escaping (ClipboardAccessDecision) -> Void
  ) -> (() -> Void)?
  // Unchecked Sendable: mutable fields are confined to `MainActor` (`precondition(Thread.isMainThread)`).
  private final class Pending: @unchecked Sendable {
    package let request: ClipboardWriteRequest
    package weak var window: NSWindow?
    package var cancelled = false
    package var dismiss: (() -> Void)?
    package var writePermit: UInt64?
    package var pasteboardChangeCount: Int?
    init(_ request: ClipboardWriteRequest, window: NSWindow?) {
      self.request = request
      self.window = window
    }
  }
  package static let maximumPending = 4
  /// The pasteboard read from and written to by this clipboard policy.
  public let pasteboard: NSPasteboard
  private let decide: DecisionHandler
  /// The app's rule: one refusal silences that session's later requests.
  /// A host that decides each write is asked every time.
  private let denialSilencesSession: Bool
  private var queued: [Pending] = []
  private var active: Pending?
  private var deniedSessions = Set<UUID>()
  /// The password of each session's latest paste event (mode 5522): it
  /// reads the clipboard once, unasked, within `pastePasswordLifetime`.
  private var pastePasswords: [UUID: (password: String, expires: TimeInterval)] = [:]
  package static let pastePasswordLifetime: TimeInterval = 30
  /// Shared clipboard access writing to the general pasteboard.
  @MainActor public static let general = ClipboardAccess(writingTo: .general)
  /// Asks whether a program may read the clipboard: the types it wants,
  /// the terminal's window, and the answer on the main thread.
  public typealias ReadDecision = @MainActor ([String], NSWindow?, @escaping (ClipboardReadAnswer) -> Void) -> Void
  private let decideRead: ReadDecision
  /// Whether programs read the clipboard without asking: the user chose
  /// Always Allow. The host keeps the choice and sets it at launch.
  public var allowsReads = false
  /// Called when the user chooses Always Allow, for the host to remember.
  public var onAlwaysAllowReads: (@MainActor () -> Void)?
  /// Every accepted writer receives a monotonically newer permit. This is the
  /// single ordering point for OSC 52 decisions and explicit user copies.
  private var latestWritePermit: UInt64 = 0

  /// Clipboard access that lets programs write `pasteboard` without asking.
  public convenience init(writingTo pasteboard: NSPasteboard) {
    self.init(
      pasteboard: pasteboard, denialSilencesSession: true,
      decide: ClipboardAccess.allow, decideRead: ClipboardAccess.askToRead)
  }
  /// Clipboard access that lets programs write `pasteboard` without asking
  /// and asks `decideRead` when a program asks to read it.
  public convenience init(writingTo pasteboard: NSPasteboard, decidingReads decideRead: @escaping ReadDecision) {
    self.init(
      pasteboard: pasteboard, denialSilencesSession: true,
      decide: ClipboardAccess.allow, decideRead: decideRead)
  }
  /// Clipboard access that asks the host about each write a program makes
  /// with OSC 52. `decide` gets the text and answers through its second
  /// argument, at once or later, on the main thread; true writes
  /// `pasteboard`. A request whose session closes meanwhile is dropped.
  /// Copy from the menu is the user's own act and is never asked about.
  public convenience init(
    writingTo pasteboard: NSPasteboard, deciding decide: @escaping (String, @escaping (Bool) -> Void) -> Void
  ) {
    self.init(pasteboard: pasteboard, denialSilencesSession: false, decide: { request, _, completion in
      decide(String(decoding: request.data, as: UTF8.self)) { completion($0 ? .allow : .deny) }
      return nil
    }, decideRead: ClipboardAccess.askToRead)
  }
  /// Clipboard access that asks the host about each OSC 52 write through
  /// `decide` and each clipboard read through `decideRead`.
  public convenience init(
    writingTo pasteboard: NSPasteboard,
    deciding decide: @escaping (String, @escaping (Bool) -> Void) -> Void,
    decidingReads decideRead: @escaping ReadDecision
  ) {
    self.init(pasteboard: pasteboard, denialSilencesSession: false, decide: { request, _, completion in
      decide(String(decoding: request.data, as: UTF8.self)) { completion($0 ? .allow : .deny) }
      return nil
    }, decideRead: decideRead)
  }
  package init(
    pasteboard: NSPasteboard = .general, denialSilencesSession: Bool = true,
    decide: @escaping DecisionHandler = ClipboardAccess.allow,
    decideRead: @escaping ReadDecision = ClipboardAccess.askToRead
  ) {
    precondition(Thread.isMainThread)
    self.pasteboard = pasteboard
    self.decide = decide
    self.decideRead = decideRead
    self.denialSilencesSession = denialSilencesSession
  }

  /// A program's OSC 5522 read. Listing the MIME types needs no permission;
  /// reading data needs the user's, once per request, unless the user
  /// allowed every read or the request carries the password of the
  /// session's latest paste event.
  @MainActor package func read(_ read: ClipboardReadRequest, from window: NSWindow?) {
    precondition(Thread.isMainThread)
    guard let types = read.types else {
      read.answer(types: Self.mimeTypes(on: pasteboard))
      return
    }
    if let password = read.password, let paste = pastePasswords[read.sessionID],
      paste.password == password, paste.expires > ProcessInfo.processInfo.systemUptime {
      pastePasswords[read.sessionID] = nil
      read.answer(items: items(types))
      return
    }
    guard !allowsReads else { read.answer(items: items(types)); return }
    decideRead(types, window) { [weak self] answer in
      guard let self, answer != .deny else { read.answer(items: nil); return }
      if answer == .alwaysAllow {
        allowsReads = true
        onAlwaysAllowReads?()
      }
      read.answer(items: items(types))
    }
  }

  /// The user pasted where the program set mode 5522: it is told the MIME
  /// types on the clipboard, with a password that reads them once.
  package func announcePaste(to session: TerminalSession) {
    precondition(Thread.isMainThread)
    let password = UUID().uuidString
    pastePasswords[session.clipboardSessionID] = (password, ProcessInfo.processInfo.systemUptime + Self.pastePasswordLifetime)
    session.rawInput(KittyClipboard.pasteAnnouncement(types: Self.mimeTypes(on: pasteboard), password: password))
  }

  /// The pasteboard's contents as MIME types; text is text/plain.
  static func mimeTypes(on pasteboard: NSPasteboard) -> [String] {
    var result: [String] = []
    for type in pasteboard.types ?? [] {
      let mime = type == .string ? ClipboardItem.plainText : UTType(type.rawValue)?.preferredMIMEType
      if let mime, !result.contains(mime) { result.append(mime) }
    }
    return result
  }
  /// The pasteboard type that holds a MIME type.
  static func pasteboardType(forMIME mime: String) -> NSPasteboard.PasteboardType? {
    if mime == ClipboardItem.plainText || mime.hasPrefix(ClipboardItem.plainText + ";") { return .string }
    return UTType(mimeType: mime).map { NSPasteboard.PasteboardType($0.identifier) }
  }
  /// The data for the MIME types asked for that the pasteboard has, at
  /// most OSC 52's 1 MiB in all.
  private func items(_ types: [String]) -> [ClipboardItem] {
    var result: [ClipboardItem] = [], total = 0
    for mime in types {
      guard let type = Self.pasteboardType(forMIME: mime), let data = pasteboard.data(forType: type),
        total + data.count <= KittyClipboard.maximumBytes else { continue }
      total += data.count
      result.append(ClipboardItem(mime: mime, data: data))
    }
    return result
  }

  /// The default read decision: a sheet on the terminal's window, Deny first.
  @MainActor public static func askToRead(
    types: [String], window: NSWindow?, answer: @escaping (ClipboardReadAnswer) -> Void
  ) {
    let alert = NSAlert()
    alert.messageText = "Let the program in this terminal read the clipboard?"
    alert.informativeText = "It asks for \(types.joined(separator: ", ")). It will see what you copied."
    alert.addButton(withTitle: "Deny")
    alert.addButton(withTitle: "Allow Once")
    alert.addButton(withTitle: "Always Allow")
    func choice(_ response: NSApplication.ModalResponse) -> ClipboardReadAnswer {
      switch response {
      case .alertSecondButtonReturn: return .allowOnce
      case .alertThirdButtonReturn: return .alwaysAllow
      default: return .deny
      }
    }
    if let window {
      alert.beginSheetModal(for: window) { answer(choice($0)) }
    } else {
      answer(choice(alert.runModal()))
    }
  }

  package func request(_ request: ClipboardWriteRequest, from window: NSWindow?) {
    precondition(Thread.isMainThread)
    guard request.isLive, !deniedSessions.contains(request.sessionID) else {
      request.resolve(false) { _ in }
      return
    }
    guard String(data: request.data, encoding: .utf8) != nil else {
      request.resolve(false) { _ in }
      return
    }
    let pendingCount = queued.count + (active == nil ? 0 : 1)
    guard pendingCount < Self.maximumPending else {
      request.resolve(false) { _ in }
      return
    }
    queued.append(Pending(request, window: window))
    presentNext()
  }

  /// Explicit copy is a local user action, so it never prompts. The terminal
  /// owner produces immutable text asynchronously; this bridge alone decides
  /// whether that completion may still change the host pasteboard.
  package func copy(from session: TerminalSession, selectionRevision: UInt64) {
    precondition(Thread.isMainThread)
    // `Session.selection` rejects synchronously before it schedules any main
    // completion. Do not supersede an already allowed OSC 52 write unless the
    // explicit copy was actually admitted to the owner queue.
    // Unchecked Sendable: mutable `owner`, `permit`, and `observedChangeCount` are confined to `MainActor`.
    final class CopyState: @unchecked Sendable {
      weak var owner: ClipboardAccess?
      var permit: UInt64?
      var observedChangeCount: Int?
      init(_ owner: ClipboardAccess) { self.owner = owner }
    }
    let state = CopyState(self)
    let admitted = session.selection(.copy(expectedSelectionRevision: selectionRevision)) { result in
      guard let owner = state.owner, let permit = state.permit, let observedChangeCount = state.observedChangeCount,
        owner.latestWritePermit == permit,
        case .success(let copiedText) = result, let copiedText
      else { return }
      owner.write([.text(Data(copiedText.utf8))], permit: permit,
        expectedChangeCount: observedChangeCount)
    }
    guard admitted else { return }
    state.permit = issueWritePermit()
    state.observedChangeCount = pasteboard.changeCount
  }

  package func cancel(sessionID: UUID) {
    precondition(Thread.isMainThread)
    queued.removeAll { pending in
      guard pending.request.sessionID == sessionID else { return false }
      pending.cancelled = true
      pending.request.resolve(false) { _ in }
      return true
    }
    if let active, active.request.sessionID == sessionID {
      active.cancelled = true
      self.active = nil
      active.dismiss?()
      active.request.resolve(false) { _ in }
      presentNext()
    }
    deniedSessions.remove(sessionID)
  }

  private func presentNext() {
    guard active == nil else { return }
    while !queued.isEmpty {
      let pending = queued.removeFirst()
      guard !pending.cancelled, pending.request.isLive,
        !deniedSessions.contains(pending.request.sessionID)
      else {
        pending.request.resolve(false) { _ in }
        continue
      }
      active = pending
      pending.dismiss = decide(pending.request, pending.window) { [weak self, weak pending] decision in
        guard let self, let pending, self.active === pending else { return }
        let allowed = decision == .allow && !pending.cancelled && pending.request.isLive
        if decision == .deny, self.denialSilencesSession { self.deniedSessions.insert(pending.request.sessionID) }
        if allowed {
          pending.writePermit = self.issueWritePermit()
          pending.pasteboardChangeCount = self.pasteboard.changeCount
        }
        // Unchecked Sendable: weak `owner` is read exclusively on `MainActor`.
        final class OwnerBox: @unchecked Sendable {
          weak var owner: ClipboardAccess?
          init(_ owner: ClipboardAccess) { self.owner = owner }
        }
        let ownerBox = OwnerBox(self)
        pending.request.resolve(allowed) { [weak pending] accepted in
          guard let self = ownerBox.owner, let pending, self.active === pending else { return }
          if accepted, !pending.cancelled, pending.request.isLive,
            let permit = pending.writePermit, let changeCount = pending.pasteboardChangeCount
          {
            self.write(pending.request.items, permit: permit, expectedChangeCount: changeCount)
          }
          self.active = nil
          self.presentNext()
        }
      }
      return
    }
  }

  private func issueWritePermit() -> UInt64 {
    latestWritePermit &+= 1
    return latestWritePermit
  }

  /// The only pasteboard mutation path. A delayed owner completion cannot
  /// overwrite either a newer accepted request or an external clipboard edit.
  private func write(_ items: [ClipboardItem], permit: UInt64, expectedChangeCount: Int) {
    guard permit == latestWritePermit, pasteboard.changeCount == expectedChangeCount else { return }
    pasteboard.clearContents()
    for item in items {
      // A MIME type macOS has no type for is not written.
      guard let type = Self.pasteboardType(forMIME: item.mime) else { continue }
      _ = pasteboard.setData(item.data, forType: type)
    }
  }

  /// The default decision: every write is allowed, at once and without a prompt.
  package static func allow(
    request: ClipboardWriteRequest, window: NSWindow?, completion: @escaping (ClipboardAccessDecision) -> Void
  ) -> (() -> Void)? {
    completion(.allow)
    return nil
  }
}
#endif
