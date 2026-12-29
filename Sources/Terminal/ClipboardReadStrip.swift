import AppKit
import TerminalUI

/// A non-blocking per-pane overlay for OSC 5522 clipboard read requests.
/// Docked over the top of the requesting pane so sibling panes stay interactive
/// and the terminal grid never resizes or loses keyboard focus.
@MainActor final class TerminalClipboardReadStrip: NSView {
  static let height: CGFloat = 30
  private let icon = NSImageView()
  private let label = NSTextField(labelWithString: "")
  private let denyButton = NSButton(title: "Deny", target: nil, action: nil)
  private let allowOnceButton = NSButton(title: "Allow Once", target: nil, action: nil)
  private let alwaysAllowButton = NSButton(title: "Always Allow", target: nil, action: nil)
  private var activeToken: UUID?
  private var activeTypes: [String] = []
  private var activeWaitingCount = 0
  private var answerHandler: ((ClipboardReadAnswer) -> Void)?

  var isOffered: Bool { answerHandler != nil && !isHidden }
  var offeredText: String { label.stringValue }
  var offeredToolTip: String? { label.toolTip }
  var onVisibilityChange: (() -> Void)?

  override init(frame: NSRect) {
    super.init(frame: frame)
    isHidden = true
    icon.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
    icon.contentTintColor = .secondaryLabelColor
    icon.setContentHuggingPriority(.required, for: .horizontal)
    icon.setContentCompressionResistancePriority(.required, for: .horizontal)

    label.font = NSFont.systemFont(ofSize: 11)
    label.lineBreakMode = .byTruncatingTail
    label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    for button in [denyButton, allowOnceButton, alwaysAllowButton] {
      button.bezelStyle = .rounded
      button.controlSize = .small
      button.font = NSFont.systemFont(ofSize: 11)
      button.setContentHuggingPriority(.required, for: .horizontal)
      button.setContentCompressionResistancePriority(.required, for: .horizontal)
      button.target = self
    }
    denyButton.action = #selector(denyClicked(_:))
    denyButton.toolTip = "Refuse and silence further clipboard read requests for this pane."
    denyButton.setAccessibilityIdentifier("no.helgesverre.terminal.clipboard-read.deny")

    allowOnceButton.action = #selector(allowOnceClicked(_:))
    allowOnceButton.toolTip = "Allow this single clipboard read request."
    allowOnceButton.setAccessibilityIdentifier("no.helgesverre.terminal.clipboard-read.allow-once")

    alwaysAllowButton.action = #selector(alwaysAllowClicked(_:))
    alwaysAllowButton.toolTip = "Allow programs to read the clipboard without asking (changeable in Settings → General)."
    alwaysAllowButton.setAccessibilityIdentifier("no.helgesverre.terminal.clipboard-read.always-allow")

    let stack = NSStackView(views: [icon, label, denyButton, allowOnceButton, alwaysAllowButton])
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing = 6
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
      stack.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])

    setAccessibilityElement(false)
    setAccessibilityRole(.group)
    setAccessibilityLabel("Clipboard read request")
    setAccessibilityIdentifier("no.helgesverre.terminal.clipboard-read")
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }
  override var isFlipped: Bool { true }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.windowBackgroundColor.setFill()
    bounds.fill()
    NSColor.separatorColor.setFill()
    NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
  }

  @discardableResult
  func present(
    types: [String], waitingCount: Int,
    answer: @escaping (ClipboardReadAnswer) -> Void
  ) -> UUID {
    let token = UUID()
    let wasHidden = isHidden
    activeToken = token
    activeTypes = types
    activeWaitingCount = max(0, waitingCount)
    answerHandler = answer
    updateCopy()
    isHidden = false
    needsDisplay = true
    if wasHidden { onVisibilityChange?() }
    return token
  }

  func updateWaiting(_ waitingCount: Int, token: UUID) {
    guard activeToken == token, isOffered else { return }
    let clamped = max(0, waitingCount)
    guard clamped != activeWaitingCount else { return }
    activeWaitingCount = clamped
    updateCopy()
  }

  func dismiss(token: UUID? = nil) {
    if let token, activeToken != token { return }
    let wasVisible = !isHidden
    activeToken = nil
    activeTypes = []
    activeWaitingCount = 0
    answerHandler = nil
    label.stringValue = ""
    label.toolTip = nil
    toolTip = nil
    isHidden = true
    if wasVisible { onVisibilityChange?() }
  }

  func choose(_ answer: ClipboardReadAnswer) {
    guard let handler = answerHandler else { return }
    dismiss()
    handler(answer)
  }

  private func updateCopy() {
    let typeList = activeTypes.joined(separator: ", ")
    let waitingSuffix = activeWaitingCount > 0 ? " · +\(activeWaitingCount) waiting" : ""
    label.stringValue = "Read clipboard? \(typeList)\(waitingSuffix)"
    var tipLines = [
      "A program in this pane asks to read the clipboard (\(typeList)). It will see what you copied.",
      "Deny refuses this request and silences further clipboard reads in this pane.",
    ]
    if activeWaitingCount > 0 {
      tipLines.append("\(activeWaitingCount) more \(activeWaitingCount == 1 ? "request" : "requests") waiting.")
    }
    let tip = tipLines.joined(separator: "\n")
    label.toolTip = tip
    toolTip = tip
  }

  @objc private func denyClicked(_ sender: Any?) { choose(.deny) }
  @objc private func allowOnceClicked(_ sender: Any?) { choose(.allowOnce) }
  @objc private func alwaysAllowClicked(_ sender: Any?) { choose(.alwaysAllow) }
}
