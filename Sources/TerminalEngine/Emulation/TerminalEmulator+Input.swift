#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

extension TerminalEmulator {
  package func input(_ text: String, key: UInt32, modifiers: UInt32, event: UInt32,
             metadata: TerminalInputEncoder.KeyMetadata? = nil) -> Data? {
    let modes = TerminalInputEncoder.Modes(
      applicationCursor: applicationCursor, applicationKeypad: applicationKeypad, newline: newlineMode,
      bracketedPaste: bracketedPaste, focusReporting: focusReporting, kittyFlags: screen.keyboardFlags,
      modifyOtherKeys: modifyOtherKeys)
    // The C ABI's key=0 path represents committed text, not a physical key.
    // It must retain every scalar (automation, IME commits, and multi-scalar
    // insertText: calls), so it is passed through as its UTF-8 bytes.
    if key == 0 { return Data(text.utf8) }
    if key == 1 { return TerminalInputEncoder.paste(text, modes: modes) }
    if key == 2 { return TerminalInputEncoder.focus(event == 1, modes: modes) }
    let modifier = TerminalInputEncoder.Modifiers(
      shift: modifiers & 1 != 0, option: modifiers & 2 != 0,
      control: modifiers & 4 != 0, command: modifiers & 8 != 0,
      capsLock: modifiers & 64 != 0, numLock: modifiers & 128 != 0)
    let phase: TerminalInputEncoder.Event = event == 1 ? .repeatKey : event == 2 ? .release : .press
    guard let semantic = inputKey(key, text: text) else { return Data() }
    return TerminalInputEncoder.key(semantic, modifiers: modifier, event: phase, modes: modes, metadata: metadata)
  }
  private func inputKey(_ code: UInt32, text: String) -> TerminalInputEncoder.Key? {
    let navigation: [UInt32: TerminalInputEncoder.Key] = [
      10: .up, 11: .down, 12: .right, 13: .left, 14: .home, 15: .end,
      16: .pageUp, 17: .pageDown, 18: .insert, 19: .delete, 20: .backspace,
      21: .tab, 22: .enter, 23: .escape]
    if let value = navigation[code] { return value }
    if (100...111).contains(code) { return .function(Int(code - 99)) }
    if (300...317).contains(code), let keypad = TerminalInputEncoder.KeypadKey(rawValue: Int(code - 300)) {
      return .keypad(keypad, nativeText: text.unicodeScalars.first.map(Character.init))
    }
    if (400...411).contains(code) { return .modifier(57441 + code - 400) }
    if code == 412 { return .modifier(57358) }
    if code >= 50_000 { return .modifier(code) }
    if code == 0 || code == 200 { return text.unicodeScalars.first.map { .character(Character($0)) } }
    return nil
  }
}
