import TerminalHost
import TerminalUI

/// Compile-time check that importing `TerminalHost` re-exports `TerminalEngine`.
private func verifyTerminalEngineReexports() {
  _ = TerminalColorScheme.standard
  _ = TerminalColorScheme.light
  _ = TerminalSearchOptions()
  _ = TerminalKey.enter
  _ = TerminalIdentity.helgeTerminal
  _ = TerminalNotificationRequest()
}
