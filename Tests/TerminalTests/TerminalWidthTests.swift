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

  /// A spacing vowel sign that Unicode also lists as Grapheme_Extend takes a
  /// cell beside its consonant, and a Khmer subscript consonant keeps its
  /// cell, as wcwidth gives them. A virama that forms a conjunct takes none.
  @Test static func spacingVowelSignsAndKhmerSubscriptsTakeACell() throws {
    let pairs: [(UInt32, UInt32, String)] = [
      (0x0995, 0x09BE, "Bengali AA"), (0x0B95, 0x0BBE, "Tamil AA"), (0x0C95, 0x0CC0, "Kannada II"),
      (0x0C95, 0x0CC2, "Kannada UU"), (0x0C95, 0x0CC7, "Kannada EE"), (0x0C95, 0x0CC8, "Kannada AI"),
      (0x0C95, 0x0CCA, "Kannada O"), (0x0C95, 0x0CCB, "Kannada OO"), (0x0D15, 0x0D3E, "Malayalam AA"),
      (0x0D9A, 0x0DCF, "Sinhala AELA-PILLA"), (0x11315, 0x1133E, "Grantha AA"),
    ]
    for (consonant, sign, label) in pairs {
      var text = ""
      text.unicodeScalars.append(contentsOf: [Unicode.Scalar(consonant)!, Unicode.Scalar(sign)!])
      #expect(TerminalWidth.width(of: text) == 2, "\(label)")
    }
    #expect(TerminalWidth.width(of: "\u{1780}\u{17D2}\u{1781}") == 2, "Khmer KA, COENG, KHA")
    #expect(TerminalWidth.width(of: "\u{179F}\u{17D2}\u{178F}") == 2, "Khmer SA, COENG, TA")
    #expect(TerminalWidth.width(of: "\u{1B13}\u{1B44}") == 1, "Balinese KA, ADEG ADEG (a virama)")
    for (text, columns) in [("\u{0995}\u{09BE}x", 3), ("\u{1780}\u{17D2}\u{1781}x", 3)] {
      let terminal = try #require(HeadlessTerminal(columns: 20, rows: 2))
      terminal.feed(text)
      #expect(try #require(terminal.screen()).cursorColumn == columns, "\(text.debugDescription)")
    }
  }

  /// wcwidth's answers where terminals disagree: SOFT HYPHEN and two Khmer
  /// signs take one cell, and VS15 narrows a wide emoji to one.
  @Test static func softHyphenKhmerSignsAndWideTextPresentation() throws {
    #expect(TerminalWidth.width(of: "\u{AD}") == 1, "SOFT HYPHEN")
    #expect(TerminalWidth.width(of: "\u{17A4}") == 1, "KHMER INDEPENDENT VOWEL QAA")
    #expect(TerminalWidth.width(of: "\u{17D8}") == 1, "KHMER SIGN BEYYAL")
    for value: UInt32 in [0x3030, 0x303D, 0x3297, 0x3299, 0x1F202, 0x1F21A, 0x1F22F, 0x1F237] {
      let base = String(Unicode.Scalar(value)!)
      #expect(TerminalWidth.width(of: base) == 2 && TerminalWidth.width(of: base + "\u{FE0F}") == 2)
      #expect(TerminalWidth.width(of: base + "\u{FE0E}") == 1, "U+\(String(value, radix: 16)) VS15")
    }
    let hyphen = try #require(HeadlessTerminal(columns: 20, rows: 2))
    hyphen.feed("co\u{AD}op")
    let line = try #require(hyphen.screen())
    #expect(line.cursorColumn == 5 && line.cells[0][2].text == "\u{AD}" && line.cells[0][3].text == "o")
  }

  /// A wide character narrowed by VS15 gives its second cell back, also at
  /// the right margin, and one that wrapped stays on its new row (§7.2).
  @Test static func textPresentationNarrowsAWideCharacterInPlace() throws {
    for split in [false, true] {
      func feed(_ terminal: HeadlessTerminal, _ text: String) {
        if split { for scalar in text.unicodeScalars { terminal.feed(String(scalar)) } } else { terminal.feed(text) }
      }
      let margin = try #require(HeadlessTerminal(columns: 10, rows: 3))
      feed(margin, "aaaaaaaa\u{3297}\u{FE0E}x")
      var screen = try #require(margin.screen())
      #expect(screen.cells[0][8].text == "\u{3297}\u{FE0E}" && screen.cells[0][9].text == "x", "split: \(split)")
      #expect(screen.cursorRow == 0)
      let wrapped = try #require(HeadlessTerminal(columns: 10, rows: 3))
      feed(wrapped, "aaaaaaaaa\u{3297}\u{FE0E}x")
      screen = try #require(wrapped.screen())
      #expect(screen.cells[1][0].text == "\u{3297}\u{FE0E}" && screen.cells[1][1].text == "x", "split: \(split)")
    }
  }
}
