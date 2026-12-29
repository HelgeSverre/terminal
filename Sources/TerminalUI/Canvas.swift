#if os(macOS)
import AppKit
import QuartzCore
import TerminalEngine
import TerminalHost

/// The AppKit terminal view backed by Metal rendering, keyboard/IME input,
/// pointer selection, find bar integration, and VoiceOver accessibility.
public final class TerminalCanvasView: NSView, @preconcurrency NSTextInputClient {
  package let automationID: String
  /// The terminal session displayed and controlled by this view.
  public let session: TerminalSession
  let rendering: TerminalRendering?
  let clipboard: ClipboardAccess?
  /// The view's active configuration; update via `apply(_:)`.
  public private(set) var configuration: TerminalViewConfiguration
  /// What the program is told about this view's fonts (OSC 7771, APC 25a1).
  private var glyphCoverage: GlyphCoverage?
  private let fastRender = FastRenderBridge()
  private var lastDeliveredTitle: String?
  private var surface: TerminalRendering.SurfaceLease?
  var snapshot: TerminalSnapshot?
  /// Built on demand. Output publishes many snapshots a second and almost none
  /// of them is ever read by an assistive client or a Command-hover, so a new
  /// snapshot only drops the cache.
  var accessibleCache: AccessibilityProjection?
  package private(set) var accessibilityProjectionBuilds = 0
  var accessible: AccessibilityProjection? {
    if let accessibleCache { return accessibleCache }
    guard let value = presentationSnapshot else { return nil }
    let built = AccessibilityProjection(snapshot: value)
    accessibleCache = built
    accessibilityProjectionBuilds += 1
    return built
  }
  var accessibleHistory: AccessibleHistory?
  var hoveredLink: VisibleLinkProjection.Occurrence?
  var linkTargetPreview: LinkTargetPreview?
  // Owned by `MainActor` during view lifetime; nonisolated(unsafe) solely for `deinit` cleanup.
  nonisolated(unsafe) private var linkModifierMonitor: Any?
  var localLinkPress = false
  var selectionNotice: NSTextField?
  /// What the accessible selection or caret is derived from. Comparing this
  /// instead of the projected ranges keeps a redraw from projecting the grid.
  private struct AccessibleSelectionKey: Equatable {
    let selection: TerminalSelectionSnapshot
    let cursorRow: Int
    let cursorColumn: Int
    let followingTail: Bool
    /// Text offsets of a live selection move with the content around it.
    let content: UInt64
  }
  private var lastAccessibleSelection: AccessibleSelectionKey?
  var accessibilityNotificationScheduled = false
  var accessibilityValueChanged = false
  var accessibilitySelectionChanged = false
  var dragging = false
  /// Event number of a click that AppKit admitted through `acceptsFirstMouse`
  /// while the window was not key, and whether that click is still pressed.
  var activatingClick: Int?
  var activatingPress = false
  var originatingKey: NSEvent?
  struct DeliveredKey {
    let key: UInt32
    let text: String
    let logical: String
    let shifted: String
    let baseLayout: String
    let legacyText: String
    let consumedModifiers: UInt32
  }
  var terminalKeys: [UInt16: DeliveredKey] = [:]
  var modifierState = NativeKeyMap.ModifierState()
  var composition = MarkedTextStorage()
  var preeditCache: (revision: UInt64, columns: Int, rows: Int, row: Int, column: Int, value: PreeditPresentation)?
  var cancellingComposition = false
  var compositionMousePress = false
  var cellWidth = 9
  var cellHeight = 19
  var scrollAccumulator = ScrollAccumulator()
  var viewportPresentation = ViewportPresentation()
  // Owned by `MainActor` during view lifetime; nonisolated(unsafe) solely for `deinit` cancellation.
  nonisolated(unsafe) private let blinkWake = BlinkWake()
  /// When the cursor last moved; its blink phase restarts there.
  var cursorBlinkEpoch: TimeInterval = 0
  private var blinkingText: (revision: UInt64, value: Bool)?
  // Owned by `MainActor` during view lifetime; nonisolated(unsafe) solely for `deinit` cleanup.
  nonisolated(unsafe) private var visibilityObservers: [NSObjectProtocol] = []
  var presentationOffsetPixels: CGFloat {
    guard snapshot?.presentationOverscan != nil else { return 0 }
    return viewportPresentation.presentedFraction * CGFloat(cellHeight)
  }
  var presentationGeometry: ViewportGeometry {
    ViewportGeometry(inset: CGFloat(insetPixels), cellWidth: CGFloat(cellWidth),
      cellHeight: CGFloat(cellHeight), offset: presentationOffsetPixels)
  }
  /// Pixels between the last whole row and the bottom inset. Scrolled into
  /// history, the rows that follow the viewport continue into them.
  var presentationOverscanPixels: Int {
    guard let snapshot, snapshot.presentationOverscan != nil else { return 0 }
    return max(0, Int(bounds.height * scale) - 2 * insetPixels - snapshot.rows.count * cellHeight)
  }
  var presentationSnapshot: TerminalSnapshot? {
    guard let snapshot else { return nil }
    return presentationOffsetPixels == 0 && presentationOverscanPixels == 0
      ? snapshot : snapshot.includingPresentationOverscan()
  }
  var fontPoints: CGFloat = 14
  var focused = false
  var tracking: NSTrackingArea?
  private weak var findBar: TerminalFindBar?
  // Invalidates completions of superseded queries and of a closed bar.
  private var findGeneration = 0
  private var findPending = false
  package var onStatus: ((String) -> Void)?
  /// Called whenever the program updates the terminal title (OSC 0 / OSC 2).
  public var onTitle: ((String) -> Void)?
  /// Called synchronously when this view is becoming the window's first responder.
  public var onActivated: (() -> Void)?
  /// Called when the user opens a link (Command-click). Return true when
  /// the host has dealt with it; otherwise, and when unset, the view opens
  /// it with the workspace.
  public var onOpenLink: ((URL) -> Bool)?
  /// Called with the context menu before it is shown, holding Copy, Paste,
  /// a separator, Previous Command, and Next Command. The host adds, removes
  /// or reorders items.
  public var onContextMenu: ((NSMenu) -> Void)?
  /// Called when this view has become the window's first responder.
  public var onFocused: (() -> Void)?
  /// Called when the link target under the pointer changes while hovering
  /// with Command held, or with `nil` when hover clears.
  public var onHoverLink: ((URL?) -> Void)?
  /// Whether the view shows its built-in link target preview while
  /// Command-hovering a link.
  public var showsLinkTargetPreview = true {
    didSet {
      if !showsLinkTargetPreview { updateLinkTargetPreview() }
    }
  }
  /// Decides whether `performKeyEquivalent(with:)` sends a key event to the
  /// terminal instead of letting menus handle it. Defaults to
  /// `TerminalEditMenu.isTextOnlyKey`.
  public var shouldHandleKeyEquivalent: ((NSEvent) -> Bool)?
  private var detached = false
  lazy var protocolDrag = CanvasDrag(view: self)
  package var onObservedSnapshot: ((TerminalSnapshot) -> Void)?
  package func refresh() { redraw() }
  /// Computes the view size in points required to fit `columns` by `rows` cells plus insets.
  public func contentSize(columns: Int, rows: Int) -> NSSize {
    updateMetrics()
    return NSSize(
      width: CGFloat(columns * cellWidth + 2 * insetPixels) / scale,
      height: CGFloat(rows * cellHeight + 2 * insetPixels) / scale)
  }
  package func geometryReport() -> [String: Any] {
    let metal = layer as? CAMetalLayer
    let renderingStatus = rendering?.surfaceStatus(surface, layer: metal)
    return [
      "frame": NSStringFromRect(frame), "bounds": NSStringFromRect(bounds),
      "layer_frame": NSStringFromRect(layer?.frame ?? .zero),
      "drawable_size": NSStringFromSize(metal?.drawableSize ?? .zero),
      "contents_gravity": layer?.contentsGravity.rawValue ?? "",
      "contents_placement": layerContentsPlacement.rawValue,
      "contents_are_flipped": layer?.contentsAreFlipped() ?? false,
      "renderer_matches_layer": renderingStatus?.attached ?? false,
      "completed_snapshot_revision": renderingStatus?.completedSnapshotRevision ?? 0,
      "display_link_target_timestamp": renderingStatus?.lastTargetTimestamp ?? 0,
      "display_link_presentation_target_timestamp":
        renderingStatus?.lastPresentationTargetTimestamp ?? 0,
      "focused": focused,
      "first_responder": window?.firstResponder === self,
    ]
  }

