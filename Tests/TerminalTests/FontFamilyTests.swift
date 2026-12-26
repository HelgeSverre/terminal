import AppKit
import CoreText
import Testing
import let TerminalFonts.bundle
import let TerminalFonts.bundledFamilies
import func TerminalFonts.installedFamilies
import func TerminalFonts.register
@testable import TerminalHost
@testable import TerminalUI

/// A host names an installed font family for a view.
@Suite(.serialized) @MainActor struct FontFamilyTests {
  init() { register() }

  private func family(_ font: CTFont) -> String { CTFontCopyFamilyName(font) as String }

  @Test func anInstalledFamilyIsUsedWithItsFaces() {
    #expect(family(TerminalFont.core(size: 14)) == TerminalFont.family)
    let regular = TerminalFont.core(size: 14, family: "Menlo")
    #expect(family(regular) == "Menlo")
    let bold = TerminalFont.core(size: 14, bold: true, family: "Menlo")
    #expect(CTFontGetSymbolicTraits(bold).contains(.traitBold))
    let italic = TerminalFont.core(size: 14, italic: true, family: "menlo")
    #expect(CTFontGetSymbolicTraits(italic).contains(.traitItalic), "the name is matched without regard to case")
    #expect(family(TerminalFont.core(size: 14, family: "No Such Family 4f1c")) == TerminalFont.family)
  }

  @Test func theFamilyDrawsTheGlyphsAndKeepsTheIcons() {
    let font = TerminalFont.core(size: 28, family: "Menlo")
    #expect(TerminalFont.rasterize("A", font: font, width: 20, height: 40).fonts == ["Menlo-Regular"])
    // A Nerd Font icon Menlo does not have comes from the bundled symbols.
    let icon = TerminalFont.rasterize("\u{e0b0}", font: font, width: 20, height: 40)
    #expect(!icon.missing)
    #expect(icon.fonts.allSatisfy { !$0.hasPrefix("Menlo") }, "\(icon.fonts)")
  }

  /// A printed SOFT HYPHEN has a cell, and its cell shows a hyphen.
  @Test func aSoftHyphenIsDrawnAsAHyphen() {
    let font = TerminalFont.core(size: 28)
    let drawn = TerminalFont.rasterize("\u{AD}", font: font, width: 17, height: 40)
    #expect(drawn.pixels == TerminalFont.rasterize("-", font: font, width: 17, height: 40).pixels)
    #expect(drawn.pixels.contains { $0 != 0 })
  }

  /// The fonts that come with the package resolve by name without being
  /// installed, each with a bold face.
  @Test func theBundledFamiliesAreThere() {
    let expected = ["Obel Mono", "JetBrains Mono", "Fira Code", "Hack", "IBM Plex Mono"]
    #expect(bundledFamilies == expected)
    #expect(TerminalUI.TerminalFonts.bundledFamilies == expected)
    let fonts = bundle.resourceURL!.appendingPathComponent("Fonts")
    for entry in TerminalFont.featured {
      for file in entry.files {
        let url = fonts.appendingPathComponent(entry.directory).appendingPathComponent(file)
        #expect(FileManager.default.fileExists(atPath: url.path), "\(file)")
      }
      #expect(family(TerminalFont.core(size: 14, family: entry.family)) == entry.family)
      let bold = TerminalFont.core(size: 14, bold: true, family: entry.family)
      #expect(family(bold) == entry.family && CTFontGetSymbolicTraits(bold).contains(.traitBold), "\(entry.family)")
      #expect((TerminalFont.core(size: 14, family: entry.family) as NSFont).isFixedPitch, "\(entry.family)")
    }
    // Fira Code has no italic; its italic text is upright, in the family.
    #expect(family(TerminalFont.core(size: 14, italic: true, family: "Fira Code")) == "Fira Code")
  }

  @Test func theInstalledFamiliesAreFixedPitchAndNotTheBundledOnes() {
    let installed = TerminalFonts.installedFamilies()
    #expect(installed.contains("Menlo") && installed.contains("Monaco"))
    #expect(!installed.contains("Helvetica"))
    #expect(Set(installed).isDisjoint(with: TerminalFonts.bundledFamilies))
    #expect(installed == installed.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
  }

  @Test func onlyPunctuationJoinsLigatures() {
    for text in ["-", ">", "=", "!", "|", ":", ".", "/", "*", "&", "~", "\\"] {
      #expect(TerminalFont.joinsLigatures(text), "\(text)")
    }
    for text in ["f", "i", "0", " ", "", "->", "é", "猫", "(", "{", "\"", ","] {
      #expect(!TerminalFont.joinsLigatures(text), "\(text)")
    }
  }

  /// A run shaped as one line lets a font with ligatures substitute its
  /// glyphs; the same characters shaped one by one stay as they are.
  @Test func aRunIsShapedAsOneLine() throws {
    let name = "JetBrains Mono"
    let font = TerminalFont.core(size: 28, family: name)
    // The font is not part of macOS; without it there is nothing to shape.
    guard (CTFontCopyFamilyName(font) as String) == name else { return }
    func glyphs(_ text: String) -> [CGGlyph] {
      TerminalFont.rasterize(text, font: font, width: 17 * text.count, height: 40, ligatures: true).glyphIDs
    }
    #expect(glyphs("->") != glyphs("-") + glyphs(">"), "the arrow has glyphs of its own")
    #expect(glyphs("!=") != glyphs("!") + glyphs("="))
    #expect(glyphs("-(") == glyphs("-") + glyphs("("), "no ligature, no change")
    let arrow = TerminalFont.rasterize("->", font: font, width: 34, height: 40, ligatures: true)
    #expect(!arrow.missing && !arrow.clipped)
  }

  @Test func aViewMeasuresItsGridInTheChosenFamily() {
    func size(_ family: String?) -> NSSize {
      let session = TerminalSession(transport: RecordingTransport())
      defer { session.close() }
      let view = TerminalCanvasView(
        frame: .zero, session: session, rendering: nil, clipboard: nil,
        configuration: TerminalViewConfiguration(fontSize: 20, fontFamily: family))
      return view.contentSize(columns: 100, rows: 10)
    }
    #expect(size("Menlo") != size(nil), "Menlo's line is not as tall as Obel Mono's")
    #expect(size("No Such Family 4f1c") == size(nil))
  }
}
