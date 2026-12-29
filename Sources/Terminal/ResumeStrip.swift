import AppKit

/// A restored agent is an offer. Only either button action can invoke its
/// callback; configuring or laying out the strip never sends terminal input.
final class TerminalResumeStrip: NSView {
  static let height: CGFloat = 28
  private let label = NSTextField(labelWithString: "")
  private let resume = NSButton(title: "Resume", target: nil, action: nil)
  private let dismiss = NSButton(title: "Dismiss", target: nil, action: nil)
  private var action: (() -> Bool)?
  var isOffered: Bool { action != nil && !isHidden }
  var offeredText: String { label.stringValue }
  var offeredToolTip: String? { label.toolTip }
  var onDismiss: (() -> Void)?

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    isHidden = true
    label.font = NSFont.systemFont(ofSize: 11)
    label.lineBreakMode = .byTruncatingTail
    label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    for button in [resume, dismiss] {
      button.bezelStyle = .rounded
      button.controlSize = .small
      button.font = NSFont.systemFont(ofSize: 11)
      button.target = self
    }
    resume.action = #selector(resumeClicked(_:))
    dismiss.action = #selector(dismissClicked(_:))
    let stack = NSStackView(views: [label, resume, dismiss])
    stack.orientation = .horizontal
    stack.spacing = 6
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
      stack.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
    setAccessibilityRole(.group)
    setAccessibilityLabel("Recovered program")
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }
  func offer(label name: String, exact: Bool, command: String = "", action: @escaping () -> Bool) {
    let guess = exact ? "" : " · resumes latest session"
    label.stringValue = "Was running \(name)\(guess)"
    let tip = Self.tooltipText(exact: exact, command: command) ?? label.stringValue
    label.toolTip = tip
    resume.toolTip = tip
    toolTip = tip
    resume.setAccessibilityLabel(exact ? "Resume \(name)" : "Resume latest \(name) session")
    self.action = action
    isHidden = false
  }
  private static func tooltipText(exact: Bool, command: String) -> String? {
    var lines: [String] = []
    if !command.isEmpty {
      lines.append("Resume runs: \(command)")
    }
    if !exact {
      lines.append("Exact session ID was not recorded, so Resume opens the most recent session.")
    }
    return lines.isEmpty ? nil : lines.joined(separator: "\n")
  }
  @discardableResult func resumeIfOffered() -> Bool {
    guard isOffered, let action, action() else { return false }
    clear()
    return true
  }
  private func clear() {
    action = nil
    label.toolTip = nil
    resume.toolTip = nil
    toolTip = nil
    isHidden = true
    onDismiss?()
  }
  @objc private func resumeClicked(_ sender: Any?) { resumeIfOffered() }
  @objc private func dismissClicked(_ sender: Any?) { clear() }
}
