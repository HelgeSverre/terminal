import Foundation
import Testing
@testable import dev

@Suite struct UnicodeWidthTablesTests {
  @Test func theCheckedInTablesAreWhatTheGeneratorMakes() throws {
    let checkedIn = try String(contentsOfFile: Repository.path(UnicodeWidthTables.tables), encoding: .utf8)
    #expect(try UnicodeWidthTables.generate(root: URL(fileURLWithPath: Repository.root)).source == checkedIn)
  }

  @Test func spacingMarksAreMcWithoutViramas() throws {
    let generalCategory = """
      # DerivedGeneralCategory
      0903          ; Mc #       DEVANAGARI SIGN VISARGA
      093E..0940    ; Mc #   [3] DEVANAGARI VOWEL SIGN AA..DEVANAGARI VOWEL SIGN II
      0941          ; Mn #       DEVANAGARI VOWEL SIGN U
      094E..094F    ; Mc #   [2] DEVANAGARI VOWEL SIGN PRISHTHAMATRA E..DEVANAGARI VOWEL SIGN AW
      11000         ; Mc #       BRAHMI SIGN CANDRABINDU
      """
    let indicSyllabicCategory = """
      094D          ; Virama #  Mn  DEVANAGARI SIGN VIRAMA
      094F          ; Virama #  Mc  (a virama for the test)
      """
    #expect(try UnicodeWidthTables.spacingMarks(generalCategory: generalCategory, indicSyllabicCategory: indicSyllabicCategory)
      == "903;903\n93e;940\n94e;94e\n11000;11000\n")
  }
}
