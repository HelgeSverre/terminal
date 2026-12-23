#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import CoreText
@preconcurrency import Metal
import TerminalEngine

extension TerminalRendering {
  enum GlyphLookup {
    case resident(GlyphLease)
    // The worker is rasterizing this glyph; a redraw follows its upload.
    case inFlight
    // Failed, suppressed under pressure, or rejected by the bounded worker.
    case unavailable
  }

  func glyph(
    text: String, cells: Int, bold: Bool, italic: Bool, pointSize: Int,
    fontIdentity: String, ligatures: Bool = false, request: RenderRequest
  ) -> GlyphLookup {
    glyph(text: text, width: request.cellWidth * cells, height: request.cellHeight, magnification: 1,
      bold: bold, italic: italic, pointSize: pointSize, fontIdentity: fontIdentity, ligatures: ligatures,
      request: request)
  }

  /// A glyph in a box of its own size: scaled text draws `magnification`
  /// times larger than the cell's text.
  func glyph(
    text: String, width: Int, height: Int, magnification: Float, bold: Bool, italic: Bool, pointSize: Int,
    fontIdentity: String, ligatures: Bool = false, request: RenderRequest
  ) -> GlyphLookup {
    let recipe = GlyphRasterRecipe(text: text, width: width,
      height: height, pointSize: pointSize, bold: bold, italic: italic,
      fontIdentity: fontIdentity, backingScale: 1, family: request.fontFamily,
      ligatures: ligatures, magnification: magnification)
    if let resident = glyphResidency.resolve(recipe) {
      return .resident(resident)
    }
    // Raster misses never synchronously call CoreText/CoreGraphics on the
    // render owner. An in-flight miss stays blank for the few frames until
    // its upload; any other miss draws the exact-span outline.
    return glyphResidency.isInFlight(recipe) ? .inFlight : .unavailable
  }

  /// Queues printable ASCII in the regular and bold faces for these cell
  /// metrics, so a new pane's first prompt does not wait on the worker.
  func prewarm(cellWidth: Int, cellHeight: Int, fontSize: CGFloat, family: String? = nil) {
    executor.async { [weak self] in
      guard let self else { return }
      let key = PrewarmKey(cellWidth: cellWidth, cellHeight: cellHeight, fontSize: fontSize, family: family)
      guard prewarmed.insert(key).inserted else { return }
      let pointSize = Int(fontSize.rounded())
      var recipes: [GlyphRasterRecipe] = []
      for bold in [false, true] {
        let identity = CTFontCopyPostScriptName(TerminalFont.core(size: fontSize, bold: bold, family: family)) as String
        for scalar in 0x20...0x7E {
          recipes.append(GlyphRasterRecipe(
            text: String(Unicode.Scalar(UInt8(scalar))), width: cellWidth, height: cellHeight,
            pointSize: pointSize, bold: bold, italic: false, fontIdentity: identity, backingScale: 1, family: family))
        }
      }
      glyphResidency.prewarm(recipes)
    }
  }
}
