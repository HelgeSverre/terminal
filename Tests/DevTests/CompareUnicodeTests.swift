import Foundation
import Testing
@testable import dev

@Suite struct CompareUnicodeTests {
  @Test("unicode: a report scores each category and the languages' geometric mean") func scoresCategoriesAndLanguages() throws {
    // Parsed as the tool parses ucs-detect's saved report.
    let json = """
      {"seconds_elapsed": 1.5,
       "terminal_results": {"software_name": "HelgeTerminal", "software_version": "0.7.2"},
       "test_results": {
         "unicode_wide_results": {"18.0.0": {"n_total": 4, "n_errors": 1, "pct_success": 75.0}},
         "sri_results": {"18.0.0": {"n_total": 26, "n_errors": 26, "pct_success": 0.0}},
         "narrow_results": {"18.0.0": {"n_total": 0, "n_errors": 0, "pct_success": 0.0}},
         "language_results": {
           "Bengali": {"n_total": 4, "n_errors": 0, "pct_success": 100.0},
           "Tamil": {"n_total": 4, "n_errors": 3, "pct_success": 25.0}}}}
      """
    let report = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    let scores = CompareUnicode.score(report)
    func category(_ key: String) -> [String: Any]? { scores[key] as? [String: Any] }
    func percent(_ key: String) -> Double? { ReportValue.number(category(key)?["percent"]) }
    #expect(percent("unicode_wide_results") == 75, "3 of 4 placed as expected")
    #expect(category("unicode_wide_results")?["passed"] as? Int == 3, "passed is counted")
    #expect(percent("sri_results") == 0, "none placed as expected")
    #expect(category("narrow_results") == nil, "a category with nothing tested has no score")
    #expect(category("emoji_zwj_results") == nil, "a category not run has no score")
    #expect(abs((percent("language_results") ?? 0) - 50) < 1e-9, "the geometric mean of 100 % and 25 % is 50 %")
    #expect(scores["software"] as? String == "HelgeTerminal" && ReportValue.number(scores["seconds_elapsed"]) == 1.5,
            "the detected terminal and the time are kept")
  }
}
