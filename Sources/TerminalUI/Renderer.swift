#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import CoreGraphics
import CoreText
@preconcurrency import Metal
@preconcurrency import QuartzCore
import simd
import TerminalEngine

package struct RenderRequest {
  let snapshot: TerminalSnapshot
  let width: Int
  let height: Int
  let inset: Int
  let cellWidth: Int
  let cellHeight: Int
  let fontSize: CGFloat
  let focused: Bool
  let linkUnderline: [Range<Int>]
  var colors = TerminalColorScheme.standard
  var fontFamily: String? = nil
  var ligatures = false
  var backingScale = 1
  var cursorVisible = true
  var textVisible = true
  var cursorShape: Int? = nil
  var scrollOffsetPixels: Float = 0
  var viewportRows: Int? = nil
  /// Pixels below the viewport's rows that the rows following it may fill.
  var viewportOverscanPixels = 0
  var preedit: PreeditPresentation? = nil
  /// Zero unless `FrameLog` is on.
  var requested = FrameLog.requestTime
}
private struct Quad {
  var rect: SIMD4<Float>
  var uv: SIMD4<Float>
  var color: SIMD4<Float>
  // x == 0 denotes R8 coverage, x == 1 denotes premultiplied linear RGBA.
  var material: SIMD4<Float> = SIMD4(1, 0, 0, 0)
}
private struct GlyphTextureBucket {
  var id: ObjectIdentifier?
  var texture: MTLTexture?
  var quads: [Quad]
}
private struct SurfaceImageKey: Hashable {
  let surface: UUID
  let image: ImageKey
}

/// Shared Metal renderer managing pipelines, glyph residency, and surface
/// leases across all `TerminalCanvasView` instances in an application.
///
/// Unchecked Sendable: Metal encoding, textures, row caches, and `glyphResidency`
/// are confined to `executor`; `surfaces`, `readySurfaces`, `readySet`,
/// `pendingOffscreen`, `offscreenGlyphWaiters`, and `drainScheduled` are guarded
/// by `surfacesLock`.
public final class TerminalRendering: @unchecked Sendable {
  // Unchecked Sendable: mutable `completedSnapshotRevision` is guarded by `completionLock`.
  final class SurfaceLease: @unchecked Sendable {
    fileprivate let id = UUID()
    fileprivate let number: Int
    fileprivate let drawableQueue: DispatchQueue
    private let completionLock = NSLock()
    private var completedSnapshotRevision: UInt64 = 0
    fileprivate init() {
      let number = FrameLog.nextSurface()
      self.number = number
      self.drawableQueue = DispatchQueue(
        label: "no.helgesverre.terminal.drawable.\(number)", qos: .userInteractive)
    }
    fileprivate func recordCompletedRevision(_ revision: UInt64) {
      completionLock.lock()
      completedSnapshotRevision = max(completedSnapshotRevision, revision)
      completionLock.unlock()
    }
    fileprivate func completedRevision() -> UInt64 {
      completionLock.lock()
      defer { completionLock.unlock() }
      return completedSnapshotRevision
    }
  }
  struct SurfaceStatus {
    let attached: Bool
    let completedSnapshotRevision: UInt64
    let lastTargetTimestamp: CFTimeInterval
    let lastPresentationTargetTimestamp: CFTimeInterval
  }
  private struct SurfaceState {
    let lease: SurfaceLease
    let layer: CAMetalLayer
    var latest: RenderRequest?
    var lastRendered: RenderRequest?
    var generation: UInt64 = 0
    var awaitingDrawable = false
    var pendingDrawable: CAMetalDrawable?
    var rendering = false
    var missingGlyphs = false
    var targetTimestamp: CFTimeInterval = 0
    var targetPresentationTimestamp: CFTimeInterval = 0
    var failure = RendererFailureGate()
    var presentation = SurfacePresentationGate()
  }
  /// Weak `CAMetalLayer` reference transported to the serial render queue;
  /// `nextDrawable()` is thread-safe.
  private struct DrawableDemand: @unchecked Sendable {
    let lease: SurfaceLease
    weak var layer: CAMetalLayer?
  }
  private struct Submission {
    let request: RenderRequest
    let drawable: CAMetalDrawable
    let surface: SurfaceLease
    let generation: UInt64
  }
  private struct OffscreenRender {
    let request: RenderRequest
    let texture: MTLTexture
    let lease: SurfaceLease
    let completion: @Sendable (Bool, Bool) -> Void
  }
  private enum ScheduledWork {
    case surface(Submission)
    case offscreen(OffscreenRender)
  }
  private struct OffscreenGlyphWaiter {
    let id: UUID
    let wake: @Sendable () -> Void
  }
  // Unchecked Sendable: mutable `fired` and `retry` are confined to `TerminalRendering.executor`.
  private final class OffscreenGlyphWait: @unchecked Sendable {
    var fired = false
    var retry: (@Sendable () -> Void)?
    init(_ retry: @escaping @Sendable () -> Void) { self.retry = retry }
  }
  let device: MTLDevice
  private let commands: MTLCommandQueue
  private let pipeline: MTLRenderPipelineState
  private let solidPipeline: MTLRenderPipelineState
  private let imagePipeline: MTLRenderPipelineState
  private var imageTextures: [SurfaceImageKey: MTLTexture] = [:]
  // All Metal encoding and shared residency mutation happen on this serial
  // render queue. Drawable acquisition (`nextDrawable()`) runs on each
  // surface's own serial queue so one covered or stalled layer cannot block
  // other panes.
  let executor = DispatchQueue(label: "no.helgesverre.terminal.render", qos: .userInteractive)
  private let surfacesLock = NSLock()
  private var surfaces: [UUID: SurfaceState] = [:]
  // Ready drawables are admitted FIFO. A nonresponsive/off-display surface has
  // no queue entry and therefore cannot gate a healthy surface.
  private var readySurfaces: [UUID] = []
  private var readySet: Set<UUID> = []
  // Guarded by surfacesLock.
  private var pendingOffscreen: [OffscreenRender] = []
  private var offscreenGlyphWaiters: [OffscreenGlyphWaiter] = []
  private var drainScheduled = false
  private var gpuBusy = false
  private var nextPresentedFrameID: UInt64 = 0
  let glyphResidency: GlyphResidency
  var metrics = SIMD2<Int>(0, 0)
  var fontSize: CGFloat = 0
  var fontFamily: String?
  var fontIdentity: String
  var boldFontIdentity: String
  var italicFontIdentity: String
  var boldItalicFontIdentity: String
  private static let nonBaseCharacters = CharacterSet.nonBaseCharacters
  private struct PaletteCacheKey: Equatable {
    let revision: UInt64
    let palette: [[Int]]
    let defaultFg: [Int]
    let defaultBg: [Int]
    let reverseVideo: Bool
    static func == (lhs: Self, rhs: Self) -> Bool {
      guard lhs.reverseVideo == rhs.reverseVideo else { return false }
      if lhs.revision != 0 && rhs.revision != 0 {
        return lhs.revision == rhs.revision
      }
      return lhs.palette == rhs.palette && lhs.defaultFg == rhs.defaultFg && lhs.defaultBg == rhs.defaultBg
    }
  }
  private struct RowCacheContextKey: Equatable {
    let inset: Int
    let cellWidth: Int
    let cellHeight: Int
    let fontSize: CGFloat
    let fontFamily: String?
    let ligatures: Bool
    let backingScale: Int
    let textVisible: Bool
    let paletteKey: PaletteCacheKey
    let evictionGeneration: UInt64
  }
  private struct CachedRowGlyphRun {
    let texture: MTLTexture
    let allocation: UUID?
    var quads: [Quad]
  }
  private struct CachedRow {
    let revision: UInt64
    var backgrounds: [Quad]
    var textQuads: [Quad]
    var decorations: [Quad]
    var glyphRuns: [CachedRowGlyphRun]
  }
  private struct SurfaceRowCache {
    var context: RowCacheContextKey
    var rows: [UInt64: CachedRow] = [:]
  }
  private var cachedPalette: (key: PaletteCacheKey, value: CellPalette)?
  private var rowCaches: [UUID: SurfaceRowCache] = [:]
  private var submissions: UInt64 = 0
  // Quad storage for frames, on the render queue. Creating a Metal buffer
  // costs far more than filling one: with a buffer per quad list per frame,
  // creation was over half of the time spent drawing during a flood.
  private var idleQuadBuffers: [MTLBuffer] = []
  private static let idleQuadBufferLimit = 8
  // Persistent per-frame scratch arrays, owned by the serial render queue.
  private var scratchBackgrounds: [Quad] = []
  private var scratchDecorations: [Quad] = []
  private var scratchTextQuads: [Quad] = []
  private var scratchTextGlyphBuckets: [GlyphTextureBucket] = []
  private var scratchTextGlyphBucketCount = 0
  private var scratchOverlayQuads: [Quad] = []
  private var scratchOverlayGlyphBuckets: [GlyphTextureBucket] = []
  private var scratchOverlayGlyphBucketCount = 0

