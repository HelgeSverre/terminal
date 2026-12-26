/// A key a host sends to the terminal without an AppKit event: from its own
/// controls, a script or a test. The terminal turns it into the bytes the
/// program expects in its current modes (application cursor keys, the Kitty
/// keyboard protocol and so on).
public enum TerminalKey: Hashable, Sendable {
  /// Up arrow key.
  case up
  /// Down arrow key.
  case down
  /// Right arrow key.
  case right
  /// Left arrow key.
  case left
  /// Home key.
  case home
  /// End key.
  case end
  /// Page Up key.
  case pageUp
  /// Page Down key.
  case pageDown
  /// Insert key.
  case insert
  /// Forward Delete key.
  case forwardDelete
  /// Backspace (Delete backward) key.
  case backspace
  /// Horizontal Tab key.
  case tab
  /// Return / Enter key.
  case enter
  /// Escape key.
  case escape
  /// Function keys F1 through F12.
  case function(Int)
  /// A key that types a character, for use with modifiers: `.character("c")`
  /// with `.control` is Control-C. The character is the key's unshifted one.
  case character(Character)

  /// The emulator's number for the key.
  package var code: UInt32? {
    switch self {
    case .up: return 10
    case .down: return 11
    case .right: return 12
    case .left: return 13
    case .home: return 14
    case .end: return 15
    case .pageUp: return 16
    case .pageDown: return 17
    case .insert: return 18
    case .forwardDelete: return 19
    case .backspace: return 20
    case .tab: return 21
    case .enter: return 22
    case .escape: return 23
    case .function(let number): return (1...12).contains(number) ? UInt32(99 + number) : nil
    case .character: return 200
    }
  }
  package var character: String {
    if case .character(let value) = self { return String(value) }
    return ""
  }
}

/// The modifiers held with a `TerminalKey`.
public struct TerminalKeyModifiers: OptionSet, Hashable, Sendable {
  /// Bitmask representation of the active modifier keys.
  public let rawValue: UInt32
  /// Creates a modifier set from its raw bitmask.
  public init(rawValue: UInt32) { self.rawValue = rawValue }
  /// The Shift modifier key.
  public static let shift = TerminalKeyModifiers(rawValue: 1)
  /// The Option (Alt) modifier key.
  public static let option = TerminalKeyModifiers(rawValue: 2)
  /// The Control modifier key.
  public static let control = TerminalKeyModifiers(rawValue: 4)
  /// The Command (Super) modifier key.
  public static let command = TerminalKeyModifiers(rawValue: 8)
}
