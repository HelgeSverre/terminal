#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import CoreText

// Owns font files, face selection and the icon cascade. Descriptors resolve
// lazily from the active font bundle so registering `TerminalFonts` works
// before or after initial lookup, falling back to system Menlo when absent.
package enum TerminalFont {
  package static let family = "Obel Mono"
  package static let fallbackFamily = "Menlo"

  private struct FontCache {
    var rootURL: URL?
    var loaded = false
    var resources: [String: CTFontDescriptor] = [:]
    var featuredRegistered = false
    var hasBundledFamilies = false
    var symbolCharacterSet: CFCharacterSet?
    var iconCodepoints: [UInt32]?
  }

  private static let lock = NSLock()
  // Guarded exclusively by `lock`; holds lazy font descriptors, featured-family
  // registration state, and symbol coverage caches.
  nonisolated(unsafe) private static var cache = FontCache()

  private static func currentRoot() -> URL? {
    TerminalResources.activeFontBundle?.resourceURL?
      .appendingPathComponent("Fonts")
      .standardizedFileURL
  }

  private static func withCache<T>(_ body: (inout FontCache) -> T) -> T {
    let root = currentRoot()
    lock.lock()
    defer { lock.unlock() }
    if !cache.loaded || cache.rootURL != root {
      cache = FontCache(rootURL: root, loaded: true)
      if let root {
        var result: [String: CTFontDescriptor] = [:]
        for name in ["Regular", "Bold", "Italic", "BoldItalic", "Symbols"] {
          let path = name == "Symbols"
            ? "nerd-symbols/SymbolsNerdFontMono-Regular.ttf" : "obel-mono/ObelMono-\(name).ttf"
          let url = root.appendingPathComponent(path)
          if let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
            let descriptor = descriptors.first {
            result[name] = descriptor
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
          }
        }
        cache.resources = result
        cache.hasBundledFamilies = result["Regular"] != nil || featured.contains { entry in
          entry.files.contains { file in
            FileManager.default.fileExists(
              atPath: root.appendingPathComponent(entry.directory).appendingPathComponent(file).path)
          }
        }
      }
    }
    return body(&cache)
  }

  /// Whether the bundled default font (`Obel Mono`) is available in the active
  /// font bundle.
  package static var hasDefaultFont: Bool {
    withCache { $0.resources["Regular"] != nil }
  }

  /// Whether bundled font families are available in the active font bundle.
  package static var hasBundledFamilies: Bool {
    withCache { $0.hasBundledFamilies }
  }

  /// The families shipped beside the default one, by directory and files.
  /// Fira Code has no italic faces; its italic text is drawn upright.
  package static let featured: [(family: String, directory: String, files: [String])] = [
    ("JetBrains Mono", "jetbrains-mono", ["Regular", "Bold", "Italic", "BoldItalic"].map { "JetBrainsMono-\($0).ttf" }),
    ("Fira Code", "fira-code", ["Regular", "Bold"].map { "FiraCode-\($0).ttf" }),
    ("Hack", "hack", ["Regular", "Bold", "Italic", "BoldItalic"].map { "Hack-\($0).ttf" }),
    ("IBM Plex Mono", "ibm-plex-mono", ["Regular", "Bold", "Italic", "BoldItalic"].map { "IBMPlexMono-\($0).ttf" }),
  ]

  /// Registers the featured families from the active font bundle once per
  /// bundle URL so they can be found by family name without system install.
  private static func ensureFeaturedRegistered() {
    withCache { state in
      guard !state.featuredRegistered, let root = state.rootURL else { return }
      state.featuredRegistered = true
      for entry in featured {
        for file in entry.files {
          let url = root.appendingPathComponent(entry.directory).appendingPathComponent(file)
          CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
      }
    }
  }

  private static func iconDescriptor(containing scalar: UInt32) -> CTFontDescriptor? {
    withCache { state in
      guard let descriptor = state.resources["Symbols"] else { return nil }
      let characterSet: CFCharacterSet
      if let cached = state.symbolCharacterSet {
        characterSet = cached
      } else {
        let computed = CTFontCopyCharacterSet(CTFontCreateWithFontDescriptor(descriptor, 14, nil))
        state.symbolCharacterSet = computed
        characterSet = computed
      }
      return CFCharacterSetIsLongCharacterMember(characterSet, scalar) ? descriptor : nil
    }
  }

  #if os(macOS)
  package static func appKit(size: CGFloat, family: String? = nil) -> NSFont {
    core(size: size, family: family) as NSFont
  }
  #endif
  /// The face of an installed family, or nil when the Mac has no such
  /// family. A family without the bold or italic face gives its regular one.
  private static func installed(
    _ name: String, size: CGFloat, bold: Bool, italic: Bool, registerFeatured: Bool = true
  ) -> CTFont? {
    if registerFeatured { ensureFeaturedRegistered() }
    let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: name] as CFDictionary)
    let regular = CTFontCreateWithFontDescriptor(descriptor, size, nil)
    guard (CTFontCopyFamilyName(regular) as String).caseInsensitiveCompare(name) == .orderedSame else { return nil }
    var traits: CTFontSymbolicTraits = []
    if bold { traits.insert(.traitBold) }
    if italic { traits.insert(.traitItalic) }
    guard !traits.isEmpty else { return regular }
    return CTFontCreateCopyWithSymbolicTraits(regular, size, nil, traits, [.traitBold, .traitItalic]) ?? regular
  }
  /// `family` names an installed fixed-pitch family; nil, or a name the Mac
  /// does not have, gives bundled Obel Mono when available, or system Menlo
  /// with matching bold/italic traits otherwise.
  package static func core(size: CGFloat, bold: Bool = false, italic: Bool = false, family: String? = nil) -> CTFont {
    let face = bold ? (italic ? "BoldItalic" : "Bold") : (italic ? "Italic" : "Regular")
    let (descriptor, symbols) = withCache { ($0.resources[face], $0.resources["Symbols"]) }
    let base: CTFont
    if let family, family != Self.family, let chosen = installed(family, size: size, bold: bold, italic: italic) {
      base = chosen
    } else if let descriptor {
      base = CTFontCreateWithFontDescriptor(descriptor, size, nil)
    } else {
      base = installed(fallbackFamily, size: size, bold: bold, italic: italic, registerFeatured: false)
        ?? CTFontCreateWithName(fallbackFamily as CFString, size, nil)
    }
    guard let symbols else { return base }
    let cascade = CTFontDescriptorCreateCopyWithAttributes(
      CTFontCopyFontDescriptor(base), [kCTFontCascadeListAttribute: [symbols]] as CFDictionary)
    return CTFontCreateWithFontDescriptor(cascade, size, nil)
  }
  /// The characters programming fonts join into ligatures: `->`, `!=`,
  /// `===`, `|>` and the like. Letters and digits are left alone, so `fi`
  /// in a word is never joined.
  private static let ligatureCharacters = Set("!#$%&*+-./:;<=>?@\\^_|~".utf8)
  /// Whether `text` is one character that can be part of a ligature.
  package static func joinsLigatures(_ text: String) -> Bool {
    var bytes = text.utf8.makeIterator()
    guard let first = bytes.next(), bytes.next() == nil else { return false }
    return ligatureCharacters.contains(first)
  }
  package struct Bitmap {
    package var pixels: [UInt8]
    package let missing: Bool
    package let fonts: [String]
    package let glyphIDs: [CGGlyph]
    package let clipped: Bool
  }
  /// `topInset` is the space above the ascent: two pixels in a cell, more
  /// in the larger box of scaled text.
  package static func rasterize(_ text: String, font: CTFont, width: Int, height: Int,
                                ligatures: Bool = false, topInset: CGFloat = 2) -> Bitmap {
    var selected = font
    var icon = false
    if text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first,
      let descriptor = iconDescriptor(containing: scalar.value),
      !CFCharacterSetIsLongCharacterMember(CTFontCopyCharacterSet(font), scalar.value) {
      selected = CTFontCreateWithFontDescriptor(descriptor, CTFontGetSize(font), nil)
      icon = true
    }
    // CoreText draws nothing for a SOFT HYPHEN outside a line break; in a
    // terminal it has a cell, and shows as the hyphen it stands for.
    let drawn = text == "\u{AD}" ? "-" : text
    func line(_ value: CTFont) -> CTLine {
      CTLineCreateWithAttributedString(NSAttributedString(string: drawn, attributes: [
        .font: value, NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        .ligature: ligatures ? 1 : 0]))
    }
    var shaped = line(selected)
    var bounds = CTLineGetBoundsWithOptions(shaped, .useGlyphPathBounds)
    if icon, !bounds.isEmpty {
      // Symbols Mono uses a one-em advance; Obel's grid cell is 0.6 em.
      let ratio = min(1, CGFloat(width) / max(1, bounds.width), CGFloat(height - 2) / max(1, bounds.height))
      selected = CTFontCreateCopyWithAttributes(selected, CTFontGetSize(selected) * ratio, nil, nil)
      shaped = line(selected)
      bounds = CTLineGetBoundsWithOptions(shaped, .useGlyphPathBounds)
    }
    let position = icon && !bounds.isEmpty
      ? CGPoint(x: (CGFloat(width) - bounds.width) / 2 - bounds.minX,
                y: (CGFloat(height) - bounds.height) / 2 - bounds.minY)
      : CGPoint(x: 0, y: CGFloat(height) - CTFontGetAscent(font) - topInset)
    var missing = false
    var fonts: [String] = []
    var glyphIDs: [CGGlyph] = []
    for run in CTLineGetGlyphRuns(shaped) as! [CTRun] {
      var glyphs = [CGGlyph](repeating: 0, count: CTRunGetGlyphCount(run))
      CTRunGetGlyphs(run, CFRange(location: 0, length: glyphs.count), &glyphs)
      glyphIDs.append(contentsOf: glyphs)
      missing = missing || glyphs.contains(0)
      let attributes = CTRunGetAttributes(run) as NSDictionary
      if let value = attributes[kCTFontAttributeName] {
        fonts.append(CTFontCopyPostScriptName(value as! CTFont) as String)
      }
    }
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    pixels.withUnsafeMutableBytes { raw in
      guard let context = CGContext(data: raw.baseAddress, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
      context.setAllowsAntialiasing(true)
      context.setShouldAntialias(true)
      context.textPosition = position
      CTLineDraw(shaped, context)
    }
    let ink = bounds.offsetBy(dx: position.x, dy: position.y)
    let clipped = !bounds.isEmpty && (ink.minX < -0.5 || ink.maxX > CGFloat(width) + 0.5
      || ink.minY < -0.5 || ink.maxY > CGFloat(height) + 0.5)
    return Bitmap(pixels: pixels, missing: missing, fonts: fonts, glyphIDs: glyphIDs, clipped: clipped)
  }
  // Enumerate the actual shipped cmap, including supplementary-plane icons.
  package static var iconCodepoints: [UInt32] {
    withCache { state in
      if let cached = state.iconCodepoints { return cached }
      guard let descriptor = state.resources["Symbols"] else { return [] }
      let set = state.symbolCharacterSet ?? {
        let computed = CTFontCopyCharacterSet(CTFontCreateWithFontDescriptor(descriptor, 14, nil))
        state.symbolCharacterSet = computed
        return computed
      }()
      let codepoints = (0...0x10ffff).compactMap {
        CFCharacterSetIsLongCharacterMember(set, UInt32($0)) ? UInt32($0) : nil
      }
      state.iconCodepoints = codepoints
      return codepoints
    }
  }
}
