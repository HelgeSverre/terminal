import Foundation
import TerminalEngine

/// What a host may change about a running session.
public struct TerminalSessionConfiguration: Equatable, Sendable {
  /// Maximum number of scrollback rows retained above the viewport (clamped to `0...50_000`).
  public let historyRows: Int
  /// Maximum accounted scrollback bytes per session (clamped to `0...Int.max`, default 64 MiB).
  public let historyBytes: Int
  /// Whether sending keyboard input jumps the viewport back to live output.
  public let followTailOnInput: Bool
  /// The colors the terminal starts with. The view draws its cursor and
  /// selection from here too.
  public var colors = TerminalColorScheme.standard
  /// The name/version returned by XTVERSION; the host supplies its release version.
  public var identity = TerminalIdentity.helgeTerminal
  /// How wide text is laid out until the program says otherwise with mode
  /// 2027. True: a grapheme cluster, such as an emoji with a skin tone or a
  /// flag, takes the cells of one character. False: every code point with a
  /// width takes its own cells, as a shell that counts code points expects;
  /// such emoji are then drawn in pieces.
  public var graphemeClustering = true
  package let selectionWordProfile: TerminalSelectionWordProfile
  /// Creates a session configuration with optional scrollback, scroll-on-input, color scheme, and identity settings.
  public init(historyRows: Int = 50_000, followTailOnInput: Bool = true,
              colors: TerminalColorScheme = .standard, identity: TerminalIdentity = .helgeTerminal) {
    self.init(historyRows: historyRows, historyBytes: 64 * 1024 * 1024,
              followTailOnInput: followTailOnInput, selectionWordProfile: .standard)
    self.colors = colors
    self.identity = identity
  }
  /// Creates a session configuration with an explicit accounted scrollback byte budget.
  public init(historyRows: Int = 50_000, historyBytes: Int, followTailOnInput: Bool = true,
              colors: TerminalColorScheme = .standard, identity: TerminalIdentity = .helgeTerminal) {
    self.init(historyRows: historyRows, historyBytes: historyBytes,
              followTailOnInput: followTailOnInput, selectionWordProfile: .standard)
    self.colors = colors
    self.identity = identity
  }
  package init(historyRows: Int = 50_000, historyBytes: Int = 64 * 1024 * 1024, followTailOnInput: Bool = true,
               selectionWordProfile: TerminalSelectionWordProfile) {
    self.historyRows = min(50_000, max(0, historyRows))
    self.historyBytes = max(0, historyBytes)
    self.followTailOnInput = followTailOnInput
    self.selectionWordProfile = selectionWordProfile
  }
}
