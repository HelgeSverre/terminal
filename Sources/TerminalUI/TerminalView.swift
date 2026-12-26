#if canImport(SwiftUI)
import SwiftUI
import TerminalHost

/// A terminal for SwiftUI, on macOS and iOS: the session drawn and typed
/// into. Give each `TerminalView` its own session; one renderer serves them all.
///
/// ```swift
/// TerminalView(session: session, rendering: rendering)
///   .onTerminalTitle { title in self.title = title }
/// ```
public struct TerminalView {
  let session: TerminalSession
  let rendering: TerminalRendering?
  let configuration: TerminalViewConfiguration
  var onTitle: ((String) -> Void)?
  var onOpenLink: ((URL) -> Bool)?
  var onCommandEvent: ((TerminalCommandEvent) -> Void)?
  var onOSCEvent: ((TerminalOSCEvent) -> Void)?
  var observedOSCCodes: Set<Int>?
  var onResize: ((Int, Int) -> Void)?
  #if os(macOS)
  private enum ClipboardChoice {
    case shared
    case explicit(ClipboardAccess?)
  }
  /// Tracks find bar attachment across SwiftUI updates.
  public final class Coordinator {
    weak var attachedFindBar: TerminalFindBar?
    /// Creates a SwiftUI coordinator for `TerminalView`.
    public init() {}
  }
  private let clipboardChoice: ClipboardChoice
  var onContextMenu: ((NSMenu) -> Void)?
  var onActivated: (() -> Void)?
  var onFocused: (() -> Void)?
  var onHoverLink: ((URL?) -> Void)?
  var showsLinkTargetPreview: Bool?
  var shouldHandleKeyEquivalent: ((NSEvent) -> Bool)?
  var findBar: TerminalFindBar?
  /// Uses the shared `ClipboardAccess.general` on macOS.
  public init(session: TerminalSession, rendering: TerminalRendering?,
              configuration: TerminalViewConfiguration = TerminalViewConfiguration()) {
    self.session = session; self.rendering = rendering; self.clipboardChoice = .shared; self.configuration = configuration
  }
  /// Uses an explicit `ClipboardAccess`; pass `nil` to disable Copy and OSC 52.
  public init(session: TerminalSession, rendering: TerminalRendering?, clipboard: ClipboardAccess?,
              configuration: TerminalViewConfiguration = TerminalViewConfiguration()) {
    self.session = session; self.rendering = rendering; self.clipboardChoice = .explicit(clipboard); self.configuration = configuration
  }
  #else
  /// Creates a SwiftUI terminal view displaying `session` with `rendering`.
  public init(session: TerminalSession, rendering: TerminalRendering?,
              configuration: TerminalViewConfiguration = TerminalViewConfiguration()) {
    self.session = session; self.rendering = rendering; self.configuration = configuration
  }
  #endif
  /// Called with the title the program sets.
  public func onTerminalTitle(_ handler: @escaping (String) -> Void) -> TerminalView {
    var copy = self
    copy.onTitle = handler
    return copy
  }
  /// Called when the user opens a link. Return true when the host has handled it.
  public func onOpenLink(_ handler: @escaping (URL) -> Bool) -> TerminalView {
    var copy = self
    copy.onOpenLink = handler
    return copy
  }
  /// Called on the main actor when shell-reported OSC 133 command markers arrive.
  public func onCommandEvent(_ handler: @escaping (TerminalCommandEvent) -> Void) -> TerminalView {
    var copy = self
    copy.onCommandEvent = handler
    return copy
  }
  /// Called on the main actor when an observed numeric OSC sequence arrives.
  public func onOSCEvent(_ handler: @escaping (TerminalOSCEvent) -> Void) -> TerminalView {
    var copy = self
    copy.onOSCEvent = handler
    return copy
  }
  /// Configures which numeric OSC codes are delivered to `onOSCEvent`.
  /// Clipboard codes (`52` and `5522`) are always excluded.
  public func observedOSCCodes(_ codes: Set<Int>) -> TerminalView {
    var copy = self
    copy.observedOSCCodes = codes
    return copy
  }
  /// Called on the main actor when the session's committed grid size changes.
  public func onTerminalResize(_ handler: @escaping (Int, Int) -> Void) -> TerminalView {
    var copy = self
    copy.onResize = handler
    return copy
  }
  @MainActor private func applySessionModifiers() {
    if let onCommandEvent {
      session.onCommandEvent = { event in onCommandEvent(event) }
    }
    if let onOSCEvent {
      session.onOSCEvent = { event in onOSCEvent(event) }
    }
    if let observedOSCCodes {
      session.setObservedOSCCodes(observedOSCCodes)
    }
    if let onResize {
      session.onResize = { columns, rows in onResize(columns, rows) }
    }
  }
  #if os(macOS)
  /// Called with the context menu before it is shown.
  public func onContextMenu(_ handler: @escaping (NSMenu) -> Void) -> TerminalView {
    var copy = self
    copy.onContextMenu = handler
    return copy
  }
  /// Called when the view is becoming the window's first responder.
  public func onActivated(_ handler: @escaping () -> Void) -> TerminalView {
    var copy = self
    copy.onActivated = handler
    return copy
  }
  /// Called when the view has become the window's first responder.
  public func onFocused(_ handler: @escaping () -> Void) -> TerminalView {
    var copy = self
    copy.onFocused = handler
    return copy
  }
  /// Called when the hovered link changes while Command is held, or with `nil` when cleared.
  public func onHoverLink(_ handler: @escaping (URL?) -> Void) -> TerminalView {
    var copy = self
    copy.onHoverLink = handler
    return copy
  }
  /// Controls whether the view shows its built-in link target preview on Command-hover.
  public func showsLinkTargetPreview(_ shows: Bool) -> TerminalView {
    var copy = self
    copy.showsLinkTargetPreview = shows
    return copy
  }
  /// Decides whether `performKeyEquivalent(with:)` sends a key event to the terminal.
  public func shouldHandleKeyEquivalent(_ handler: @escaping (NSEvent) -> Bool) -> TerminalView {
    var copy = self
    copy.shouldHandleKeyEquivalent = handler
    return copy
  }
  /// Attaches a `TerminalFindBar` for the Find actions on the underlying view.
  public func findBar(_ findBar: TerminalFindBar?) -> TerminalView {
    var copy = self
    copy.findBar = findBar
    return copy
  }
  @MainActor func make(coordinator: Coordinator) -> TerminalCanvasView {
    let clipboard: ClipboardAccess?
    switch clipboardChoice {
    case .shared: clipboard = .general
    case .explicit(let explicit): clipboard = explicit
    }
    let view = TerminalCanvasView(frame: .zero, session: session, rendering: rendering, clipboard: clipboard,
                                  configuration: configuration)
    applyModifiers(to: view, coordinator: coordinator)
    return view
  }
  @MainActor func update(_ view: TerminalCanvasView, coordinator: Coordinator) {
    applyModifiers(to: view, coordinator: coordinator)
    if view.configuration != configuration {
      view.apply(configuration)
    }
  }
  @MainActor private func applyModifiers(to view: TerminalCanvasView, coordinator: Coordinator) {
    view.onTitle = onTitle
    view.onOpenLink = onOpenLink
    applySessionModifiers()
    view.onContextMenu = onContextMenu
    view.onActivated = onActivated
    view.onFocused = onFocused
    view.onHoverLink = onHoverLink
    if let showsLinkTargetPreview {
      view.showsLinkTargetPreview = showsLinkTargetPreview
    }
    view.shouldHandleKeyEquivalent = shouldHandleKeyEquivalent
    if let findBar {
      if coordinator.attachedFindBar !== findBar {
        view.attach(findBar: findBar)
        coordinator.attachedFindBar = findBar
      }
    } else {
      coordinator.attachedFindBar = nil
    }
  }
  #else
  @MainActor func make() -> TerminalCanvasView {
    let view = TerminalCanvasView(frame: .zero, session: session, rendering: rendering, configuration: configuration)
    view.onTitle = onTitle
    view.onOpenLink = onOpenLink
    applySessionModifiers()
    return view
  }
  @MainActor func update(_ view: TerminalCanvasView) {
    view.onTitle = onTitle
    view.onOpenLink = onOpenLink
    applySessionModifiers()
    if view.configuration != configuration {
      view.apply(configuration)
    }
  }
  #endif
}

#if os(macOS)
extension TerminalView: NSViewRepresentable {
  /// Creates the coordinator that tracks find bar attachment across updates.
  public func makeCoordinator() -> Coordinator { Coordinator() }
  /// Creates the underlying `TerminalCanvasView` for AppKit.
  public func makeNSView(context: Context) -> TerminalCanvasView { make(coordinator: context.coordinator) }
  /// Applies updated modifiers and configuration to the underlying `TerminalCanvasView`.
  public func updateNSView(_ view: TerminalCanvasView, context: Context) { update(view, coordinator: context.coordinator) }
}
#else
extension TerminalView: UIViewRepresentable {
  /// Creates the underlying `TerminalCanvasView` for UIKit.
  public func makeUIView(context: Context) -> TerminalCanvasView { make() }
  /// Applies updated modifiers and configuration to the underlying `TerminalCanvasView`.
  public func updateUIView(_ view: TerminalCanvasView, context: Context) { update(view) }
}
#endif
#endif
