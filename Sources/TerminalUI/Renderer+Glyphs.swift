#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import CoreText
@preconcurrency import Metal
@preconcurrency import QuartzCore
import simd
import TerminalEngine

extension TerminalRendering {
  func resetAtlas() {
    glyphs.removeAll(keepingCapacity: true)
    atlasX = Array(repeating: 4, count: atlases.count)
    atlasY = Array(repeating: 0, count: atlases.count)
    shelves = Array(repeating: 0, count: atlases.count)
    replacementGlyph = nil
    var white: [UInt8] = [255, 255, 255, 255]
    for atlas in atlases { white.withUnsafeMutableBytes {
      atlas.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: 4)
    }}
  }
  func appendAtlasPage() -> Int? {
    guard atlases.count < atlasPages else { return nil }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: atlasSize, height: atlasSize, mipmapped: false)
    descriptor.storageMode = TextureStorage.mode(for: device); descriptor.usage = .shaderRead
    guard let allocation = glyphResidency.makeLegacyTexture(descriptor) else { return nil }
    let atlas = allocation.texture
    atlases.append(atlas); atlasX.append(4); atlasY.append(0); shelves.append(0)
    if let heap = allocation.heap { atlasHeaps.append(heap) }
    var white: [UInt8] = [255, 255, 255, 255]
    white.withUnsafeMutableBytes { atlas.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: 4) }
    RendererMetrics.recordAtlasPages(atlases.count)
    return atlases.count - 1
  }
  func resetAtlasPage(_ page: Int) {
    glyphs = glyphs.filter { $0.value.atlasPage != page }
    atlasX[page] = 4; atlasY[page] = 0; shelves[page] = 0
    var white: [UInt8] = [255, 255, 255, 255]
    white.withUnsafeMutableBytes {
      atlases[page].replace(
        region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: $0.baseAddress!,
        bytesPerRow: 4)
    }
  }
  private func reserve(_ width: Int, _ height: Int, in page: Int) -> (x: Int, y: Int)? {
    guard width > 0, height > 0, width + 1 < atlasSize, height + 1 < atlasSize else { return nil }
    if atlasX[page] + width + 1 > atlasSize { atlasX[page] = 0; atlasY[page] += shelves[page] + 1; shelves[page] = 0 }
    guard atlasY[page] + height + 1 < atlasSize else { return nil }
    let result = (x: atlasX[page], y: atlasY[page]); atlasX[page] += width + 1; shelves[page] = max(shelves[page], height)
    return result
  }
  private func placement(_ width: Int, _ height: Int) -> (page: Int, x: Int, y: Int)? {
    guard width > 0, height > 0, width + 1 < atlasSize, height + 1 < atlasSize else { return nil }
    for page in atlases.indices { if let point = reserve(width, height, in: page) { return (page, point.x, point.y) } }
    if let page = appendAtlasPage(), let point = reserve(width, height, in: page) { return (page, point.x, point.y) }
    for page in atlases.indices where !frameAtlasPages.contains(page) { resetAtlasPage(page); if let point = reserve(width, height, in: page) { return (page, point.x, point.y) } }
    return nil
  }
  private func glyphPixels(_ key: GlyphKey, width: Int, height: Int) -> [UInt8] {
    let selected = key.bold ? (key.italic ? boldItalicFont : boldFont) : (key.italic ? italicFont : font)
    var pixels = TerminalFont.rasterize(key.text, font: selected, width: width, height: height).pixels
    for pixel in stride(from: 0, to: pixels.count, by: 4) {
      let alpha = Float(pixels[pixel + 3]) / 255
      if alpha > 0 {
        for component in 0..<3 {
          let straight = min(1, Float(pixels[pixel + component]) / 255 / alpha)
          pixels[pixel + component] = UInt8(
            clamping: Int((CellPalette.linear(straight) * alpha * 255).rounded()))
        }
      } else {
        pixels[pixel] = 0
        pixels[pixel + 1] = 0
        pixels[pixel + 2] = 0
      }
    }
    return pixels
  }
  private func glyphKind(_ pixels: [UInt8]) -> GlyphLease.Kind {
    for offset in stride(from: 0, to: pixels.count, by: 4) {
      let alpha = pixels[offset + 3]
      guard alpha > 0 else { continue }
      if pixels[offset] != alpha || pixels[offset + 1] != alpha || pixels[offset + 2] != alpha {
        return .color
      }
    }
    return .mask
  }
  func directGlyph(_ key: GlyphKey, width: Int, height: Int, limited: Bool = true) -> Glyph? {
    guard !limited || (!directGlyphExhausted && directGlyphCount < directGlyphLimit) else { return nil }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.storageMode = TextureStorage.mode(for: device); descriptor.usage = .shaderRead
    guard let allocation = glyphResidency.makeLegacyTexture(descriptor) else {
      if limited { directGlyphExhausted = true }
      return nil
    }
    let texture = allocation.texture
    let allocatedBytes = Int(texture.allocatedSize)
    guard !limited || directGlyphBytes + allocatedBytes <= directGlyphBudget else {
      glyphResidency.releaseLegacyTexture(allocation.id)
      directGlyphExhausted = true
      return nil
    }
    let pixels = glyphPixels(key, width: width, height: height)
    let kind = glyphKind(pixels)
    pixels.withUnsafeBytes { texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: width * 4) }
    if limited { directGlyphBytes += allocatedBytes; directGlyphCount += 1; RendererMetrics.recordExactGlyphFallback() }
    return Glyph(uv: SIMD4(0, 0, 1, 1), width: width, atlasPage: nil, texture: texture, kind: kind,
                 heap: allocation.heap, legacyID: allocation.id)
  }
  enum GlyphLookup {
    case resident(Glyph)
    // The worker is rasterizing this glyph; a redraw follows its upload.
    case inFlight
    // Failed, suppressed under pressure, or rejected by the bounded worker.
    case unavailable
  }
  func glyph(_ key: GlyphKey, cells: Int, request: RenderRequest) -> GlyphLookup {
    let recipe = GlyphRasterRecipe(text: key.text, width: request.cellWidth * cells,
      height: request.cellHeight, pointSize: key.pointSize, bold: key.bold, italic: key.italic,
      fontIdentity: key.fontIdentity, backingScale: 1, family: request.fontFamily,
      ligatures: key.ligatures)
    if let resident = glyphResidency.resolve(recipe) {
      return .resident(Glyph(uv: resident.uv, width: resident.width, atlasPage: nil,
        texture: resident.texture, kind: resident.kind, heap: nil, legacyID: nil))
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