  private func takeQuadBuffer(bytes: Int) -> MTLBuffer? {
    guard bytes > 0 else { return nil }
    if let index = idleQuadBuffers.firstIndex(where: { $0.length >= bytes }) {
      return idleQuadBuffers.remove(at: index)
    }
    // None is large enough: the new one replaces the smallest.
    if let smallest = idleQuadBuffers.indices.min(by: { idleQuadBuffers[$0].length < idleQuadBuffers[$1].length }) {
      idleQuadBuffers.remove(at: smallest)
    }
    // Rounded up so that a frame with a few more quads fits the same buffer.
    let granule = 256 * 1024
    return device.makeBuffer(length: (bytes + granule - 1) / granule * granule, options: .storageModeShared)
  }

  private func returnQuadBuffer(_ buffer: MTLBuffer) {
    guard idleQuadBuffers.count < Self.idleQuadBufferLimit else { return }
    idleQuadBuffers.append(buffer)
  }
  /// One renderer serves every view of the app. Fails without a Metal
  /// device or without the shaders.
  public init() throws {
    guard let gpu = MTLCreateSystemDefaultDevice(), let commands = gpu.makeCommandQueue() else {
      throw RendererError.noDevice
    }
    device = gpu
    self.commands = commands
    let fallbackBudgetSmoke = RenderingDiagnostics.atlasFallbackBudget
    guard let library = try TerminalResources.shaders(for: gpu) else { throw RendererError.noShaders }
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = library.makeFunction(name: "terminal_vertex")
    descriptor.fragmentFunction = library.makeFunction(name: "terminal_fragment")
    descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
    descriptor.colorAttachments[0].isBlendingEnabled = true
    descriptor.colorAttachments[0].sourceRGBBlendFactor = .one
    descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
    descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
    descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
    pipeline = try gpu.makeRenderPipelineState(descriptor: descriptor)
    descriptor.fragmentFunction = library.makeFunction(name: "terminal_solid_fragment")
    solidPipeline = try gpu.makeRenderPipelineState(descriptor: descriptor)
    descriptor.fragmentFunction = library.makeFunction(name: "terminal_image_fragment")
    imagePipeline = try gpu.makeRenderPipelineState(descriptor: descriptor)
    // The denial smoke gives glyph residency zero budget so every glyph falls
    // back to the solid-pipeline outline without allocating textures.
    let sharedBudget = fallbackBudgetSmoke ? 0 : 64 * 1024 * 1024
    glyphResidency = GlyphResidency(device: gpu, owner: executor, budget: sharedBudget) {}
    fontIdentity = CTFontCopyPostScriptName(TerminalFont.core(size: 14)) as String
    boldFontIdentity = fontIdentity
    italicFontIdentity = fontIdentity
    boldItalicFontIdentity = fontIdentity
    glyphResidency.setOnReady { [weak self] in self?.redisplayAfterGlyphReady() }
  }
  /// Why a renderer could not be created.
  public enum RendererError: Error, Sendable {
    /// The Mac has no Metal device.
    case noDevice
    /// The bundle holds neither the compiled shaders nor their source.
    case noShaders
    /// The first glyph atlas page could not be allocated.
    case noMemory
  }
  func attach(_ layer: CAMetalLayer) -> SurfaceLease {
    precondition(Thread.isMainThread)
    layer.device = device
    layer.pixelFormat = .bgra8Unorm_srgb
    layer.framebufferOnly = true
    layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    layer.isOpaque = true
    layer.maximumDrawableCount = 3
    layer.allowsNextDrawableTimeout = true
    let lease = SurfaceLease()
    surfacesLock.lock()
    surfaces[lease.id] = SurfaceState(lease: lease, layer: layer)
    surfacesLock.unlock()
    return lease
  }
  func detach(_ lease: SurfaceLease) {
    precondition(Thread.isMainThread)
    surfacesLock.lock()
    surfaces.removeValue(forKey: lease.id)
    readySet.remove(lease.id)
    readySurfaces.removeAll { $0 == lease.id }
    surfacesLock.unlock()
    executor.async { [weak self] in
      self?.imageTextures = self?.imageTextures.filter { $0.key.surface != lease.id } ?? [:]
      self?.rowCaches[lease.id] = nil
      self?.glyphResidency.detachSurface(lease.id)
    }
  }
  func surfaceStatus(_ lease: SurfaceLease?, layer: CAMetalLayer?) -> SurfaceStatus {
    guard let layer, let lease else {
      return SurfaceStatus(
        attached: false, completedSnapshotRevision: 0, lastTargetTimestamp: 0,
        lastPresentationTargetTimestamp: 0)
    }
    surfacesLock.lock()
    defer { surfacesLock.unlock() }
    let surface = surfaces[lease.id]
    let attached = surface?.layer === layer
    return SurfaceStatus(
      attached: attached, completedSnapshotRevision: attached ? lease.completedRevision() : 0,
      lastTargetTimestamp: attached ? surface?.targetTimestamp ?? 0 : 0,
      lastPresentationTargetTimestamp: attached ? surface?.targetPresentationTimestamp ?? 0 : 0)
  }
  func request(_ lease: SurfaceLease, latest value: RenderRequest) {
    var demands: [DrawableDemand] = []
    surfacesLock.lock()
    if var surface = surfaces[lease.id] {
      surface.latest = value
      surface.generation &+= 1
      surface.failure.requested()
      surfaces[lease.id] = surface
      if surface.pendingDrawable != nil { enqueueReadyLocked(lease.id) }
      demands = armEligibleSurfacesLocked()
    }
    surfacesLock.unlock()
    requestDrawables(demands)
    if demands.isEmpty { scheduleDrain() }
  }
  func surfaceBecameVisible(_ lease: SurfaceLease) {
    var demands: [DrawableDemand] = []
    surfacesLock.lock()
    if var surface = surfaces[lease.id] {
      surface.presentation.becameVisible()
      surfaces[lease.id] = surface
      demands = armEligibleSurfacesLocked()
    }
    surfacesLock.unlock()
    requestDrawables(demands)
    if demands.isEmpty { scheduleDrain() }
  }
  private func armSurfaceLocked(_ surface: SurfaceState) -> DrawableDemand? {
    guard !surface.failure.blocked, !surface.awaitingDrawable, surface.pendingDrawable == nil, !surface.rendering,
      surface.presentation.canAcquireDrawable,
      surface.latest != nil
    else {
      return nil
    }
    var updated = surface
    updated.awaitingDrawable = true
    surfaces[surface.lease.id] = updated
    return DrawableDemand(lease: surface.lease, layer: surface.layer)
  }
  private func armEligibleSurfacesLocked() -> [DrawableDemand] {
    Array(surfaces.values).compactMap { armSurfaceLocked($0) }
  }
  // Acquires drawables from each surface's CAMetalLayer on that surface's own
  // serial queue so a blocked `nextDrawable()` (e.g. when macOS stops
  // displaying a covered window and hits its 1 s timeout) cannot stall the
  // shared render queue for other panes. Each surface also admits at most 3
  // unpresented frames (tracked via `addPresentedHandler`), matching
  // `maximumDrawableCount`.
  private func requestDrawables(_ demands: [DrawableDemand]) {
    for demand in demands {
      demand.lease.drawableQueue.async { [weak self, demand] in
        guard let self, let layer = demand.layer else { return }
        let lease = demand.lease
        let began = FrameLog.requestTime
        let next = layer.nextDrawable()
        FrameLog.wait(lease.number, from: began, to: FrameLog.requestTime, failed: next == nil)
        if let drawable = next {
          let now = CACurrentMediaTime()
          self.accept(drawable: drawable, target: now, presentationTarget: now, surface: lease)
        } else {
          // Drawable pool momentarily empty (e.g. off-display or mid-resize):
          // clear awaitingDrawable so the next demand or retry can acquire one.
          self.releaseDrawableDemand(for: lease)
        }
      }
    }
  }
  private func enqueueReadyLocked(_ id: UUID) {
    guard readySet.insert(id).inserted else { return }
    readySurfaces.append(id)
  }
  private func nextWorkLocked() -> ScheduledWork? {
    guard !gpuBusy else { return nil }
    // Offscreen snapshots are rare one-shots; serve them ahead of ready live
    // surfaces so a 120 Hz stream cannot starve them.
    if !pendingOffscreen.isEmpty {
      gpuBusy = true
      return .offscreen(pendingOffscreen.removeFirst())
    }
    while !readySurfaces.isEmpty {
      let id = readySurfaces.removeFirst()
      readySet.remove(id)
      guard var surface = surfaces[id], !surface.failure.blocked, !surface.rendering,
        let request = surface.latest, let drawable = surface.pendingDrawable
      else { continue }
      surface.pendingDrawable = nil
      surface.rendering = true
      surface.lastRendered = request
      let generation = surface.generation
      surfaces[id] = surface
      gpuBusy = true
      return .surface(Submission(request: request, drawable: drawable, surface: surface.lease, generation: generation))
    }
    return nil
  }
  private func submit(_ work: ScheduledWork?) {
    guard let work else { return }
    switch work {
    case .surface(let submission):
      let outcome = draw(
        submission.request, texture: submission.drawable.texture, drawable: submission.drawable,
        surface: submission.surface, generation: submission.generation)
      if outcome != .submitted {
        finishedWithoutSubmission(
          surface: submission.surface, generation: submission.generation, failed: outcome == .failed)
      }
    case .offscreen(let offscreen):
      let outcome = draw(
        offscreen.request, texture: offscreen.texture, drawable: nil, surface: offscreen.lease,
        generation: 0, completion: offscreen.completion)
      if outcome != .submitted {
        offscreenCompleted(surface: offscreen.lease)
        offscreen.completion(false, false)
      }
    }
  }
  private func drainReady() {
    var demands: [DrawableDemand] = []
    surfacesLock.lock()
    drainScheduled = false
    demands = armEligibleSurfacesLocked()
    let work = nextWorkLocked()
    surfacesLock.unlock()
    requestDrawables(demands)
    submit(work)
  }
  private func scheduleDrain() {
    surfacesLock.lock()
    guard !drainScheduled else {
      surfacesLock.unlock()
      return
    }
    drainScheduled = true
    surfacesLock.unlock()
    executor.async { [weak self] in self?.drainReady() }
  }
  // Raster completion has no surface-local ownership. It wakes the same fair
  // scheduler that acquires drawables, but only for surfaces whose last drawn
  // frame actually had missing glyphs.
  func redisplayAfterGlyphReady() {
    var demands: [DrawableDemand] = []
    var waiters: [OffscreenGlyphWaiter] = []
    surfacesLock.lock()
    for id in surfaces.keys {
      guard var surface = surfaces[id],
        surface.missingGlyphs,
        let previous = surface.lastRendered
      else { continue }
      // A result can arrive while this surface's fallback frame is in flight.
      // Bump the demand generation even when latest is already nonnil, so that
      // completion cannot clear the replacement request as if it were old.
      if surface.latest == nil {
        surface.latest = previous
        surface.latest?.requested = FrameLog.requestTime
      }
      surface.generation &+= 1
      surfaces[id] = surface
    }
    demands = armEligibleSurfacesLocked()
    waiters = offscreenGlyphWaiters
    offscreenGlyphWaiters.removeAll(keepingCapacity: true)
    surfacesLock.unlock()
    requestDrawables(demands)
    if demands.isEmpty { scheduleDrain() }
    for waiter in waiters { waiter.wake() }
  }
  private func releaseDrawableDemand(for lease: SurfaceLease) {
    surfacesLock.lock()
    if var surface = surfaces[lease.id] {
      surface.awaitingDrawable = false
      surfaces[lease.id] = surface
    }
    surfacesLock.unlock()
  }
  private func accept(
    drawable: CAMetalDrawable, target: CFTimeInterval, presentationTarget: CFTimeInterval,
    surface lease: SurfaceLease
  ) {
    var demands: [DrawableDemand] = []
    surfacesLock.lock()
    guard var surface = surfaces[lease.id] else {
      surfacesLock.unlock()
      return
    }
    guard surface.awaitingDrawable, !surface.rendering, surface.pendingDrawable == nil,
      surface.latest != nil
    else {
      surfacesLock.unlock()
      return
    }
    surface.awaitingDrawable = false
    surface.targetTimestamp = target
    surface.targetPresentationTimestamp = presentationTarget
    // Keep at most one supplied drawable for a surface. It may wait behind a
    // different GPU submission, but no off-display surface can block another.
    surface.pendingDrawable = drawable
    enqueueReadyLocked(lease.id)
    surfaces[lease.id] = surface
    demands = armEligibleSurfacesLocked()
    surfacesLock.unlock()
    requestDrawables(demands)
    scheduleDrain()
  }
  /// A failed frame or a frame dropped for a size-mismatched drawable quiesces
  /// the surface until the view sends a new request.
  private func finishedWithoutSubmission(surface lease: SurfaceLease, generation: UInt64, failed: Bool) {
    surfacesLock.lock()
    if var surface = surfaces[lease.id] {
      surface.rendering = false
      surface.failure.finished(failed ? .failed : .staleDrawable,
        submittedGeneration: generation, currentGeneration: surface.generation)
      surfaces[lease.id] = surface
    }
    gpuBusy = false
    let demands = armEligibleSurfacesLocked()
    let work = nextWorkLocked()
    surfacesLock.unlock()
    requestDrawables(demands)
    submit(work)
  }
  private func presented(surface lease: SurfaceLease, frameID: UInt64) {
    var demands: [DrawableDemand] = []
    surfacesLock.lock()
    if var surface = surfaces[lease.id], surface.presentation.presented(frameID) {
      surfaces[lease.id] = surface
      demands = armEligibleSurfacesLocked()
    }
    surfacesLock.unlock()
    requestDrawables(demands)
  }
  private func completed(
    surface lease: SurfaceLease, generation: UInt64, revision: UInt64, presentedFrameID: UInt64?,
    command: MTLCommandBuffer
  ) {
    FrameLog.gpuFinished(lease.number, milliseconds: (command.gpuEndTime - command.gpuStartTime) * 1000)
    RendererMetrics.completed(
      gpuMs: (command.gpuEndTime - command.gpuStartTime) * 1000, error: command.error != nil)
    surfacesLock.lock()
    if var surface = surfaces[lease.id] {
      surface.rendering = false
      if command.error == nil {
        lease.recordCompletedRevision(revision)
        if surface.generation == generation {
          surface.latest = nil
          // Defensive release if a duplicate callback raced an older build.
          surface.pendingDrawable = nil
        }
      } else {
        if let presentedFrameID { surface.presentation.failed(presentedFrameID) }
        surface.failure.failed(submittedGeneration: generation, currentGeneration: surface.generation)
      }
      surfaces[lease.id] = surface
    }
    gpuBusy = false
    let demands = armEligibleSurfacesLocked()
    let work = nextWorkLocked()
    surfacesLock.unlock()
    requestDrawables(demands)
    submit(work)
  }
  private func offscreenCompleted(surface lease: SurfaceLease) {
    imageTextures = imageTextures.filter { $0.key.surface != lease.id }
    rowCaches[lease.id] = nil
    glyphResidency.detachSurface(lease.id)
    surfacesLock.lock()
    gpuBusy = false
    let demands = armEligibleSurfacesLocked()
    let work = nextWorkLocked()
    surfacesLock.unlock()
    requestDrawables(demands)
    submit(work)
  }
  struct PrewarmKey: Hashable { let cellWidth: Int; let cellHeight: Int; let fontSize: CGFloat; let family: String? }
  var prewarmed: Set<PrewarmKey> = []
  private func draw(
    _ request: RenderRequest, texture: MTLTexture, drawable: CAMetalDrawable?, surface: SurfaceLease,
    generation: UInt64, completion: (@Sendable (Bool, Bool) -> Void)? = nil
  ) -> DrawOutcome {
    guard request.width > 0, request.height > 0 else { return .failed }
    glyphResidency.beginFrame(surface: surface.id)
    var residencySubmitted = false
    defer {
      // Release glyph texture references immediately while keeping bucket
      // capacities warm for the next frame.
      for i in 0..<scratchTextGlyphBucketCount {
        scratchTextGlyphBuckets[i].id = nil
        scratchTextGlyphBuckets[i].texture = nil
        scratchTextGlyphBuckets[i].quads.removeAll(keepingCapacity: true)
      }
      scratchTextGlyphBucketCount = 0
      if scratchTextGlyphBuckets.count > 16 { scratchTextGlyphBuckets.removeSubrange(16...) }
      for i in 0..<scratchOverlayGlyphBucketCount {
        scratchOverlayGlyphBuckets[i].id = nil
        scratchOverlayGlyphBuckets[i].texture = nil
        scratchOverlayGlyphBuckets[i].quads.removeAll(keepingCapacity: true)
      }
      scratchOverlayGlyphBucketCount = 0
      if scratchOverlayGlyphBuckets.count > 16 { scratchOverlayGlyphBuckets.removeSubrange(16...) }
      if !residencySubmitted {
        glyphResidency.abandonedPreparedFrame()
      }
    }
    if metrics != SIMD2(request.cellWidth, request.cellHeight) || fontSize != request.fontSize
      || fontFamily != request.fontFamily {
      metrics = SIMD2(request.cellWidth, request.cellHeight)
      fontSize = request.fontSize
      fontFamily = request.fontFamily
      fontIdentity = CTFontCopyPostScriptName(
        TerminalFont.core(size: fontSize, family: fontFamily)) as String
      boldFontIdentity = CTFontCopyPostScriptName(
        TerminalFont.core(size: fontSize, bold: true, family: fontFamily)) as String
      italicFontIdentity = CTFontCopyPostScriptName(
        TerminalFont.core(size: fontSize, italic: true, family: fontFamily)) as String
      boldItalicFontIdentity = CTFontCopyPostScriptName(
        TerminalFont.core(size: fontSize, bold: true, italic: true, family: fontFamily)) as String
      // Glyph keys include metrics and font identity, so a pane changing font
      // no longer invalidates resident glyphs used by other panes.
    }
    let preparationStart = DispatchTime.now().uptimeNanoseconds
    RendererMetrics.beginGlyphFrame(revision: request.snapshot.revision)
    let snap = request.snapshot
    // The navigated match takes the accent; every other visible match takes
    // the quieter selection tone so the current stop stays findable.
    let currentSearchRows: [Int: [SearchHighlight]] = snap.search.isEmpty
      ? [:] : Dictionary(grouping: snap.search, by: { $0.row })
    let otherSearchRows: [Int: [SearchHighlight]] = snap.search_matches.isEmpty
      ? [:] : Dictionary(grouping: snap.search_matches, by: { $0.row })
    let paletteKey = PaletteCacheKey(
      revision: snap.paletteRevision,
      palette: snap.palette, defaultFg: snap.default_fg, defaultBg: snap.default_bg,
      reverseVideo: snap.modes.reverse_video)
    let palette: CellPalette
    if let cached = cachedPalette, cached.key == paletteKey {
      palette = cached.value
    } else {
      let built = CellPalette(snapshot: snap)
      cachedPalette = (paletteKey, built)
      palette = built
    }
    let pointSize = Int(request.fontSize.rounded())
    let chrome = TerminalChromeColors(request.colors)
    let baseBackground = palette.background
    let accentLinear = TerminalTheme.linear(chrome.accent)
    let chromeBackgroundLinear = TerminalTheme.linear(chrome.background)
    let selectionBackgroundLinear = TerminalTheme.linear(request.colors.selectionBackground)
    let selectionForegroundLinear = TerminalTheme.linear(request.colors.selectionForeground)
    let nonBaseCharacters = Self.nonBaseCharacters
    var buildingOverlay = false
    var recordingRowCache = false
    var frameMissingGlyphs = false
    var currentRowY: Float = 0
    var currentRowGlyphRuns: [CachedRowGlyphRun] = []
    func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: SIMD4<Float>) {
      let quad = Quad(rect: SIMD4(Float(x), Float(y), Float(w), Float(h)), uv: .zero, color: color)
      if buildingOverlay { scratchOverlayQuads.append(quad) }
      else { scratchTextQuads.append(quad) }
    }
    func decoration(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: SIMD4<Float>) {
      scratchDecorations.append(
        Quad(rect: SIMD4(Float(x), Float(y), Float(w), Float(h)), uv: .zero, color: color))
    }
    func appendBucket(
      _ quad: Quad, texture: MTLTexture, buckets: inout [GlyphTextureBucket], count: inout Int
    ) {
      let id = ObjectIdentifier(texture)
      for i in 0..<count where buckets[i].id == id {
        buckets[i].quads.append(quad)
        return
      }
      if count < buckets.count {
        buckets[count].id = id
        buckets[count].texture = texture
        buckets[count].quads.append(quad)
      } else {
        var quads: [Quad] = []
        quads.reserveCapacity(64)
        quads.append(quad)
        buckets.append(GlyphTextureBucket(id: id, texture: texture, quads: quads))
      }
      count += 1
    }
    func appendBucketSlice(
      _ quads: [Quad], yOffset: Float, texture: MTLTexture,
      buckets: inout [GlyphTextureBucket], count: inout Int
    ) {
      guard !quads.isEmpty else { return }
      let id = ObjectIdentifier(texture)
      var targetIndex = -1
      for i in 0..<count where buckets[i].id == id {
        targetIndex = i
        break
      }
      if targetIndex < 0 {
        targetIndex = count
        if count < buckets.count {
          buckets[count].id = id
          buckets[count].texture = texture
        } else {
          var list: [Quad] = []
          list.reserveCapacity(max(64, quads.count))
          buckets.append(GlyphTextureBucket(id: id, texture: texture, quads: list))
        }
        count += 1
      }
      for var q in quads {
        q.rect.y += yOffset
        buckets[targetIndex].quads.append(q)
      }
    }
    func appendGlyph(_ quad: Quad, _ glyph: GlyphLease) {
      var quad = quad
      quad.material = SIMD4(glyph.kind == .mask ? 0 : 1, 0, 0, 0)
      if buildingOverlay {
        appendBucket(quad, texture: glyph.texture, buckets: &scratchOverlayGlyphBuckets, count: &scratchOverlayGlyphBucketCount)
      } else {
        appendBucket(quad, texture: glyph.texture, buckets: &scratchTextGlyphBuckets, count: &scratchTextGlyphBucketCount)
        if recordingRowCache {
          var relative = quad
          relative.rect.y -= currentRowY
          if let idx = currentRowGlyphRuns.firstIndex(where: { $0.texture === glyph.texture }) {
            currentRowGlyphRuns[idx].quads.append(relative)
          } else {
            currentRowGlyphRuns.append(CachedRowGlyphRun(texture: glyph.texture, allocation: glyph.allocation, quads: [relative]))
          }
        }
      }
    }
    scratchTextQuads.removeAll(keepingCapacity: true)
    scratchBackgrounds.removeAll(keepingCapacity: true)
    scratchDecorations.removeAll(keepingCapacity: true)
    let rowCacheContext = RowCacheContextKey(
      inset: request.inset, cellWidth: request.cellWidth, cellHeight: request.cellHeight,
      fontSize: request.fontSize, fontFamily: request.fontFamily, ligatures: request.ligatures,
      backingScale: request.backingScale, textVisible: request.textVisible,
      paletteKey: paletteKey, evictionGeneration: glyphResidency.evictionGeneration)
    var surfaceRowCache = rowCaches[surface.id] ?? SurfaceRowCache(context: rowCacheContext)
    if surfaceRowCache.context != rowCacheContext {
      surfaceRowCache.context = rowCacheContext
      surfaceRowCache.rows.removeAll(keepingCapacity: true)
    }
    var linkSegment = 0
    var selectionSegment = 0
    // Scaled text (OSC 66) is highlighted as a block, from any of its rows,
    // so a row near a highlight is drawn afresh, not from its cache.
    var highlightRows = Set(snap.selection.segments.map(\.row))
    highlightRows.formUnion(currentSearchRows.keys)
    highlightRows.formUnion(otherSearchRows.keys)
    if snap.cols > 0 {
      for range in request.linkUnderline where !range.isEmpty {
        highlightRows.formUnion((range.lowerBound / snap.cols)...((range.upperBound - 1) / snap.cols))
      }
    }
    for (r, row) in snap.rows.enumerated() {
        let currentSearch = currentSearchRows.isEmpty ? nil : currentSearchRows[r]
        let otherSearch = otherSearchRows.isEmpty ? nil : otherSearchRows[r]
        while selectionSegment < snap.selection.segments.count,
              snap.selection.segments[selectionSegment].row < r {
          selectionSegment += 1
        }
        let rowHasSelection = selectionSegment < snap.selection.segments.count
          && snap.selection.segments[selectionSegment].row == r
        let rowGridStart = r * snap.cols
        let rowGridEnd = rowGridStart + snap.cols
        while linkSegment < request.linkUnderline.count,
              request.linkUnderline[linkSegment].upperBound <= rowGridStart {
          linkSegment += 1
        }
        let rowHasLink = linkSegment < request.linkUnderline.count
          && request.linkUnderline[linkSegment].lowerBound < rowGridEnd
        let rowY = Float(request.inset + r * request.cellHeight)
        let canUseCache = row.id != 0 && currentSearch == nil && otherSearch == nil
          && !rowHasSelection && !rowHasLink
          && (highlightRows.isEmpty || !((r - 6)...(r + 6)).contains(where: highlightRows.contains))
        if canUseCache, let cached = surfaceRowCache.rows[row.id], cached.revision == row.revision {
          for var q in cached.backgrounds { q.rect.y += rowY; scratchBackgrounds.append(q) }
          for var q in cached.textQuads { q.rect.y += rowY; scratchTextQuads.append(q) }
          for var q in cached.decorations { q.rect.y += rowY; scratchDecorations.append(q) }
          for run in cached.glyphRuns {
            if let allocation = run.allocation { glyphResidency.pinAllocation(allocation) }
            appendBucketSlice(
              run.quads, yOffset: rowY, texture: run.texture,
              buckets: &scratchTextGlyphBuckets, count: &scratchTextGlyphBucketCount)
          }
          continue
        }
        let bgStart = scratchBackgrounds.count
        let textStart = scratchTextQuads.count
        let decStart = scratchDecorations.count
        recordingRowCache = canUseCache
        currentRowY = rowY
        if !currentRowGlyphRuns.isEmpty { currentRowGlyphRuns.removeAll(keepingCapacity: true) }
        var rowComplete = canUseCache
        // The column after the ligature run being drawn; its later cells
        // draw no glyph of their own.
        var ligatureEnd = 0
        for (c, cell) in row.cells.enumerated() {
          let x = request.inset + c * request.cellWidth
          let y = request.inset + r * request.cellHeight
          let colors = palette.resolve(cell.style)
          var fg = colors.foreground
          var bg = colors.background
          if let currentSearch, currentSearch.contains(where: { $0.start <= c && c < $0.end }) {
            bg = accentLinear
            fg = chromeBackgroundLinear
          } else if let otherSearch, otherSearch.contains(where: { $0.start <= c && c < $0.end }) {
            bg = selectionBackgroundLinear
            fg = selectionForegroundLinear
          }
          // A scaled character takes the highlight of any of its present cells
          // (matching both position in the block and character text).
          let block = highlightRows.isEmpty ? nil : cell.scale
          func scaledRunText(in cells: [CellSnapshot], at col: Int, scale: TextScale) -> String {
            var head = col
            while cells[head].text.isEmpty, head > 0, scale.column - (col - head) > 0,
                  cells[head - 1].scale == scale.at(column: scale.column - (col - head) - 1, row: scale.row) {
              head -= 1
            }
            return cells[head].text
          }
          if let block {
            let blockTop = r - block.row, blockLeft = c - block.column
            let rowLow = max(0, blockTop), rowHigh = min(snap.rows.count, blockTop + block.scale)
            let colLow = max(0, blockLeft), colHigh = min(snap.cols, blockLeft + block.columns)
            let myText = scaledRunText(in: row.cells, at: c, scale: block)
            func matchesSearch(_ rows: [Int: [SearchHighlight]]) -> Bool {
              for line in rowLow..<rowHigh {
                guard let segs = rows[line] else { continue }
                let rowCells = snap.rows[line].cells
                for seg in segs {
                  let lo = max(colLow, seg.start), hi = min(colHigh, seg.end)
                  if lo < hi {
                    for cc in lo..<hi where cc < rowCells.count {
                      let expected = block.at(column: cc - blockLeft, row: line - blockTop)
                      if rowCells[cc].scale == expected && scaledRunText(in: rowCells, at: cc, scale: expected) == myText {
                        return true
                      }
                    }
                  }
                }
              }
              return false
            }
            if matchesSearch(currentSearchRows) {
              bg = accentLinear
              fg = chromeBackgroundLinear
            } else if matchesSearch(otherSearchRows) {
              bg = selectionBackgroundLinear
              fg = selectionForegroundLinear
            }
          }
          while selectionSegment < snap.selection.segments.count {
            let segment = snap.selection.segments[selectionSegment]
            if segment.row < r || segment.row == r && segment.end <= c {
              selectionSegment += 1
            } else { break }
          }
          var selected = selectionSegment < snap.selection.segments.count
            && snap.selection.segments[selectionSegment].row == r
            && snap.selection.segments[selectionSegment].start <= c
          if !selected, let block {
            let blockTop = r - block.row, blockLeft = c - block.column
            let rowLow = max(0, blockTop), rowHigh = min(snap.rows.count, blockTop + block.scale)
            let colLow = max(0, blockLeft), colHigh = min(snap.cols, blockLeft + block.columns)
            let myText = scaledRunText(in: row.cells, at: c, scale: block)
            outer: for seg in snap.selection.segments where seg.row >= rowLow && seg.row < rowHigh {
              let rowCells = snap.rows[seg.row].cells
              let lo = max(colLow, seg.start), hi = min(colHigh, seg.end)
              if lo < hi {
                for cc in lo..<hi where cc < rowCells.count {
                  let expected = block.at(column: cc - blockLeft, row: seg.row - blockTop)
                  if rowCells[cc].scale == expected && scaledRunText(in: rowCells, at: cc, scale: expected) == myText {
                    selected = true
                    break outer
                  }
                }
              }
            }
          }
          if selected {
            bg = selectionBackgroundLinear
            fg = selectionForegroundLinear
          }
          if bg != baseBackground {
            scratchBackgrounds.append(
              Quad(
                rect: SIMD4(
                  Float(x), Float(y), Float(request.cellWidth), Float(request.cellHeight)),
                uv: .zero, color: bg))
          }
          if let scale = cell.scale {
            // Scaled text (OSC 66). Each horizontal run keeps the text in its
            // first cell and draws its own slice of the one enlarged glyph,
            // splitting on visual style changes so partial redraws with new
            // color/bold/italic render faithfully.
            func sameGlyphStyle(_ a: CellStyle, _ b: CellStyle) -> Bool {
              a.foreground == b.foreground && a.bold == b.bold && a.italic == b.italic
                && a.conceal == b.conceal && a.blink == b.blink && a.faint == b.faint && a.inverse == b.inverse
            }
            let visible = !cell.style.conceal && (!cell.style.blink || request.textVisible)
            let startsSlice = !cell.text.isEmpty || (c > 0 && scale.column > 0
              && row.cells[c - 1].scale == scale.at(column: scale.column - 1, row: scale.row)
              && !sameGlyphStyle(cell.style, row.cells[c - 1].style))
            if visible, startsSlice {
              let glyphText = !cell.text.isEmpty ? cell.text : scaledRunText(in: row.cells, at: c, scale: scale)
              if !glyphText.isEmpty {
                var cells = 1
                while scale.column + cells < scale.columns, c + cells < row.cells.count,
                      row.cells[c + cells].text.isEmpty,
                      row.cells[c + cells].scale == scale.at(column: scale.column + cells, row: scale.row),
                      sameGlyphStyle(row.cells[c + cells].style, cell.style) { cells += 1 }
                let blockWidth = request.cellWidth * scale.columns
                let blockHeight = request.cellHeight * scale.scale
                // The text is as wide as its characters at their size. Text
                // too wide for the block is drawn smaller, to fit it; smaller
                // text is then placed in the block.
                let advance = Float(TextScale.cells(of: glyphText) * request.cellWidth * scale.scale) * scale.fraction
                let fit = min(1, Float(blockWidth) / max(1, advance))
                let area = max(1, Int((Float(blockHeight) * scale.fraction).rounded()))
                let width = max(1, min(blockWidth, Int(advance.rounded())))
                let height = max(1, Int((Float(area) * fit).rounded()))
                let left = scale.horizontal == 1 ? blockWidth - width
                  : scale.horizontal == 2 ? (blockWidth - width) / 2 : 0
                let top = (scale.vertical == 1 ? blockHeight - area
                  : scale.vertical == 2 ? (blockHeight - area) / 2 : 0) + (area - height) / 2
                // The part of that box inside this slice's cells, in block pixels.
                let colLeft = scale.column * request.cellWidth
                let rowTop = scale.row * request.cellHeight
                let x0 = max(left, colLeft), x1 = min(left + width, colLeft + cells * request.cellWidth)
                let y0 = max(top, rowTop), y1 = min(top + height, rowTop + request.cellHeight)
                if x0 < x1, y0 < y1 {
                  switch glyph(
                    text: glyphText, width: width, height: height,
                    magnification: Float(scale.scale) * scale.fraction * fit, bold: cell.style.bold,
                    italic: cell.style.italic, pointSize: pointSize,
                    fontIdentity: cell.style.bold
                      ? (cell.style.italic ? boldItalicFontIdentity : boldFontIdentity)
                      : (cell.style.italic ? italicFontIdentity : fontIdentity),
                    request: request)
                  {
                  case .resident(let glyph):
                    let u = glyph.uv.z / Float(width), v = glyph.uv.w / Float(height)
                    appendGlyph(
                      Quad(
                        rect: SIMD4(Float(x - colLeft + x0), Float(y - rowTop + y0), Float(x1 - x0), Float(y1 - y0)),
                        uv: SIMD4(
                          glyph.uv.x + Float(x0 - left) * u, glyph.uv.y + Float(y0 - top) * v,
                          Float(x1 - x0) * u, Float(y1 - y0) * v),
                        color: glyph.kind == .color ? SIMD4(1, 1, 1, 1) : fg), glyph)
                  case .inFlight:
                    rowComplete = false
                    frameMissingGlyphs = true
                    RendererMetrics.recordInFlightGlyph()
                  case .unavailable:
                    rowComplete = false
                    frameMissingGlyphs = true
                    let span = request.cellWidth * cells
                    if scale.row == 0 { rect(x, y, span, 1, fg) }
                    if scale.row == scale.scale - 1 { rect(x, y + request.cellHeight - 1, span, 1, fg) }
                    rect(x, y, 1, request.cellHeight, fg)
                    rect(x + span - 1, y, 1, request.cellHeight, fg)
                    RendererMetrics.recordSubstituteGlyphFallback()
                  }
                }
              }
            }
            // Lines belong to the block and grow with it: under its last
            // row, over its first, and through its middle. Each is drawn by
            // the cells of the row it starts in.
            let blockHeight = request.cellHeight * scale.scale, blockY = y - scale.row * request.cellHeight
            let weight = request.backingScale * scale.scale
            let hovered: Bool = !request.linkUnderline.isEmpty && {
              let blockTop = r - scale.row, blockLeft = c - scale.column
              let rowLow = max(0, blockTop), rowHigh = min(snap.rows.count, blockTop + scale.scale)
              let colLow = max(0, blockLeft), colHigh = min(snap.cols, blockLeft + scale.columns)
              let myText = scaledRunText(in: row.cells, at: c, scale: scale)
              for line in rowLow..<rowHigh {
                let rowCells = snap.rows[line].cells
                for cc in colLow..<min(colHigh, rowCells.count) {
                  let expected = scale.at(column: cc - blockLeft, row: line - blockTop)
                  if rowCells[cc].scale == expected && scaledRunText(in: rowCells, at: cc, scale: expected) == myText {
                    let flat = line * snap.cols + cc
                    if request.linkUnderline.contains(where: { $0.contains(flat) }) { return true }
                  }
                }
              }
              return false
            }()
            if visible, cell.style.underline > 0 || hovered, scale.row == scale.scale - 1 {
              let color = hovered ? fg : colors.underline(matching: fg)
              UnderlineGeometry.forEach(kind: hovered ? 1 : cell.style.underline,
                x: c * request.cellWidth, width: request.cellWidth,
                height: blockHeight, scale: weight) { shape in
                decoration(x + shape.x, blockY + shape.y, shape.width, shape.height, color)
              }
            }
            if visible, cell.style.strike || cell.style.overline {
              let stroke = UnderlineGeometry.stroke(height: blockHeight, scale: weight)
              let middle = (blockHeight - stroke) / 2
              if cell.style.strike, scale.row == middle / request.cellHeight {
                decoration(x, blockY + middle, request.cellWidth, stroke, fg)
              }
              if cell.style.overline, scale.row == 0 { decoration(x, y, request.cellWidth, stroke, fg) }
            }
            continue
          }
          // A Kitty image placeholder shows its image, never a glyph of its own.
          let scalars = cell.text.unicodeScalars
          if let firstScalar = scalars.first, !cell.style.conceal && (!cell.style.blink || request.textVisible)
            && cell.kind != .continuation && firstScalar.value != KittyPlaceholder.character {
            let cells = cell.kind == .lead2 ? 2 : 1
            let singleBlock: UInt32
            if (firstScalar.value == 0x2580 || firstScalar.value == 0x2584 || firstScalar.value == 0x2588)
              && scalars.index(after: scalars.startIndex) == scalars.endIndex
            {
              singleBlock = firstScalar.value
            } else {
              singleBlock = 0
            }
            if singleBlock == 0x2580 {
              rect(x, y, request.cellWidth, request.cellHeight / 2, fg)
            } else if singleBlock == 0x2584 {
              rect(
                x, y + request.cellHeight / 2, request.cellWidth,
                request.cellHeight - request.cellHeight / 2, fg)
            } else if singleBlock == 0x2588 {
              rect(x, y, request.cellWidth, request.cellHeight, fg)
            } else if let shapes = GeometricGlyph.rectangles(
              text: cell.text, width: request.cellWidth * cells, height: request.cellHeight)
            {
              for shape in shapes {
                var tint = fg
                tint.w *= shape.coverage
                rect(x + shape.x, y + shape.y, shape.width, shape.height, tint)
              }
            } else { ligatureCell: do {
              if c < ligatureEnd { break ligatureCell }
              let cellFontIdentity = cell.style.bold
                ? (cell.style.italic ? boldItalicFontIdentity : boldFontIdentity)
                : (cell.style.italic ? italicFontIdentity : fontIdentity)
              if request.ligatures, cells == 1, TerminalFont.joinsLigatures(cell.text) {
                // A run of ligature characters in one style is shaped as one
                // glyph over its cells, so the font can join `->` or `!=`.
                var end = c + 1
                var run = cell.text
                while end < row.cells.count, end - c < 8, row.cells[end].style == cell.style,
                      TerminalFont.joinsLigatures(row.cells[end].text) {
                  run += row.cells[end].text
                  end += 1
                }
                if end - c > 1 {
                  switch glyph(
                    text: run, cells: end - c, bold: cell.style.bold, italic: cell.style.italic,
                    pointSize: pointSize, fontIdentity: cellFontIdentity, ligatures: true,
                    request: request)
                  {
                  case .resident(let glyph):
                    appendGlyph(
                      Quad(
                        rect: SIMD4(Float(x), Float(y), Float(glyph.width), Float(request.cellHeight)),
                        uv: glyph.uv, color: glyph.kind == .color ? SIMD4(1, 1, 1, 1) : fg), glyph)
                    ligatureEnd = end
                    break ligatureCell
                  case .inFlight:
                    rowComplete = false
                    frameMissingGlyphs = true
                    RendererMetrics.recordInFlightGlyph()
                    ligatureEnd = end
                    break ligatureCell
                  // Without room for the run, its cells are drawn one by one.
                  case .unavailable:
                    rowComplete = false
                    frameMissingGlyphs = true
                    break
                  }
                }
              }
              let displayText =
                firstScalar.value >= 0x0300 && nonBaseCharacters.contains(firstScalar)
                ? "◌" + cell.text : cell.text
              switch glyph(
                text: displayText, cells: cells, bold: cell.style.bold, italic: cell.style.italic,
                pointSize: pointSize, fontIdentity: cellFontIdentity, request: request)
              {
              case .resident(let glyph):
                appendGlyph(
                  Quad(
                    rect: SIMD4(Float(x), Float(y), Float(glyph.width), Float(request.cellHeight)),
                    uv: glyph.uv, color: glyph.kind == .color ? SIMD4(1, 1, 1, 1) : fg), glyph)
              case .inFlight:
                rowComplete = false
                frameMissingGlyphs = true
                RendererMetrics.recordInFlightGlyph()
              case .unavailable:
                rowComplete = false
                frameMissingGlyphs = true
                // Budget exhaustion must not turn terminal text into a blank
                // cell. This outline uses the already-bound solid texel and
                // allocates nothing, while preserving the cell span.
                let span = request.cellWidth * cells
                rect(x, y, span, 1, fg)
                rect(x, y + request.cellHeight - 1, span, 1, fg)
                rect(x, y, 1, request.cellHeight, fg)
                rect(x + span - 1, y, 1, request.cellHeight, fg)
                RendererMetrics.recordSubstituteGlyphFallback()
              }
            } }
            let gridIndex = r * snap.cols + c
            while linkSegment < request.linkUnderline.count,
              request.linkUnderline[linkSegment].upperBound <= gridIndex {
              linkSegment += 1
            }
            let linkHovered = linkSegment < request.linkUnderline.count
              && request.linkUnderline[linkSegment].contains(gridIndex)
            if cell.style.underline > 0 || linkHovered {
              let color = linkHovered ? fg : colors.underline(matching: fg)
              UnderlineGeometry.forEach(kind: linkHovered ? 1 : cell.style.underline,
                x: c * request.cellWidth, width: request.cellWidth * cells,
                height: request.cellHeight, scale: request.backingScale) { shape in
                decoration(x + shape.x, y + shape.y, shape.width, shape.height, color)
              }
            }
            if cell.style.strike || cell.style.overline {
              // The same line weight as an underline, on every display.
              let stroke = UnderlineGeometry.stroke(height: request.cellHeight, scale: request.backingScale)
              if cell.style.strike {
                decoration(x, y + (request.cellHeight - stroke) / 2, request.cellWidth * cells, stroke, fg)
              }
              if cell.style.overline { decoration(x, y, request.cellWidth * cells, stroke, fg) }
            }
          }
        }
        if rowComplete {
          var cachedBg: [Quad] = []
          if scratchBackgrounds.count > bgStart {
            cachedBg.reserveCapacity(scratchBackgrounds.count - bgStart)
            for i in bgStart..<scratchBackgrounds.count {
              var q = scratchBackgrounds[i]; q.rect.y -= rowY; cachedBg.append(q)
            }
          }
          var cachedText: [Quad] = []
          if scratchTextQuads.count > textStart {
            cachedText.reserveCapacity(scratchTextQuads.count - textStart)
            for i in textStart..<scratchTextQuads.count {
              var q = scratchTextQuads[i]; q.rect.y -= rowY; cachedText.append(q)
            }
          }
          var cachedDec: [Quad] = []
          if scratchDecorations.count > decStart {
            cachedDec.reserveCapacity(scratchDecorations.count - decStart)
            for i in decStart..<scratchDecorations.count {
              var q = scratchDecorations[i]; q.rect.y -= rowY; cachedDec.append(q)
            }
          }
          surfaceRowCache.rows[row.id] = CachedRow(
            revision: row.revision, backgrounds: cachedBg, textQuads: cachedText,
            decorations: cachedDec, glyphRuns: currentRowGlyphRuns)
        }
      }
    recordingRowCache = false
    if surfaceRowCache.rows.count > max(256, snap.rows.count * 2) {
      let visibleIDs = Set(snap.rows.map(\.id))
      surfaceRowCache.rows = surfaceRowCache.rows.filter { visibleIDs.contains($0.key) }
    }
    rowCaches[surface.id] = surfaceRowCache
    buildingOverlay = true
    scratchOverlayQuads.removeAll(keepingCapacity: true)
    if snap.cursor.visible && snap.following_tail && request.cursorVisible {
      // On scaled text the cursor covers the contiguous present cells of the
      // character under the cursor (whether complete or partial).
      var column = snap.cursor.col, row = snap.cursor.row, columns = 1, rows = 1
      if snap.rows.indices.contains(row), snap.rows[row].cells.indices.contains(column),
        let scale = snap.rows[row].cells[column].scale {
        let rowCells = snap.rows[row].cells
        var left = column
        while rowCells[left].text.isEmpty, left > 0, scale.column - (column - left) > 0,
              rowCells[left - 1].scale == scale.at(column: scale.column - (column - left) - 1, row: scale.row) {
          left -= 1
        }
        var right = column + 1
        while right < rowCells.count, scale.column + (right - column) < scale.columns,
              rowCells[right].text.isEmpty,
              rowCells[right].scale == scale.at(column: scale.column + (right - column), row: scale.row) {
          right += 1
        }
        let myText = rowCells[left].text
        func runText(in cells: [CellSnapshot], at col: Int, scale: TextScale) -> String {
          var head = col
          while cells[head].text.isEmpty, head > 0, scale.column - (col - head) > 0,
                cells[head - 1].scale == scale.at(column: scale.column - (col - head) - 1, row: scale.row) {
            head -= 1
          }
          return cells[head].text
        }
        var top = row
        while top > 0, scale.row - (row - top) > 0 {
          let above = snap.rows[top - 1].cells
          let expected = scale.at(column: scale.column, row: scale.row - (row - top) - 1)
          guard column < above.count, above[column].scale == expected,
                runText(in: above, at: column, scale: expected) == myText else { break }
          top -= 1
        }
        var bottom = row + 1
        while bottom < snap.rows.count, scale.row + (bottom - row) < scale.scale {
          let below = snap.rows[bottom].cells
          let expected = scale.at(column: scale.column, row: scale.row + (bottom - row))
          guard column < below.count, below[column].scale == expected,
                runText(in: below, at: column, scale: expected) == myText else { break }
          bottom += 1
        }
        column = left
        columns = right - left
        row = top
        rows = bottom - top
      }
      let x = request.inset + column * request.cellWidth
      let y = request.inset + row * request.cellHeight
      let width = columns * request.cellWidth, height = rows * request.cellHeight
      let tint =
        request.focused
        ? TerminalTheme.linear(snap.cursor_color ?? request.colors.cursor, alpha: 0.65)
        : TerminalTheme.linear(chrome.muted, alpha: 0.25)
      switch request.cursorShape ?? snap.cursor.shape {
      case 3, 4: rect(x, y + height - 2, width, 2, tint)
      case 5, 6: rect(x, y, 2, height, tint)
      default: rect(x, y, width, height, tint)
      }
    }
    if let preedit = request.preedit {
      for span in preedit.spans {
        let x = request.inset + span.column * request.cellWidth
        let y = request.inset + span.row * request.cellHeight
        rect(x, y, request.cellWidth * span.cells, request.cellHeight,
          TerminalTheme.linear(span.selected ? chrome.accent : chrome.raised))
        switch glyph(
          text: span.text, cells: span.cells, bold: false, italic: false,
          pointSize: pointSize, fontIdentity: fontIdentity, request: request)
        {
        case .resident(let glyph):
          appendGlyph(Quad(rect: SIMD4(Float(x), Float(y), Float(glyph.width), Float(request.cellHeight)),
            uv: glyph.uv, color: glyph.kind == .color ? SIMD4(1, 1, 1, 1)
              : TerminalTheme.linear(span.selected ? chrome.background : chrome.text)), glyph)
        case .inFlight:
          frameMissingGlyphs = true
          RendererMetrics.recordInFlightGlyph()
        case .unavailable:
          frameMissingGlyphs = true
          let tint = TerminalTheme.linear(chrome.text)
          rect(x, y, span.cells * request.cellWidth, 1, tint)
          rect(x, y + request.cellHeight - 1, span.cells * request.cellWidth, 1, tint)
          rect(x, y, 1, request.cellHeight, tint)
          rect(x + span.cells * request.cellWidth - 1, y, 1, request.cellHeight, tint)
          RendererMetrics.recordSubstituteGlyphFallback()
        }
        if span.underlineStyle != 0 {
          let thickness = span.selected ? max(1, request.backingScale * 2) : max(1, request.backingScale)
          rect(x, y + request.cellHeight - thickness, span.cells * request.cellWidth, thickness,
            TerminalTheme.linear(chrome.accent))
        }
      }
      rect(request.inset + preedit.caret.column * request.cellWidth,
        request.inset + preedit.caret.row * request.cellHeight, max(1, request.backingScale),
        request.cellHeight, TerminalTheme.linear(chrome.text))
    }
    if !imageTextures.isEmpty {
      if snap.images.isEmpty {
        imageTextures = imageTextures.filter { $0.key.surface != surface.id }
      } else {
        let imageKeys = Set(snap.images.map { $0.key })
        imageTextures = imageTextures.filter {
          $0.key.surface != surface.id || imageKeys.contains($0.key.image)
        }
      }
    }
    for placement in snap.images where imageTextures[
      SurfaceImageKey(surface: surface.id, image: placement.key)
    ] == nil {
      guard let pixels = snap.imagePixels[placement.key],
        pixels.data.count == placement.width * placement.height * 4
      else { continue }
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba8Unorm_srgb, width: placement.width, height: placement.height,
        mipmapped: false)
      descriptor.storageMode = TextureStorage.mode(for: device)
      descriptor.usage = .shaderRead
      if let texture = device.makeTexture(descriptor: descriptor) {
        pixels.data.withUnsafeBytes {
          texture.replace(
            region: MTLRegionMake2D(0, 0, placement.width, placement.height), mipmapLevel: 0,
            withBytes: $0.baseAddress!, bytesPerRow: placement.width * 4)
        }
        imageTextures[SurfaceImageKey(surface: surface.id, image: placement.key)] = texture
      }
    }
    let preparationMs = Double(DispatchTime.now().uptimeNanoseconds - preparationStart) / 1_000_000
    guard let command = commands.makeCommandBuffer() else { return .failed }
    let drawableWidth = texture.width
    let drawableHeight = texture.height
    let matchesRequest = RendererMetrics.recordDrawable(
      requestWidth: request.width, requestHeight: request.height,
      drawableWidth: drawableWidth, drawableHeight: drawableHeight)
    // The drawable was supplied for a different viewport size than this
    // request. Drop it and wait for a new request with the current size.
    // This does not synchronize layer geometry with drawable presentation.
    guard matchesRequest else {
      RendererMetrics.recordStaleFrameDrop()
      FrameLog.dropped(surface.number, requested: (request.width, request.height), drawable: (drawableWidth, drawableHeight))
      return .staleDrawable
    }
    let clipWidth = min(drawableWidth - request.inset, snap.cols * request.cellWidth)
    let clipHeight = min(drawableHeight - request.inset, (request.viewportRows ?? snap.rows.count) * request.cellHeight + max(0, request.viewportOverscanPixels))
    guard request.inset >= 0, clipWidth > 0, clipHeight > 0 else { return .failed }
    command.label = "Terminal frame \(submissions) revision \(snap.revision)"
    let descriptor = MTLRenderPassDescriptor()
    descriptor.colorAttachments[0].texture = texture
    descriptor.colorAttachments[0].loadAction = .clear
    descriptor.colorAttachments[0].storeAction = .store
    descriptor.colorAttachments[0].clearColor = MTLClearColor(
      red: Double(baseBackground.x), green: Double(baseBackground.y),
      blue: Double(baseBackground.z), alpha: 1)
    guard let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else {
      return .failed
    }
    var activePipeline: MTLRenderPipelineState?
    func usePipeline(_ state: MTLRenderPipelineState) {
      guard activePipeline !== state else { return }
      encoder.setRenderPipelineState(state)
      activePipeline = state
    }
    var extent = SIMD2<Float>(Float(drawableWidth), Float(drawableHeight))
    encoder.setVertexBytes(&extent, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
    // Every quad of the frame goes into one buffer, taken from the frame
    // buffers and returned when the GPU has finished the frame. Each image is
    // drawn in exactly one of the three image passes.
    var textGlyphQuadCount = 0
    for i in 0..<scratchTextGlyphBucketCount { textGlyphQuadCount += scratchTextGlyphBuckets[i].quads.count }
    var overlayGlyphQuadCount = 0
    for i in 0..<scratchOverlayGlyphBucketCount { overlayGlyphQuadCount += scratchOverlayGlyphBuckets[i].quads.count }
    let frameQuadCount =
      scratchBackgrounds.count + scratchTextQuads.count + textGlyphQuadCount
      + scratchDecorations.count
      + scratchOverlayQuads.count + overlayGlyphQuadCount + snap.images.count
    let frameQuads = takeQuadBuffer(bytes: MemoryLayout<Quad>.stride * frameQuadCount)
    var frameQuadOffset = 0
    func drawQuads(_ items: [Quad], texture: MTLTexture?, state: MTLRenderPipelineState) {
      guard !items.isEmpty else { return }
      let length = MemoryLayout<Quad>.stride * items.count
      guard let frameQuads, frameQuadOffset + length <= frameQuads.length else {
        RendererMetrics.recordQuadBufferDrop(items.count)
        return
      }
      let destination = frameQuads.contents() + frameQuadOffset
      let scrollOffset = request.scrollOffsetPixels
      if scrollOffset == 0 {
        items.withUnsafeBytes { destination.copyMemory(from: $0.baseAddress!, byteCount: length) }
      } else {
        let typed = destination.bindMemory(to: Quad.self, capacity: items.count)
        for i in items.indices {
          var item = items[i]
          item.rect.y += scrollOffset
          typed[i] = item
        }
      }
      usePipeline(state)
      encoder.setVertexBuffer(frameQuads, offset: frameQuadOffset, index: 0)
      if let texture { encoder.setFragmentTexture(texture, index: 0) }
      encoder.drawPrimitives(
        type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: items.count)
      frameQuadOffset += length
    }
    func drawGlyphBuckets(_ buckets: [GlyphTextureBucket], count: Int) {
      for i in 0..<count {
        guard let texture = buckets[i].texture else { continue }
        drawQuads(buckets[i].quads, texture: texture, state: pipeline)
      }
    }
    func drawQuad(_ item: Quad, texture: MTLTexture, state: MTLRenderPipelineState) {
      let length = MemoryLayout<Quad>.stride
      guard let frameQuads, frameQuadOffset + length <= frameQuads.length else {
        RendererMetrics.recordQuadBufferDrop(1)
        return
      }
      var adjusted = item
      adjusted.rect.y += request.scrollOffsetPixels
      (frameQuads.contents() + frameQuadOffset).storeBytes(of: adjusted, as: Quad.self)
      usePipeline(state)
      encoder.setVertexBuffer(frameQuads, offset: frameQuadOffset, index: 0)
      encoder.setFragmentTexture(texture, index: 0)
      encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
      frameQuadOffset += length
    }
    func drawImages(_ accepts: (Int) -> Bool) {
      for p in snap.images where accepts(p.z) {
        guard let texture = imageTextures[SurfaceImageKey(surface: surface.id, image: p.key)] else {
          continue
        }
        let sourceW = Float(p.source[2])
        let sourceH = Float(p.source[3])
        let boxW = p.extent.map { Float($0[0]) } ?? (p.natural ? sourceW : Float(p.columns * request.cellWidth - p.offset[0]))
        let boxH = p.extent.map { Float($0[1]) } ?? (p.natural ? sourceH : Float(p.rows * request.cellHeight - p.offset[1]))
        let factor = min(boxW / sourceW, boxH / sourceH)
        let width = p.stretch == true ? boxW : sourceW * factor
        let height = p.stretch == true ? boxH : sourceH * factor
        let x = Float(request.inset + p.col * request.cellWidth + p.offset[0]) + (boxW - width) / 2
        let y =
          Float(request.inset + p.row * request.cellHeight + p.offset[1]) + (boxH - height) / 2
        let quad = Quad(
          rect: SIMD4(x, y, width, height),
          uv: SIMD4(
            Float(p.source[0]) / Float(p.width), Float(p.source[1]) / Float(p.height),
            sourceW / Float(p.width), sourceH / Float(p.height)), color: SIMD4(1, 1, 1, 1))
        drawQuad(quad, texture: texture, state: imagePipeline)
      }
    }
    encoder.setScissorRect(MTLScissorRect(x: request.inset, y: request.inset, width: clipWidth, height: clipHeight))
    drawImages { $0 < -1_073_741_824 }
    drawQuads(scratchBackgrounds, texture: nil, state: solidPipeline)
    drawImages { $0 < 0 && $0 >= -1_073_741_824 }
    drawQuads(scratchTextQuads, texture: nil, state: solidPipeline)
    drawGlyphBuckets(scratchTextGlyphBuckets, count: scratchTextGlyphBucketCount)
    // Glyph descenders and antialias coverage can overlap decorations. Draw
    // the requested solid ink after every glyph representation so its color
    // and shape do not depend on font coverage or asynchronous residency.
    drawQuads(scratchDecorations, texture: nil, state: solidPipeline)
    drawImages { $0 >= 0 }
    drawQuads(scratchOverlayQuads, texture: nil, state: solidPipeline)
    drawGlyphBuckets(scratchOverlayGlyphBuckets, count: scratchOverlayGlyphBucketCount)
    encoder.endEncoding()
    RendererMetrics.recordPresentation(
      requestWidth: request.width, requestHeight: request.height,
      drawableWidth: drawableWidth, drawableHeight: drawableHeight)
    let presentedFrameID: UInt64?
    if let drawable {
      surfacesLock.lock()
      nextPresentedFrameID &+= 1
      let frameID = nextPresentedFrameID
      if var state = surfaces[surface.id] {
        state.presentation.submitted(frameID)
        surfaces[surface.id] = state
      }
      surfacesLock.unlock()
      presentedFrameID = frameID
      drawable.addPresentedHandler { [weak self, surface] _ in
        self?.presented(surface: surface, frameID: frameID)
      }
      FrameLog.follow(drawable, surface: surface.number, requested: request.requested)
      command.present(drawable)
    } else {
      presentedFrameID = nil
    }
    #if os(macOS)
    if completion != nil, texture.storageMode == .managed, let blit = command.makeBlitCommandEncoder() {
      blit.synchronize(resource: texture)
      blit.endEncoding()
    }
    #endif
    let isPresented = drawable != nil
    let hadMissingGlyphs = frameMissingGlyphs
    let completedRevision = snap.revision
    if isPresented {
      surfacesLock.lock()
      if var state = surfaces[surface.id] {
        state.missingGlyphs = hadMissingGlyphs
        surfaces[surface.id] = state
      }
      surfacesLock.unlock()
    }
    glyphResidency.finishFrameDemand()
    glyphResidency.submitted()
    RendererMetrics.recordResidency(glyphResidency.diagnostics())
    residencySubmitted = true
    command.addCompletedHandler { [weak self, surface, frameQuads] command in
      guard let self else { return }
      self.executor.async {
        if let frameQuads { self.returnQuadBuffer(frameQuads) }
        RendererMetrics.completeGlyphFrame(revision: completedRevision)
        self.glyphResidency.completedSubmission()
        if isPresented {
          self.completed(
            surface: surface, generation: generation, revision: completedRevision,
            presentedFrameID: presentedFrameID, command: command)
        } else {
          self.offscreenCompleted(surface: surface)
        }
        completion?(command.error == nil, hadMissingGlyphs)
      }
    }
    command.commit()
    submissions += 1
    RendererMetrics.record(preparationMs: preparationMs)
    FrameLog.drew(surface.number, preparationMs: preparationMs, atlasBytes: glyphResidency.diagnostics().residentBytes,
      images: snap.images.count)
    return .submitted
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

