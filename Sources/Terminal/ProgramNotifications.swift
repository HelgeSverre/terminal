import AppKit
import TerminalEngine
import TerminalHost
import TerminalUI
@preconcurrency import UserNotifications

/// Which panes may post desktop notifications with OSC 9, OSC 777 or OSC 99.
enum ProgramNotificationPolicy: String, Codable, CaseIterable {
  case off, background, always
  var label: String {
    switch self {
    case .off: return "Off"
    case .background: return "From panes in the background"
    case .always: return "From every pane"
    }
  }

  /// Whether a notification is shown, from this preference, the occasion the
  /// program asked for and where its pane is. A pane is focused when it has
  /// the keyboard in the active app's key window, and visible when its
  /// window is on screen, its tab is selected and no other pane is zoomed.
  func shows(_ request: TerminalNotificationRequest, focused: Bool, visible: Bool) -> Bool {
    switch self {
    case .off: return false
    case .background: if focused { return false }
    case .always: break
    }
    switch request.occasion {
    case .always: return true
    case .unfocused: return !focused
    case .invisible: return !focused && !visible
    }
  }
}

/// A pane may post `burst` notifications at once, then one every `interval`
/// seconds, so a program cannot flood Notification Center.
struct ProgramNotificationGate {
  static let burst = 3.0
  static let interval: TimeInterval = 5
  private var tokens = Self.burst
  private var last: TimeInterval?

  mutating func admit(now: TimeInterval) -> Bool {
    guard now.isFinite else { return false }
    if let last, now > last { tokens = min(Self.burst, tokens + (now - last) / Self.interval) }
    last = max(last ?? now, now)
    guard tokens >= 1 else { return false }
    tokens -= 1
    return true
  }
}

/// Posts programs' notifications through Notification Center. Clicking one
/// focuses its pane, reports the click to the program when it asked, or both.
@MainActor final class ProgramNotifier: NSObject, UNUserNotificationCenterDelegate {
  static let shared = ProgramNotifier()

  /// A pane that has posted, with its rate gate and the token that finds it
  /// again when one of its notifications is clicked.
  @MainActor private final class Source {
    var active: [String: String] = [:]
    var categories: [String: UNNotificationCategory] = [:]
    func retire(_ id: String) {
      active[id] = nil
      categories[id] = nil
    }
    weak var canvas: TerminalCanvasView?
    var gate = ProgramNotificationGate()
    let token = UUID().uuidString
    init(_ canvas: TerminalCanvasView) { self.canvas = canvas }
  }
  private var sources: [ObjectIdentifier: Source] = [:]
  private var center: UNUserNotificationCenter?

