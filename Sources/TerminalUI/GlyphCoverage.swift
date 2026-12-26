import CoreText
import Foundation

/// Whether a view's fonts draw a code point: the configured family with the
/// bundled symbols, then the fallback CoreText picks for it, as the renderer
/// does. A program asks this with OSC 7771 or APC 25a1 to avoid tofu. Answers
/// are looked up in the fonts' character maps and cached, never rasterized.
/// Unchecked Sendable: mutable `known` cache is guarded exclusively by `lock`.
final class GlyphCoverage: @unchecked Sendable {
  let family: String?
  private let font: CTFont
  private let lock = NSLock()
  private var known: [UInt32: Bool] = [:]
  private static let maximumKnown = 65_536

  init(family: String?) {
    self.family = family
    // A character map is the same at every size, so one size answers for all.
    font = TerminalFont.core(size: 14, family: family)
  }

  func covers(_ value: UInt32) -> Bool {
    lock.lock()
    if let known = known[value] { lock.unlock(); return known }
    lock.unlock()
    let answer = Self.covers(value, in: font)
    lock.lock()
    if known.count < Self.maximumKnown { known[value] = answer }
    lock.unlock()
    return answer
  }

  static func covers(_ value: UInt32, in font: CTFont) -> Bool {
    // Controls and noncharacters have no glyph to draw.
    guard let scalar = Unicode.Scalar(value), value >= 0x20, !(0x7f...0x9f).contains(value) else { return false }
    let text = String(scalar)
    var units = Array(text.utf16)
    var glyphs = [CGGlyph](repeating: 0, count: units.count)
    if CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count) { return true }
    let fallback = CTFontCreateForString(font, text as CFString, CFRange(location: 0, length: units.count))
    // LastResort draws a placeholder box for every code point: that is tofu.
    guard CTFontCopyPostScriptName(fallback) as String != "LastResort" else { return false }
    return CTFontGetGlyphsForCharacters(fallback, &units, &glyphs, units.count)
  }
}
