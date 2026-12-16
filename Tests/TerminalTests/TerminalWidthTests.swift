import Foundation
import Testing
@testable import TerminalApp
@testable import TerminalEngine
@testable import TerminalHost
@testable import TerminalUI

/// Source-exact regressions for unicode-width 0.2.3's non-CJK string mode,
/// with the exceptions `TerminalWidth` lists.
@Suite enum TerminalWidthTests {
  @Test static func sourceExactSequences() {
    let examples: [(String, Int, String)] = [
      ("", 0, "empty"), ("A", 1, "ASCII"), ("界", 2, "East Asian wide"),
      ("e\u{301}", 1, "combining mark"), ("\r\n", 1, "CRLF"), ("\n\r", 2, "reverse CRLF"),
      ("©", 1, "copyright text default"), ("©\u{FE0E}", 1, "copyright text selector"), ("©\u{FE0F}", 2, "copyright emoji selector"),
      ("™", 1, "trade-mark text default"), ("™\u{FE0E}", 1, "trade-mark text selector"), ("™\u{FE0F}", 2, "trade-mark emoji selector"),
      ("ℹ", 1, "information text default"), ("ℹ\u{FE0E}", 1, "information text selector"), ("ℹ\u{FE0F}", 2, "information emoji selector"),
      ("“\u{FE01}", 2, "VS2 quotation sequence"), ("🇳", 2, "single regional indicator"), ("🇳🇴", 2, "regional-indicator flag"), ("🇳🇴🇯", 4, "odd regional indicator"), ("🇳🇴🇯🇵", 4, "two regional-indicator flags"),
      ("🇳\u{200D}👍", 4, "regional indicator before an emoji ZWJ"), ("🇳🇴\u{200D}👍", 2, "flag ZWJ sequence"),
      ("🇳🇴🇯\u{200D}👍", 6, "flag, then a regional indicator before an emoji ZWJ"),
      ("#\u{FE0F}\u{20E3}", 2, "keycap"), ("👍🏽", 2, "emoji modifier"), ("👩\u{200D}💻", 2, "emoji ZWJ"),
      ("لا", 1, "Arabic Lam-Alef"), ("\u{2D31}\u{200D}\u{2D31}", 1, "Tifinagh ZWJ ligature"),
    ]
    for (text, expected, label) in examples {
      #expect(TerminalWidth.width(of: text) == expected, "\(label): expected \(expected), got \(TerminalWidth.width(of: text))")
    }
    for value in UInt32(0)...0x10FFFF {
      guard let scalar = Unicode.Scalar(value) else { continue }
      #expect(TerminalWidth.width(of: scalar) == TerminalWidth.width(of: String(scalar)),
              "singleton width mismatch at U+\(String(value, radix: 16))")
    }
  }

  /// wcwidth's placement, which ucs-detect measures: a regional indicator
  /// without a partner and an emoji modifier without a base take two cells.
  @Test static func standaloneRegionalIndicatorsAndModifiersTakeTwoCells() throws {
    let cases: [(String, Int)] = [
      ("🇳", 2), ("🇳🇴", 2), ("🇳🇴🇯", 4), ("🇳🇴🇯🇵", 4),
      ("\u{1F3FB}", 2), (" \u{1F3FB}", 3), ("A\u{1F3FB}", 3), ("🍕\u{1F3FB}", 4),
      ("👍\u{1F3FB}", 2), ("👍\u{1F3FB}\u{1F3FB}", 4), ("x👩🏽\u{200D}💻y", 4),
    ]
    for (text, expected) in cases {
      // One write takes the run and UTF-8 paths; a scalar at a time takes
      // the path that extends an open cluster.
      for split in [false, true] {
        let terminal = try #require(HeadlessTerminal(columns: 20, rows: 2))
        terminal.feed("ab")
        if split { for scalar in text.unicodeScalars { terminal.feed(String(scalar)) } } else { terminal.feed(text) }
        #expect(try #require(terminal.screen()).cursorColumn == 2 + expected,
                "\(text.debugDescription), split: \(split)")
      }
    }
    let terminal = try #require(HeadlessTerminal(columns: 20, rows: 2))
    terminal.feed(" \u{1F3FB}!")
    let row = try #require(terminal.screen()).cells[0]
    #expect(row[0].text == " " && row[1].text == "\u{1F3FB}" && row[2].isContinuation && row[3].text == "!")
    #expect(TerminalText.clusters(in: "a\u{1F3FB}") == ["a\u{1F3FB}"], "UAX #29 segmentation is unchanged")
  }

  /// Laid out by code point, a flag is two regional indicators of two cells,
  /// as zsh counts it.
  @Test static func legacyLayoutGivesEachRegionalIndicatorTwoCells() throws {
    let terminal = try #require(HeadlessTerminal(columns: 20, rows: 2))
    terminal.setGraphemeClustering(false)
    terminal.feed("🇳🇴")
    #expect(try #require(terminal.screen()).cursorColumn == 4)
  }
}