  func handle(_ request: TerminalNotificationRequest, from canvas: TerminalCanvasView, subtitle: String,
              policy: ProgramNotificationPolicy, focused: Bool, visible: Bool) {
    // Notification Center needs an app bundle; a test host has none.
    guard Bundle.main.bundleIdentifier != nil else { return }
    sources = sources.filter { $0.value.canvas != nil }
    let source = sources[ObjectIdentifier(canvas)] ?? Source(canvas)
    sources[ObjectIdentifier(canvas)] = source
    let center = connectedCenter()
    if request.queriesAlive {
      guard policy != .off, source.gate.admit(now: ProcessInfo.processInfo.systemUptime) else { return }
      Task { @MainActor [weak source] in
        let delivered = await center.deliveredNotifications()
        guard let source, let canvas = source.canvas else { return }
        let ids = delivered.compactMap { note -> String? in
          let info = note.request.content.userInfo
          guard let id = info["identifier"] as? String, !id.isEmpty,
            let version = info["version"] as? String, source.active[note.request.identifier] == version else { return nil }
          return id
        }
        canvas.session.rawInput(request.aliveReport(ids.sorted()))
      }
      return
    }
    if request.closes, let identifier = request.identifier {
      let delivered = "\(source.token).\(identifier)"
      source.retire(delivered)
      center.removePendingNotificationRequests(withIdentifiers: [delivered])
      center.removeDeliveredNotifications(withIdentifiers: [delivered])
      return
    }
    guard policy.shows(request, focused: focused, visible: visible),
          source.gate.admit(now: ProcessInfo.processInfo.systemUptime) else { return }
    let content = UNMutableNotificationContent()
    content.title = request.title
    content.subtitle = subtitle
    content.body = request.body
    content.sound = request.sound == "silent" ? nil : .default
    content.interruptionLevel = request.urgency == .low ? .passive : .active
    let version = UUID().uuidString
    content.userInfo = ["version": version, "pane": source.token, "identifier": request.identifier ?? "",
                        "focus": request.focusesOnActivation, "report": request.reportsActivation]
    // An identified notification replaces the one before it with that identifier.
    let identifier = "\(source.token).\(request.identifier ?? UUID().uuidString)"
    if source.active.count >= 64, source.active[identifier] == nil, let first = source.active.keys.first {
      source.retire(first)
      center.removeDeliveredNotifications(withIdentifiers: [first])
    }
    source.retire(identifier)
    source.active[identifier] = version
    if !request.buttons.isEmpty {
      let buttons = request.buttons.enumerated().map { index, title in
        UNNotificationAction(identifier: String(index + 1), title: title, options: [])
      }
      content.categoryIdentifier = version
      source.categories[identifier] = UNNotificationCategory(identifier: version, actions: buttons,
        intentIdentifiers: [], options: [])
    }
    center.setNotificationCategories(Set(sources.values.flatMap { $0.categories.values }))
    let notification = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
    Task { @MainActor [weak source] in
      guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true,
        let source, source.active[identifier] == version, source.canvas != nil else { return }
      do { try await center.add(notification) } catch { return }
      guard source.active[identifier] == version else { return }
      if request.reportsClose { source.canvas?.session.rawInput(request.untrackedClose) }
      if let expiry = request.expiryMilliseconds, expiry > 0 {
        try? await Task.sleep(for: .milliseconds(expiry))
        guard source.active[identifier] == version else { return }
        source.retire(identifier)
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
      }
    }
  }

  private func connectedCenter() -> UNUserNotificationCenter {
    if let center { return center }
    let connected = UNUserNotificationCenter.current()
    connected.delegate = self
    center = connected
    return connected
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                          withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    // A program's notification shows while the app is active too; the
    // policy has already decided it should.
    completionHandler([.banner, .list, .sound])
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                          withCompletionHandler completionHandler: @escaping () -> Void) {
    let info = response.notification.request.content.userInfo
    let token = info["pane"] as? String, identifier = info["identifier"] as? String ?? ""
    let focus = info["focus"] as? Bool ?? true, report = info["report"] as? Bool ?? false
    let version = info["version"] as? String
    let delivered = response.notification.request.identifier
    let button = Int(response.actionIdentifier)
    let activated = button != nil || response.actionIdentifier == UNNotificationDefaultActionIdentifier
    completionHandler()
    Task { @MainActor in
      guard activated, let token, let version, let source = sources.values.first(where: { $0.token == token }),
        source.active[delivered] == version, let canvas = source.canvas else { return }
      source.retire(delivered)
      if report {
        var request = TerminalNotificationRequest()
        request.identifier = identifier.isEmpty ? nil : identifier
        if let button, (1...4).contains(button) {
          canvas.session.rawInput(Data("\u{1b}]99;i=\(request.identifier ?? "0");\(button)\u{1b}\\".utf8))
        } else { canvas.session.rawInput(request.activationReport) }
      }
      if focus, let owner = canvas.window?.windowController as? TerminalWindow {
        NSApp.activate(ignoringOtherApps: true)
        owner.window?.makeKeyAndOrderFront(nil)
        owner.selectActivePane(canvas)
        owner.window?.makeFirstResponder(canvas)
      }
    }
  }
}