  /// Returns `true` so the terminal accepts keyboard focus.
  public override var acceptsFirstResponder: Bool { true }
  /// Accept the click that activates an unfocused window so it focuses the
  /// pane under the pointer instead of restoring the previously focused pane.
  /// AppKit asks only for clicks in non-key windows; that click only focuses.
  public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
    if let event, event.type == .leftMouseDown { activatingClick = event.eventNumber }
    return true
  }
  /// Uses layer-backed Metal rendering rather than `draw(_:)`.
  public override var wantsUpdateLayer: Bool { true }
  /// Marks the terminal surface opaque for compositor efficiency.
  public override var isOpaque: Bool { true }
  /// Requests a Metal redraw whenever AppKit updates the backing layer.
  public override func updateLayer() { redraw() }
  /// Uses a top-left coordinate origin matching terminal row order.
  public override var isFlipped: Bool { true }
  /// Supplies a `CAMetalLayer` backing layer for Metal rendering.
  public override func makeBackingLayer() -> CALayer { CAMetalLayer() }
  /// Without `rendering` the view draws nothing; without `clipboard` it
  /// refuses clipboard writes and copies nothing.
  public init(frame: NSRect, session: TerminalSession, rendering: TerminalRendering?, clipboard: ClipboardAccess?,
       configuration: TerminalViewConfiguration = TerminalViewConfiguration(), automationID: String = UUID().uuidString) {
    self.automationID = automationID
    self.session = session
    self.rendering = rendering
    self.clipboard = clipboard
    self.configuration = configuration
    super.init(frame: frame)
    fontPoints = configuration.fontSize
    session.attachView()
    session.configure(configuration.session)
    wantsLayer = true
    layer?.backgroundColor = TerminalTheme.color(configuration.session.colors.background).cgColor
    // Let AppKit map top-left placement into the backing layer's coordinate
    // system. Direct layer gravity has different vertical meaning when flipped.
    layerContentsPlacement = .topLeft
    layer?.masksToBounds = true
    if let layer = layer as? CAMetalLayer, let rendering {
      let lease = rendering.attach(layer)
      surface = lease
      fastRender.attach(rendering: rendering, surface: lease)
    } else {
      NSLog("Metal initialization failed: no Metal rendering service")
    }
    registerForDraggedTypes([.fileURL, .string])
    session.setDragHandler { [weak self] command in
      guard let self, !self.detached else { return }
      self.protocolDrag.receive(command)
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.textArea)
    setAccessibilityLabel("Terminal pane")
    setAccessibilityIdentifier("no.helgesverre.terminal.pane." + automationID)
    // Every pane observes modifier changes so Cmd reveals the link beneath
    // the pointer even when another pane owns the keyboard responder.
    linkModifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
      self?.updateLinkHoverForCurrentPointer(modifiers: event.modifierFlags)
      return event
    }
    let fastRender = self.fastRender
    session.onSnapshotImmediate = { snapshot in
      fastRender.submitImmediate(snapshot)
    }
    session.onSnapshot = { [weak self] value in
      guard let self else { return }
      onObservedSnapshot?(value)
      if let old = snapshot,
        old.selectionPresentation?.documentGeneration != value.selectionPresentation?.documentGeneration
          || old.alternate != value.alternate || old.geometry_epoch != value.geometry_epoch
      {
        // Composition is pane-local, while selection belongs to the owner.
        if hasMarkedText() {
          cancelComposition()
        }
      }
      display(value)
    }
    session.requestSnapshot()
    session.onViewStatus = { [weak self] status in self?.onStatus?(status) }
    session.setPointerShapes(Self.pointerShapes)
    updateGlyphCoverage()
    session.onClipboardWrite = { [weak self] request in
      guard let self, let clipboard = self.clipboard else {
        request.resolve(false) { _ in }
        return
      }
      clipboard.request(request, from: self.window)
    }
    session.onClipboardRead = { [weak self] read in
      // Without clipboard access the read is dropped, which refuses it.
      guard let self, let clipboard = self.clipboard else { return }
      clipboard.read(read, from: self.window)
    }
    session.setClipboardClosedHandler { [weak clipboard] sessionID in
      clipboard?.cancel(sessionID: sessionID)
    }
  }
  /// Interface Builder initialization is not supported.
  public required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }

  /// Lets the program ask which code points this view's fonts draw.
  private func updateGlyphCoverage() {
    guard glyphCoverage == nil || glyphCoverage?.family != configuration.fontFamily else { return }
    let coverage = GlyphCoverage(family: configuration.fontFamily)
    glyphCoverage = coverage
    session.setGlyphCoverage { coverage.covers($0) }
  }
  package func detachRenderingSurface() {
    fastRender.detach()
    guard let surface else { return }
    rendering?.detach(surface)
    self.surface = nil
  }
  /// Releases the view's rendering surface, observers, hover state, find bar,
  /// and session binding so a replacement view can attach safely. Idempotent.
  public func detach() {
    guard !detached else { return }
    detached = true
    protocolDrag.reset()
    session.setDragHandler(nil)
    blinkWake.cancel()
    visibilityObservers.forEach { NotificationCenter.default.removeObserver($0) }
    visibilityObservers.removeAll()
    if let linkModifierMonitor {
      NSEvent.removeMonitor(linkModifierMonitor)
      self.linkModifierMonitor = nil
    }
    setHoveredLink(nil)
    updateLinkTargetPreview()
    dismissFind()
    detachRenderingSurface()
    session.detachView()
  }
  deinit {
    blinkWake.cancel()
    visibilityObservers.forEach { NotificationCenter.default.removeObserver($0) }
    if let linkModifierMonitor { NSEvent.removeMonitor(linkModifierMonitor) }
    let session = session
    MainActor.assumeIsolated {
      if !detached {
        detachRenderingSurface()
        session.detachView()
      }
    }
  }
  private func display(_ value: TerminalSnapshot) {
    let previousSelectionRevision = snapshot?.selection.revision
    let geometryChanged = snapshot?.geometry_epoch != value.geometry_epoch
      || snapshot?.alternate != value.alternate
      || snapshot?.viewport_clamp_revision != value.viewport_clamp_revision
    let beganReportingMouse = snapshot?.modes.mouse != value.modes.mouse && value.modes.mouse != 0
    if geometryChanged || beganReportingMouse || value.following_tail && viewportPresentation.pending == nil {
      viewportPresentation.reset(offset: value.scroll_offset)
    } else {
      let pinnedGrowth = snapshot.map { $0.following_tail ? 0 : value.history_rows - $0.history_rows } ?? 0
      viewportPresentation.publish(offset: value.scroll_offset, pinnedGrowth: pinnedGrowth, now: CACurrentMediaTime())
    }
    if snapshot?.cursor.row != value.cursor.row || snapshot?.cursor.col != value.cursor.col {
      cursorBlinkEpoch = CACurrentMediaTime()
    }
    let pointerShape = snapshot?.modes.pointer_shape
    snapshot = value
    if pointerShape != value.modes.pointer_shape { pointerShapeChanged() }
    accessibleCache = nil
    if hasMarkedText() { inputContext?.invalidateCharacterCoordinates() }
    if previousSelectionRevision != value.selection.revision,
      let failure = value.selection.issue {
      showSelectionNotice(failure)
    }
    if NSEvent.modifierFlags.contains(.command) || hoveredLink != nil {
      updateLinkHoverForCurrentPointer(modifiers: NSEvent.modifierFlags)
    }
    redraw()
    if lastDeliveredTitle != value.title {
      lastDeliveredTitle = value.title
      onTitle?(value.title)
    }
    accessibilityChanged(value: true)
  }
  /// Applies an updated view and session configuration to this live terminal view.
  public func apply(_ configuration: TerminalViewConfiguration) {
    let fontSizeChanged = configuration.fontSize != self.configuration.fontSize
    self.configuration = configuration
    if fontSizeChanged { fontPoints = configuration.fontSize }
    layer?.backgroundColor = TerminalTheme.color(configuration.session.colors.background).cgColor
    session.configure(configuration.session)
    updateGlyphCoverage()
    findBar?.apply(TerminalChromeColors(configuration.session.colors))
    updateLinkTargetPreview()
    updateGeometry()
  }
  package func updateFocus() {
    guard !detached else { return }
    let value = window?.isKeyWindow == true && window?.firstResponder === self
    if !value {
      if dragging {
        dragging = false
        _ = session.selection(.commit)
      }
      setHoveredLink(nil)
      updateLinkTargetPreview()
      releaseOwnedKeys()
      if hasMarkedText() { cancelComposition() }
    }
    if focused != value {
      if value { modifierState.beginFocus(modifiers: modifiers(NSEvent.modifierFlags)) }
      focused = value
      session.input(key: 2, event: value ? 1 : 0)
      redraw()
    }
  }
  private func handleVisibilityChange() {
    guard !detached else { return }
    if let surface, !isHiddenOrHasHiddenAncestor, window?.isMiniaturized != true,
      window?.occlusionState.contains(.visible) == true {
      rendering?.surfaceBecameVisible(surface)
    }
    redraw()
  }
  /// Updates window visibility/key observers, geometry, and focus reporting when moving between windows.
  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard !detached else { return }
    visibilityObservers.forEach { NotificationCenter.default.removeObserver($0) }
    visibilityObservers.removeAll()
    if let window {
      for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
        NSWindow.didDeminiaturizeNotification] {
        visibilityObservers.append(NotificationCenter.default.addObserver(forName: name, object: window,
          queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.handleVisibilityChange() } })
      }
      for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
        visibilityObservers.append(NotificationCenter.default.addObserver(forName: name, object: window,
          queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.updateFocus() } })
      }
      window.acceptsMouseMovedEvents = true
      updateGeometry()
      handleVisibilityChange()
      updateFocus()
    } else {
      blinkWake.cancel()
      updateFocus()
    }
  }
  /// Recomputes pixel geometry when display scale or color space changes.
  public override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    updateGeometry()
  }
  /// Recomputes grid geometry and notifies the session when the view resizes.
  public override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    updateGeometry()
  }
  /// Activates the view, notifies `onActivated`/`onFocused`, and updates focus reporting.
  public override func becomeFirstResponder() -> Bool {
    // The window owns title publication.  Notify it synchronously so changing
    // panes immediately restores this pane's cached title, even if a later
    // responder change moves focus into a transient control.
    onActivated?()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.updateFocus()
      self.onFocused?()
    }
    return true
  }
  /// Releases tracked keys, cancels active IME composition, and emits focus-out if enabled.
  public override func resignFirstResponder() -> Bool {
    releaseOwnedKeys()
    if focused {
      focused = false
      session.input(key: 2, event: 0)
    }
    cancelComposition()
    redraw()
    return true
  }
  var insetPixels: Int { Int((min(200, max(0, configuration.contentInset)) * scale).rounded()) }
  var scale: CGFloat { window?.backingScaleFactor ?? 2 }
  /// Grid sizing is also needed before the first AppKit layout pass, when the
  /// canvas still has a zero frame. Keep font metrics independent of bounds so
  /// a requested startup grid does not use the seed cell dimensions.
  func updateMetrics() {
    let font = TerminalFont.appKit(size: fontPoints, family: configuration.fontFamily)
    cellWidth = max(
      1, Int(ceil(("M" as NSString).size(withAttributes: [.font: font]).width * scale)))
    cellHeight = max(1, Int(ceil((font.ascender - font.descender + 3) * scale)))
  }
  /// The grid the view's bounds hold at the current font, or nil while the
  /// view is too small to hold one.
  /// The text on screen, one line per row, without trailing spaces.
  public var visibleText: String {
    guard let snapshot else { return "" }
    return snapshot.rows.map { row in
      // The second cell of a wide character holds nothing of its own.
      var line = row.cells.map { $0.kind == .continuation ? "" : ($0.text.isEmpty ? " " : $0.text) }.joined()
      while line.hasSuffix(" ") { line.removeLast() }
      return line
    }.joined(separator: "\n")
  }
  /// The grid the view's bounds hold at the current font, or nil while the
  /// view is too small to hold one.
  public var gridSize: (columns: Int, rows: Int)? { gridForBounds }
  package var gridForBounds: (columns: Int, rows: Int)? {
    guard bounds.width > 16, bounds.height > 16, cellWidth > 0, cellHeight > 0 else { return nil }
    return (
      max(1, min(4096, Int((bounds.width * scale - CGFloat(2 * insetPixels)) / CGFloat(cellWidth)))),
      max(1, min(4096, Int((bounds.height * scale - CGFloat(2 * insetPixels)) / CGFloat(cellHeight))))
    )
  }

  private func updateGeometry() {
    guard !detached else { return }
    guard bounds.width > 16, bounds.height > 16 else { return }
    updateMetrics()
    if let layer = layer as? CAMetalLayer {
      layer.contentsScale = scale
      layer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
    }
    guard let (cols, rows) = gridForBounds else { return }
    rendering?.prewarm(
      cellWidth: cellWidth, cellHeight: cellHeight, fontSize: fontPoints * scale, family: configuration.fontFamily)
    session.resize(cols: cols, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
    positionSelectionNotice()
    updateLinkTargetPreview()
    inputContext?.invalidateCharacterCoordinates()
    redraw()
  }
  func showSelectionNotice(_ failure: TerminalSelectionFailure) {
    guard window != nil else { return }
    let message: String
    switch failure {
    case .evicted: message = "Selected text left scrollback."
    case .changedContent: message = "Selected text changed."
    case .staleTarget: message = "Output changed. Select the text again."
    case .limitExceeded: message = "Selection is too large."
    case .busy: message = "Selection is busy. Try again."
    case .noSelection, .cancelled: return
    }
    selectionNotice?.removeFromSuperview()
    let notice = NSTextField(labelWithString: "  \(message)  ")
    notice.font = .systemFont(ofSize: 11)
    let chrome = TerminalChromeColors(configuration.session.colors)
    notice.textColor = TerminalTheme.color(chrome.secondary)
    notice.backgroundColor = TerminalTheme.color(chrome.background)
    notice.drawsBackground = true
    notice.alignment = .center
    notice.lineBreakMode = .byTruncatingTail
    notice.wantsLayer = true
    notice.layer?.cornerRadius = 4
    notice.layer?.masksToBounds = true
    notice.setAccessibilityLabel(message)
    notice.setAccessibilityIdentifier("no.helgesverre.terminal.selection-notice")
    selectionNotice = notice
    addSubview(notice)
    positionSelectionNotice()
    NSAccessibility.post(element: self, notification: .announcementRequested,
      userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak notice] in
      guard let self, let notice, selectionNotice === notice else { return }
      notice.removeFromSuperview()
      selectionNotice = nil
    }
  }
  private func positionSelectionNotice() {
    guard let notice = selectionNotice else { return }
    notice.sizeToFit()
    let width = min(notice.frame.width, max(1, bounds.width - 16))
    notice.frame = NSRect(x: max(8, bounds.width - width - 8), y: 8,
      width: width, height: max(20, notice.frame.height))
  }
  @discardableResult func requestSelection(_ action: TerminalSelectionAction) -> Bool {
    let admitted = session.selection(action)
    if !admitted { showSelectionNotice(.busy) }
    return admitted
  }
  private var requestedFirstFrame = false
  private func scheduleBlink(_ deadline: TimeInterval?) {
    blinkWake.schedule(deadline, now: CACurrentMediaTime()) { [weak self] in self?.redraw() }
  }
  /// A pane hidden during the cursor's off phase would otherwise keep that frame.
  public override func viewDidUnhide() {
    super.viewDidUnhide()
    handleVisibilityChange()
  }
  func redraw() {
    guard !detached else { return }
    let selected = snapshot.map {
      AccessibleSelectionKey(
        selection: $0.selection,
        cursorRow: $0.cursor.row,
        cursorColumn: $0.cursor.col,
        followingTail: $0.following_tail,
        content: $0.selection.phase == .none ? 0 : $0.revision
      )
    }
    if selected != lastAccessibleSelection {
      lastAccessibleSelection = selected
      accessibilityChanged(selection: true)
    }
    // The window server reports a new window visible some 25 ms after it is
    // ordered in. The first frame does not wait for that report, so the
    // window arrives with its content instead of blank.
    let awaitsFirstFrame = !requestedFirstFrame && window?.isVisible == true
    guard let value = presentationSnapshot, !isHiddenOrHasHiddenAncestor, window?.isMiniaturized != true,
      window?.occlusionState.contains(.visible) == true || awaitsFirstFrame
        || RenderingDiagnostics.drawsWhenOccluded
    else { fastRender.clearTemplate(); scheduleBlink(nil); return }
    let configuredCursorStyle = configuration.cursorStyle.flatMap {
      (1...6).contains(Int($0)) ? Int($0) : nil
    }
    let shape = configuredCursorStyle ?? value.cursor.shape
    // Redraws outnumber snapshots; the cell scan runs once per snapshot.
    if blinkingText?.revision != value.revision { blinkingText = (value.revision, value.hasBlinkingText) }
    let blink = TerminalBlinkPresentation(now: CACurrentMediaTime(), cursorEpoch: cursorBlinkEpoch, cursorShape: shape,
      cursor: value.cursor.visible && value.following_tail && focused, text: blinkingText?.value == true)
    scheduleBlink(blink.nextDeadline)
    if let surface {
      requestedFirstFrame = true
      let width = Int(bounds.width * scale)
      let height = Int(bounds.height * scale)
      let backingScale = max(1, Int(scale.rounded()))
      let preedit = preeditPresentation
      let linkUnderline = hoveredLink?.gridSegments ?? []
      let scrollOffset = Float(presentationOffsetPixels)
      let overscan = presentationOverscanPixels
      let eligibleForFastPath = value.following_tail && value.presentationOverscan == nil
        && scrollOffset == 0 && overscan == 0 && preedit == nil && linkUnderline.isEmpty
        && viewportPresentation.pending == nil
      let shouldSubmit: Bool
      if eligibleForFastPath {
        let style = FastRenderBridge.GeometryStyle(
          width: width, height: height, inset: insetPixels, cellWidth: cellWidth, cellHeight: cellHeight,
          fontSize: fontPoints * scale, focused: focused, colors: configuration.session.colors,
          fontFamily: configuration.fontFamily, ligatures: configuration.ligatures,
          backingScale: backingScale, cursorStyle: configuredCursorStyle)
        shouldSubmit = fastRender.updateAndShouldSubmit(
          style: style, snapshot: value, cursorVisible: blink.cursorVisible,
          textVisible: blink.textVisible, cursorShape: shape)
      } else {
        fastRender.clearTemplate()
        shouldSubmit = true
      }
      if shouldSubmit {
        rendering?.request(
          surface, latest: RenderRequest(
          snapshot: value, width: width, height: height,
          inset: insetPixels, cellWidth: cellWidth, cellHeight: cellHeight,
          fontSize: fontPoints * scale,
          focused: focused, linkUnderline: linkUnderline, colors: configuration.session.colors,
          fontFamily: configuration.fontFamily, ligatures: configuration.ligatures,
          backingScale: backingScale, cursorVisible: blink.cursorVisible,
          textVisible: blink.textVisible, cursorShape: shape,
          scrollOffsetPixels: scrollOffset, viewportRows: snapshot?.rows.count,
          viewportOverscanPixels: overscan,
          preedit: preedit))
      }
    }
  }
  @discardableResult func send(
    _ text: String = "", key: UInt32 = 0, mods: UInt32 = 0, event: UInt32 = 0
  ) -> Bool {
    session.input(text, key: key, modifiers: mods, event: event)
  }
  /// Whether the terminal currently has a non-empty text selection.
  public var hasSelection: Bool { snapshot.map { $0.selection.phase != .none } ?? false }
  /// The selected text, as Copy would put it on the pasteboard. Gives nil
  /// when nothing is selected or the selection changed before it was read.
  public func selectedText(_ completion: @escaping @MainActor (String?) -> Void) {
    guard let value = snapshot, value.selection.phase != .none else { return completion(nil) }
    let admitted = session.selection(.copy(expectedSelectionRevision: value.selection.revision)) { result in
      completion((try? result.get()) ?? nil)
    }
    if !admitted { completion(nil) }
  }
  /// Removes the selection.
  public func clearSelection() { _ = session.selection(.clear) }
  /// Copies the current selection to the configured pasteboard.
  @objc public func copy(_ sender: Any?) {
    guard let value = snapshot, value.selection.phase != .none, let clipboard else { return }
    clipboard.copy(from: session, selectionRevision: value.selection.revision)
  }
  /// Copy is offered only when there is a selection to copy.
  @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
    guard item.action == #selector(copy(_:)) else { return true }
    return snapshot.map { $0.selection.phase != .none } ?? false
  }
  /// Stops a paste that is still being delivered.
  @objc public func cancelPaste(_ sender: Any?) { session.cancelPaste() }
  /// Clears the display, keeping the prompt being edited.
  @objc public func clearScreen(_ sender: Any?) {
    session.clearDisplay()
  }
  /// Performs a hard terminal reset on the underlying session.
  @objc public func resetTerminal(_ sender: Any?) {
    session.reset()
  }
  /// Pastes text from the configured `ClipboardAccess` pasteboard (falling
  /// back to the general pasteboard when `clipboard` is nil). A program that
  /// set mode 5522 is told the clipboard's MIME types instead and reads what
  /// it wants.
  @objc public func paste(_ sender: Any?) {
    if snapshot?.modes.paste_events == true, let clipboard {
      clipboard.announcePaste(to: session)
      return
    }
    if let text = (clipboard?.pasteboard ?? .general).string(forType: .string) { send(text, key: 1) }
  }
  /// Selects all currently visible rows in the terminal viewport.
  public override func selectAll(_ sender: Any?) {
    guard let value = snapshot,
      let start = value.selectionHit(row: 0, boundary: 0),
      let end = value.selectionHit(row: value.rows.count - 1, boundary: value.cols)
    else { return }
    requestSelection(.range(start: start, end: end, mode: .linear))
  }
  /// Automation submits the same immutable displayed-row proof as a gesture.
  @discardableResult package func selectVisibleText(
    fromRow: Int, fromColumn: Int, toRow: Int, toColumn: Int
  ) -> Bool {
    guard let value = snapshot,
      let start = value.selectionHit(row: fromRow, boundary: fromColumn),
      let end = value.selectionHit(row: toRow, boundary: toColumn) else { return false }
    return requestSelection(.range(start: start, end: end, mode: .linear))
  }
  /// Live font size in points, reflecting zoom actions without mutating `configuration.fontSize`.
  public var fontSize: CGFloat { fontPoints }
  /// Increases the live font size by 1 point (up to 40 pt) and remeasures the grid.
  @objc public func increaseFont(_ sender: Any?) {
    fontPoints = min(40, fontPoints + 1)
    updateGeometry()
  }
  /// Decreases the live font size by 1 point (down to 8 pt) and remeasures the grid.
  @objc public func decreaseFont(_ sender: Any?) {
    fontPoints = max(8, fontPoints - 1)
    updateGeometry()
  }
  /// Restores the live font size to `configuration.fontSize` and remeasures the grid.
  @objc public func resetFont(_ sender: Any?) {
    fontPoints = configuration.fontSize
    updateGeometry()
  }
  /// Whether an attached `TerminalFindBar` is currently visible.
  public var isFindVisible: Bool { findBar.map { !$0.isHidden } ?? false }
  /// Whether the attached find bar currently has search matches.
  public var hasFindMatches: Bool { findBar?.hasMatches ?? false }
  /// Whether stepping to the next (older) search match is currently available.
  public var canFindNext: Bool { isFindVisible && hasFindMatches }
  /// Whether stepping to the previous (newer) search match is currently available.
  public var canFindPrevious: Bool { isFindVisible && hasFindMatches }
  /// Gives the view a find bar, which the Find actions then open. The host
  /// owns the bar's place in the layout: add it as a sibling over the top
  /// edge of this view, `TerminalFindBar.height` tall. It hides itself.
  public func attach(findBar: TerminalFindBar) {
    self.findBar = findBar
    findBar.apply(TerminalChromeColors(configuration.session.colors))
    findBar.onQuery = { [weak self] query in self?.runFind(query) }
    findBar.onStep = { [weak self] older in self?.stepFind(older: older) }
    findBar.onClose = { [weak self] in self?.dismissFind() }
  }
  /// Opens the attached find bar. Without one, nothing happens; a host with
  /// its own search interface calls `TerminalSession.search` instead.
  @objc public func find(_ sender: Any?) {
    guard let findBar else { return }
    let reopening = findBar.isHidden
    findBar.open()
    // Closing cleared the decorations; an earlier query is searched again.
    if reopening { runFind(findBar.query) }
  }
  /// Advances the attached find bar to the next older search match.
  @objc public func findNext(_ sender: Any?) { stepFind(older: true) }
  /// Moves the attached find bar to the previous newer search match.
  @objc public func findPrevious(_ sender: Any?) { stepFind(older: false) }
  private func runFind(_ query: String) {
    findGeneration += 1
    guard let findBar else { return }
    guard !query.isEmpty else {
      findPending = false
      session.searchClear()
      findBar.show(.idle)
      return
    }
    let generation = findGeneration
    findPending = true
    findBar.show(.searching)
    session.search(query, options: findBar.options) { [weak self] outcome, position in
      guard let self, self.findGeneration == generation, let findBar = self.findBar else { return }
      self.findPending = false
      switch outcome {
      case .found:
        if let position {
          findBar.show(.matches(index: position.index, total: position.total, capped: position.capped))
        } else { findBar.show(.noMatches) }
      case .missing: findBar.show(.noMatches)
      // A newer query or a close already owns the label.
      case .cancelled: break
      case .changed: findBar.show(.failed("Output changed"))
      case .invalidQuery: findBar.show(.failed("Invalid search expression"))
      case .resourceLimit: findBar.show(.failed("Search limit exceeded"))
      }
    }
  }
  private func stepFind(older: Bool) {
    guard let findBar else { return }
    if findBar.isHidden { find(nil); return }
    let query = findBar.query
    // Return during a running search waits for it instead of restarting it.
    guard !query.isEmpty, !findPending else { return }
    // Without an accepted match set there is nothing to step through; this
    // also picks up output that arrived after a search found nothing.
    guard case .matches = findBar.result else { runFind(query); return }
    let generation = findGeneration
    session.searchNavigate(older: older) { [weak self] position in
      guard let self, self.findGeneration == generation, let findBar = self.findBar else { return }
      if let position {
        findBar.show(.matches(index: position.index, total: position.total, capped: position.capped))
      } else {
        // Every retained match was overwritten or evicted; search afresh.
        self.runFind(query)
      }
    }
  }
  /// Hides the attached find bar, clears search highlights, and restores keyboard focus if needed.
  public func dismissFind() {
    findGeneration += 1
    findPending = false
    session.searchClear()
    let findHadFocus = findBar.map { bar in
      (window?.firstResponder as? NSView)?.isDescendant(of: bar) == true
    } ?? false
    findBar?.hide()
    if findHadFocus && !isHiddenOrHasHiddenAncestor && !detached {
      window?.makeFirstResponder(self)
    }
  }
  /// Accepts dragged file URLs and text strings with copy semantics.
  public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    protocolDrag.enter(sender)
  }
  public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    protocolDrag.update(sender)
  }
  public override func draggingExited(_ sender: NSDraggingInfo?) { protocolDrag.leave() }
  /// Pastes shell-escaped dragged file paths or plain dragged text into the session.
  public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    if protocolDrag.negotiating { return protocolDrag.drop(sender) }
    if let urls = sender.draggingPasteboard.readObjects(
      forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty
    {
      send(
        urls.map { "'" + $0.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(
          separator: " "), key: 1)
      return true
    }
    if let text = sender.draggingPasteboard.string(forType: .string) {
      send(text, key: 1)
      return true
    }
    return false
  }
}
#endif
