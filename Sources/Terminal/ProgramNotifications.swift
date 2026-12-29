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
  private final class Source {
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
    if request.closes, let identifier = request.identifier {
      let delivered = "\(source.token).\(identifier)"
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
    content.sound = .default
    content.interruptionLevel = request.urgency == .low ? .passive : .active
    content.userInfo = ["pane": source.token, "identifier": request.identifier ?? "",
                        "focus": request.focusesOnActivation, "report": request.reportsActivation]
    // An identified notification replaces the one before it with that identifier.
    let identifier = "\(source.token).\(request.identifier ?? UUID().uuidString)"
    let notification = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
    center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
      guard granted else { return }
      center.add(notification)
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
    let activated = response.actionIdentifier == UNNotificationDefaultActionIdentifier
    completionHandler()
    Task { @MainActor in
      guard activated, let token, let canvas = sources.values.first(where: { $0.token == token })?.canvas else { return }
      if report {
        var request = TerminalNotificationRequest()
        request.identifier = identifier.isEmpty ? nil : identifier
        canvas.session.rawInput(request.activationReport)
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
