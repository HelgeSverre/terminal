#if os(iOS)
import TerminalEngine
import TerminalHost
import UIKit

/// The terminal view on iOS: a session drawn with Metal, typed into with
/// the on-screen or a hardware keyboard, scrolled with a finger.
///
/// iOS starts no processes, so its session runs over a `TerminalTransport`
/// (an SSH channel, say). Tap the view to bring up the keyboard.
public final class TerminalCanvasView: UIView, UITextInput {
  /// The terminal session displayed and controlled by this view.
  public let session: TerminalSession
  let rendering: TerminalRendering?
  // Owned by `MainActor` during view lifetime; nonisolated(unsafe) solely for `deinit` detach.
  nonisolated(unsafe) private var surface: TerminalRendering.SurfaceLease?
  /// The view's active configuration; update via `apply(_:)`.
  public private(set) var configuration: TerminalViewConfiguration
  private var detached = false
  var snapshot: TerminalSnapshot?
  var cellWidth = 1, cellHeight = 1
  let composition = TouchComposition()
  /// Input delegate notified by UIKit when local composition text or selection changes.
  public weak var inputDelegate: UITextInputDelegate?
  /// Style attributes applied by UIKit to active marked preedit text.
  public var markedTextStyle: [NSAttributedString.Key: Any]?
  /// Tokenizer operating over the local IME composition buffer.
  public lazy var tokenizer: UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)
  var heldKeys: [UIKeyboardHIDUsage: TerminalKeyEvent] = [:]
  var interpretingKey: UIKey?
  var selecting = false
  var findController: TouchFindController?
  var clipboardRevision: UInt64 = 0
  private var scrollRemainder: CGFloat = 0
  // Owned by `MainActor` during view lifetime; nonisolated(unsafe) solely for `deinit` cancellation.
  nonisolated(unsafe) private let blinkWake = BlinkWake()
  private var accessibilityDirty = true
  private var cachedAccessibilityElements: [UIAccessibilityElement]?
  /// Called with the title the program set.
  public var onTitle: ((String) -> Void)?
  /// Return true when the host opened the validated link.
  public var onOpenLink: ((URL) -> Bool)?

  /// Backs the view with a `CAMetalLayer` for Metal rendering.
  public override class var layerClass: AnyClass { CAMetalLayer.self }

  /// Without `rendering` the view draws nothing.
  public init(frame: CGRect, session: TerminalSession, rendering: TerminalRendering?,
              configuration: TerminalViewConfiguration = TerminalViewConfiguration()) {
    self.session = session
    self.rendering = rendering
    self.configuration = configuration
    super.init(frame: frame)
    session.attachView()
    session.configure(configuration.session)
    isOpaque = true
    backgroundColor = Self.color(configuration.session.colors.background)
    if let layer = layer as? CAMetalLayer, let rendering { surface = rendering.attach(layer) }
    session.onSnapshot = { [weak self] value in
      guard let self else { return }
      if let previous = self.snapshot,
        previous.selectionPresentation?.documentGeneration != value.selectionPresentation?.documentGeneration
          || previous.alternate != value.alternate || previous.geometry_epoch != value.geometry_epoch
      {
        // Output revisions are expected during composition. Only replacing
        // its document, active screen or geometry invalidates the preedit.
        if !self.composition.text.isEmpty { self.cancelComposition() }
      }
      self.snapshot = value
      self.accessibilityDirty = true
      self.onTitle?(value.title)
      self.redraw()
    }
    session.requestSnapshot()
    addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
    addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(selected(_:))))
    let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
    pan.maximumNumberOfTouches = 1
    addGestureRecognizer(pan)
    isAccessibilityElement = false
    accessibilityLabel = "Terminal"
    NotificationCenter.default.addObserver(self, selector: #selector(suspendInput), name: UIApplication.willResignActiveNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(resumeDrawing), name: UIApplication.didBecomeActiveNotification, object: nil)
  }
  /// Interface Builder initialization is not supported.
  public required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }
  /// Releases the view's rendering surface, observers, blink timer, and
  /// session binding so a replacement view can attach safely. Idempotent.
  public func detach() {
    guard !detached else { return }
    detached = true
    NotificationCenter.default.removeObserver(self)
    blinkWake.cancel()
    if let surface {
      rendering?.detach(surface)
      self.surface = nil
    }
    session.detachView()
  }
  deinit {
    let session = session
    MainActor.assumeIsolated {
      if !detached {
        NotificationCenter.default.removeObserver(self)
        blinkWake.cancel()
        if let surface {
          rendering?.detach(surface)
          self.surface = nil
        }
        session.detachView()
      }
    }
  }

  /// Changes the configuration of a running view.
  public func apply(_ configuration: TerminalViewConfiguration) {
    self.configuration = configuration
    backgroundColor = Self.color(configuration.session.colors.background)
    session.configure(configuration.session)
    updateGeometry()
  }

  private static func color(_ rgb: UInt32) -> UIColor {
    UIColor(
      red: CGFloat((rgb >> 16) & 255) / 255,
      green: CGFloat((rgb >> 8) & 255) / 255,
      blue: CGFloat(rgb & 255) / 255,
      alpha: 1)
  }

  // MARK: Geometry and drawing

  var scale: CGFloat { window?.screen.scale ?? traitCollection.displayScale }
  var insetPixels: Int { Int((min(200, max(0, configuration.contentInset)) * scale).rounded()) }
  func updateMetrics() {
    let font = TerminalFont.core(size: configuration.fontSize, family: configuration.fontFamily)
    var glyph = CGGlyph(0)
    var character = UniChar(77)   // M
    CTFontGetGlyphsForCharacters(font, &character, &glyph, 1)
    var advance = CGSize.zero
    CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &advance, 1)
    cellWidth = max(1, Int(ceil(advance.width * scale)))
    cellHeight = max(1, Int(ceil((CTFontGetAscent(font) + CTFontGetDescent(font) + 3) * scale)))
  }
  /// The grid the view's bounds hold, or nil while it is too small.
  public var gridSize: (columns: Int, rows: Int)? {
    guard bounds.width > 16, bounds.height > 16 else { return nil }
    return (max(1, min(4096, Int((bounds.width * scale - CGFloat(2 * insetPixels)) / CGFloat(cellWidth)))),
            max(1, min(4096, Int((bounds.height * scale - CGFloat(2 * insetPixels)) / CGFloat(cellHeight)))))
  }
  /// The view size, in points, that holds `columns` by `rows` cells.
  public func contentSize(columns: Int, rows: Int) -> CGSize {
    updateMetrics()
    return CGSize(width: CGFloat(columns * cellWidth + 2 * insetPixels) / scale,
                  height: CGFloat(rows * cellHeight + 2 * insetPixels) / scale)
  }
  /// The text on screen, one line per row, without trailing spaces.
  public var visibleText: String {
    guard let snapshot else { return "" }
    return snapshot.rows.map { row in
      var line = row.cells.map { $0.kind == .continuation ? "" : ($0.text.isEmpty ? " " : $0.text) }.joined()
      while line.hasSuffix(" ") { line.removeLast() }
      return line
    }.joined(separator: "\n")
  }
  /// Recomputes grid geometry and drawable dimensions after layout changes.
  public override func layoutSubviews() {
    super.layoutSubviews()
    updateGeometry()
  }
  /// Refreshes grid metrics and rendering when the view joins or leaves a window.
  public override func didMoveToWindow() {
    super.didMoveToWindow()
    guard !detached else { return }
    updateGeometry()
  }
  private func updateGeometry() {
    guard !detached else { return }
    guard bounds.width > 16, bounds.height > 16 else { return }
    updateMetrics()
    accessibilityDirty = true
    if let layer = layer as? CAMetalLayer {
      layer.contentsScale = scale
      layer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
    }
    guard let (columns, rows) = gridSize else { return }
    rendering?.prewarm(cellWidth: cellWidth, cellHeight: cellHeight, fontSize: configuration.fontSize * scale,
                       family: configuration.fontFamily)
    session.resize(cols: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
    redraw()
  }
  func redraw() {
    guard !detached else { return }
    guard let snapshot, let surface, window != nil, window?.isHidden == false, !isHidden,
          (window?.windowScene?.activationState ?? .foregroundActive) == .foregroundActive else { scheduleBlink(nil); return }
    let blink = TerminalBlinkPresentation(now: CACurrentMediaTime(), cursorShape: snapshot.cursor.shape,
      cursor: snapshot.cursor.visible && snapshot.following_tail && isFirstResponder, text: snapshot.hasBlinkingText)
    scheduleBlink(blink.nextDeadline)
    rendering?.request(surface, latest: RenderRequest(
      snapshot: snapshot, width: Int(bounds.width * scale), height: Int(bounds.height * scale),
      inset: insetPixels, cellWidth: cellWidth, cellHeight: cellHeight, fontSize: configuration.fontSize * scale,
      focused: isFirstResponder, linkUnderline: [], colors: configuration.session.colors,
      fontFamily: configuration.fontFamily, ligatures: configuration.ligatures,
      backingScale: max(1, Int(scale.rounded())), cursorVisible: blink.cursorVisible,
      textVisible: blink.textVisible, preedit: preeditPresentation))
  }
  private func scheduleBlink(_ deadline: TimeInterval?) {
    blinkWake.schedule(deadline, now: CACurrentMediaTime()) { [weak self] in self?.redraw() }
  }

  // MARK: Touch

  @objc private func tapped(_ gesture: UITapGestureRecognizer) {
    _ = becomeFirstResponder()
    if let index = gridIndex(at: gesture.location(in: self)),
       let activation = snapshot.flatMap({ VisibleLinkProjection(snapshot: $0).occurrence(atGrid: index)?.activation }) {
      activateLink(activation)
    }
  }
  @objc private func panned(_ gesture: UIPanGestureRecognizer) {
    guard !selecting else { gesture.setTranslation(.zero, in: self); return }
    let lineHeight = CGFloat(cellHeight) / scale
    scrollRemainder += gesture.translation(in: self).y
    gesture.setTranslation(.zero, in: self)
    let lines = Int(scrollRemainder / lineHeight)
    guard lines != 0 else { return }
    scrollRemainder -= CGFloat(lines) * lineHeight
    // A finger moving down shows older output.
    session.scroll(lines)
  }

  // MARK: Keyboard

  /// Returns `true` so tapping the terminal brings up the software or hardware keyboard.
  public override var canBecomeFirstResponder: Bool { true }
  /// Redraws the focused cursor when the view becomes first responder.
  public override func becomeFirstResponder() -> Bool {
    let accepted = super.becomeFirstResponder()
    redraw()
    return accepted
  }
  /// Cancels active IME composition and releases tracked hardware keys on focus loss.
  public override func resignFirstResponder() -> Bool {
    let accepted = super.resignFirstResponder()
    if accepted {
      suspendInput()
    }
    redraw()
    return accepted
  }
  @objc private func suspendInput() {
    cancelComposition()
    for event in heldKeys.values { _ = session.input(event.released) }
    heldKeys.removeAll()
    scheduleBlink(nil)
  }
  @objc private func resumeDrawing() { redraw() }
  /// Always reports text presence so Backspace reaches the terminal even on an empty composition buffer.
  public var hasText: Bool { true }
  /// Sends committed text or a hardware-key-backed character to the terminal session.
  public func insertText(_ text: String) {
    let wasComposing = !composition.text.isEmpty
    cancelComposition()
    if let key = interpretingKey, !wasComposing {
      let event = TouchHardwareInput.mapped(key, text: text, event: heldKeys[key.keyCode] == nil ? 0 : 1)
      if session.input(event) { heldKeys[key.keyCode] = event }
    } else if text == "\n" { session.send(.enter) } else { session.send(text: text) }
  }
  /// Deletes backward within active IME composition or sends Backspace to the terminal.
  public func deleteBackward() {
    if !composition.text.isEmpty { changeComposition { composition.deleteBackward() } }
    else { session.send(.backspace) }
  }
  /// Disables autocorrection for terminal input.
  public var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
  /// Disables autocapitalization for terminal input.
  public var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
  /// Disables smart quotes for terminal input.
  public var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }
  /// Disables smart dashes for terminal input.
  public var smartDashesType: UITextSmartDashesType { get { .no } set {} }
  /// Disables spell checking for terminal input.
  public var spellCheckingType: UITextSpellCheckingType { get { .no } set {} }
  /// Uses the default system keyboard layout.
  public var keyboardType: UIKeyboardType { get { .default } set {} }

  /// A hardware keyboard's keys that type no text, and Control or Option
  /// with a letter, go to the program encoded; everything else arrives as
  /// text through `insertText`.
  public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    for press in presses {
      guard let key = press.key else { super.pressesBegan([press], with: event); continue }
      if composition.text.isEmpty, TouchHardwareInput.handles(key, optionSendsEscape: configuration.optionSendsEscape) {
        let mapped = TouchHardwareInput.mapped(key, event: heldKeys[key.keyCode] == nil ? 0 : 1)
        if session.input(mapped) { heldKeys[key.keyCode] = mapped }
      } else {
        interpretingKey = key
        super.pressesBegan([press], with: event)
        interpretingKey = nil
      }
    }
  }
  /// Reports hardware key releases for tracked keys.
  public override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    for press in presses {
      if let key = press.key, let held = heldKeys.removeValue(forKey: key.keyCode) {
        let release = TouchHardwareInput.mapped(key, text: "", event: 2)
        _ = session.input(TerminalKeyEvent(text: "", logical: held.logical, shifted: held.shifted,
          baseLayout: held.baseLayout, legacyText: held.legacyText, key: held.key,
          modifiers: release.modifiers, event: 2))
      } else { super.pressesEnded([press], with: event) }
    }
  }
  /// Releases tracked hardware keys when press handling is cancelled by the system.
  public override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { pressesEnded(presses, with: event) }

  /// VoiceOver elements projecting non-empty viewport rows and actionable links.
  public override var accessibilityElements: [Any]? {
    get {
      if accessibilityDirty || cachedAccessibilityElements == nil {
        cachedAccessibilityElements = buildAccessibilityElements()
        accessibilityDirty = false
      }
      return cachedAccessibilityElements
    }
    set {
      cachedAccessibilityElements = newValue as? [UIAccessibilityElement]
      accessibilityDirty = false
    }
  }
}
#endif
