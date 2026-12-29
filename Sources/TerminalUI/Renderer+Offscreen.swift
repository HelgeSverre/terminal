import CoreGraphics
import Foundation
@preconcurrency import Metal
import TerminalEngine

extension TerminalRendering {
  struct OffscreenRender {
    let request: RenderRequest
    let texture: MTLTexture
    let lease: SurfaceLease
    let completion: @Sendable (Bool, Bool) -> Void
  }
  struct OffscreenGlyphWaiter {
    let id: UUID
    let wake: @Sendable () -> Void
  }
  // Unchecked Sendable: mutable `fired` and `retry` are confined to `TerminalRendering.executor`.
  private final class OffscreenGlyphWait: @unchecked Sendable {
    var fired = false
    var retry: (@Sendable () -> Void)?
    init(_ retry: @escaping @Sendable () -> Void) { self.retry = retry }
  }

  /// Renders a snapshot offscreen through the serialized render queue into
  /// tightly packed BGRA8 sRGB pixels. When `waitForGlyphs` is true, retries
  /// up to two times if glyphs are still rasterizing or queued for upload.
  package func renderOffscreenPixels(
    _ request: RenderRequest, waitForGlyphs: Bool,
    completion: @escaping @Sendable ([UInt8]?) -> Void
  ) {
    executor.async { [self] in
      guard request.width > 0, request.height > 0 else { completion(nil); return }
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm_srgb, width: request.width, height: request.height,
        mipmapped: false)
      descriptor.storageMode = TextureStorage.mode(for: device)
      descriptor.usage = [.renderTarget, .shaderRead]
      guard let target = device.makeTexture(descriptor: descriptor) else {
        completion(nil)
        return
      }
      enqueueOffscreenAttempt(
        request: request, target: target, waitForGlyphs: waitForGlyphs, attempts: 0,
        completion: completion)
    }
  }

  /// Renders a snapshot offscreen as an sRGB `CGImage`, waiting for missing
  /// glyphs so never-shown or background views include their text.
  package func renderOffscreenImage(
    _ request: RenderRequest, completion: @escaping @Sendable (CGImage?) -> Void
  ) {
    renderOffscreenPixels(request, waitForGlyphs: true) { bytes in
      guard let bytes, request.width > 0, request.height > 0,
        bytes.count == request.width * request.height * 4,
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
        let provider = CGDataProvider(data: Data(bytes) as CFData)
      else {
        completion(nil)
        return
      }
      let bitmapInfo = CGBitmapInfo(
        rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
      let image = CGImage(
        width: request.width, height: request.height, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: request.width * 4, space: colorSpace, bitmapInfo: bitmapInfo,
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
      completion(image)
    }
  }

  private func enqueueOffscreenAttempt(
    request: RenderRequest, target: MTLTexture, waitForGlyphs: Bool, attempts: Int,
    completion: @escaping @Sendable ([UInt8]?) -> Void
  ) {
    let lease = SurfaceLease()
    let attempt = attempts + 1
    let work = OffscreenRender(request: request, texture: target, lease: lease) {
      [self] success, hadMissingGlyphs in
      guard success else { completion(nil); return }
      if waitForGlyphs && hadMissingGlyphs && attempt < 3 {
        let diagnostics = glyphResidency.diagnostics()
        if diagnostics.pendingJobs == 0 && diagnostics.queuedUploads > 0 {
          executor.async { [self] in
            enqueueOffscreenAttempt(
              request: request, target: target, waitForGlyphs: waitForGlyphs, attempts: attempt,
              completion: completion)
          }
          return
        }
        if diagnostics.pendingJobs > 0 || diagnostics.capacityWaiting {
          awaitOffscreenGlyphs { [self] in
            enqueueOffscreenAttempt(
              request: request, target: target, waitForGlyphs: waitForGlyphs, attempts: attempt,
              completion: completion)
          }
          return
        }
      }
      var bytes = [UInt8](repeating: 0, count: request.width * request.height * 4)
      bytes.withUnsafeMutableBytes {
        target.getBytes(
          $0.baseAddress!, bytesPerRow: request.width * 4,
          from: MTLRegionMake2D(0, 0, request.width, request.height), mipmapLevel: 0)
      }
      completion(bytes)
    }
    surfacesLock.lock()
    pendingOffscreen.append(work)
    surfacesLock.unlock()
    scheduleDrain()
  }

  private func awaitOffscreenGlyphs(_ retry: @escaping @Sendable () -> Void) {
    let id = UUID()
    let wait = OffscreenGlyphWait(retry)
    let fire: @Sendable () -> Void = { [weak self] in
      guard let self else { return }
      dispatchPrecondition(condition: .onQueue(self.executor))
      guard !wait.fired, let action = wait.retry else { return }
      wait.fired = true
      wait.retry = nil
      self.surfacesLock.lock()
      self.offscreenGlyphWaiters.removeAll { $0.id == id }
      self.surfacesLock.unlock()
      action()
    }
    registerOffscreenGlyphWaiter(id: id, wait: wait, fire: fire)
    executor.asyncAfter(deadline: .now() + .milliseconds(250), execute: fire)
  }

  private func registerOffscreenGlyphWaiter(
    id: UUID, wait: OffscreenGlyphWait, fire: @escaping @Sendable () -> Void
  ) {
    let waiter = OffscreenGlyphWaiter(id: id) { [weak self] in
      guard let self else { return }
      self.executor.async { [weak self] in
        guard let self, !wait.fired else { return }
        if self.glyphResidency.diagnostics().pendingJobs > 0 {
          self.registerOffscreenGlyphWaiter(id: id, wait: wait, fire: fire)
          return
        }
        fire()
      }
    }
    surfacesLock.lock()
    offscreenGlyphWaiters.append(waiter)
    surfacesLock.unlock()
  }

  #if GLYPH_RESIDENCY_TESTING
  /// Runs the production frame assembly/shaders into a readable attachment.
  /// Tests own the renderer instance; no window, display link, or app focus.
  func renderPixelsForTesting(
    _ request: RenderRequest, completion: @escaping @Sendable ([UInt8]?) -> Void
  ) {
    renderOffscreenPixels(request, waitForGlyphs: false, completion: completion)
  }
  #endif
}
