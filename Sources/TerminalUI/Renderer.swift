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

struct RenderRequest {
  let snapshot: TerminalSnapshot
  let width: Int
  let height: Int
  let inset: Int
  let cellWidth: Int
  let cellHeight: Int
  let fontSize: CGFloat
  let focused: Bool
  let marked: String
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
}
private struct Quad {
  var rect: SIMD4<Float>
  var uv: SIMD4<Float>
  var color: SIMD4<Float>
  // x == 0 denotes R8 coverage, x == 1 denotes premultiplied linear RGBA.
  var material: SIMD4<Float> = SIMD4(1, 0, 0, 0)
}
// Transitional drawing record. Residency owns admission and texture lifetime;
// frame assembly retains only this resolved lease shape.
struct GlyphKey: Hashable {
  let text: String
  let cells: Int
  let bold: Bool
  let italic: Bool
  let width: Int
  let height: Int
  let pointSize: Int
  let fontIdentity: String
  var ligatures = false
}
struct Glyph {
  let uv: SIMD4<Float>
  let width: Int
  let atlasPage: Int?
  let texture: MTLTexture?
  let kind: GlyphLease.Kind
  let heap: MTLHeap?
  let legacyID: UUID?
}
private struct SurfaceImageKey: Hashable {
  let surface: UUID
  let image: ImageKey
}

// The application owns rendering, rather than every terminal pane owning a
// command queue and glyph cache. A pane receives only an opaque surface lease.
// Rendering state, GPU submissions, and (eventually) glyph residency therefore
// have one place to enforce lifetime and process-wide resource rules.
public final class TerminalRendering: @unchecked Sendable {
  final class SurfaceLease: @unchecked Sendable {
    fileprivate let id = UUID()
    private let completionLock = NSLock()
    private var completedSnapshotRevision: UInt64 = 0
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
    let displayLink: SurfaceDisplayLink
    var latest: RenderRequest?
    var lastRendered: RenderRequest?
    var generation: UInt64 = 0
    var awaitingDrawable = false
    var pendingDrawable: CAMetalDrawable?
    var rendering = false
    var targetTimestamp: CFTimeInterval = 0
    var targetPresentationTimestamp: CFTimeInterval = 0
    var failure = RendererFailureGate()
  }
  private struct Submission {
    let request: RenderRequest
    let drawable: CAMetalDrawable
    let surface: SurfaceLease
    let generation: UInt64
  }
  // CAMetalDisplayLink supplies a drawable in its update callback, avoiding a
  // blocking nextDrawable call. This object lives on the main run loop; it
  // never encodes Metal work itself.
  private final class SurfaceDisplayLink: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    private weak var rendering: TerminalRendering?
    private let lease: SurfaceLease
    private var link: CAMetalDisplayLink?
    private weak var layer: CAMetalLayer?
    private var invalidated = false
    // The link does not fire until the window server has put the layer on
    // screen, some 30 ms after a new window is ordered in. The surface's first
    // frame takes its drawable from the layer directly instead of waiting.
    private var suppliedFirstDrawable = false
    init(rendering: TerminalRendering, lease: SurfaceLease, layer: CAMetalLayer) {
      self.rendering = rendering
      self.lease = lease
      self.layer = layer
      super.init()
    }
    /// Main thread. The link is made on first need: while one is attached,
    /// the layer hands out no drawables of its own.
    private func activeLink() -> CAMetalDisplayLink? {
      if let link { return link }
      guard let layer else { return nil }
      let created = CAMetalDisplayLink(metalLayer: layer)
      created.delegate = self
      created.add(to: .main, forMode: .common)
      created.isPaused = true
      link = created
      return created
    }
    func requestFrame() {
      let resume: @Sendable () -> Void = { [weak self] in
        guard let self, !self.invalidated else { return }
        if !self.suppliedFirstDrawable {
          self.suppliedFirstDrawable = true
          if let layer = self.layer, layer.drawableSize.width > 0, let drawable = layer.nextDrawable() {
            let now = CACurrentMediaTime()
            self.rendering?.received(drawable: drawable, target: now, presentationTarget: now, surface: self.lease)
            return
          }
        }
        self.activeLink()?.isPaused = false
      }
      if Thread.isMainThread { resume() }
      else { DispatchQueue.main.async(execute: resume) }
    }
    func invalidate() {
      let stop: @Sendable () -> Void = { [self] in
        guard !invalidated else { return }
        self.invalidated = true
        self.link?.isPaused = true
        self.link?.invalidate()
      }
      if Thread.isMainThread { stop() }
      else { DispatchQueue.main.async(execute: stop) }
    }
    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
      guard link === self.link, !invalidated else { return }
      // Demand-paused: each accepted update hands one drawable to the owner.
      // A newer request can re-arm the link after this callback returns.
      link.isPaused = true
      rendering?.received(
        drawable: update.drawable, target: update.targetTimestamp,
        presentationTarget: update.targetPresentationTimestamp, surface: lease)
    }
  }
  let device: MTLDevice
  private let commands: MTLCommandQueue
  private let pipeline: MTLRenderPipelineState
  private let imagePipeline: MTLRenderPipelineState
  private var imageTextures: [SurfaceImageKey: MTLTexture] = [:]
  // All Metal encoding and all shared residency mutation happen here. A
  // demand-paused CAMetalDisplayLink provides already-available drawables.
  let executor = DispatchQueue(label: "no.helgesverre.terminal.render", qos: .userInteractive)
  private let surfacesLock = NSLock()
  private var surfaces: [UUID: SurfaceState] = [:]
  // Ready drawables are admitted FIFO. A nonresponsive/off-display surface has
  // no queue entry and therefore cannot gate a healthy surface.
  private var readySurfaces: [UUID] = []
  private var readySet: Set<UUID> = []
  private var drainScheduled = false
  private var gpuBusy = false
  let glyphResidency: GlyphResidency
  var atlases: [MTLTexture] = []
  var atlasHeaps: [MTLHeap] = []
  var glyphs: [GlyphKey: Glyph] = [:]
  var atlasX: [Int] = []
  var atlasY: [Int] = []
  var shelves: [Int] = []
  var frameAtlasPages: Set<Int> = []
  var directGlyphBytes = 0
  var directGlyphCount = 0
  var directGlyphExhausted = false
  var replacementGlyph: Glyph?
  let atlasSize: Int
  let atlasPages: Int
  let directGlyphBudget: Int
  let directGlyphLimit: Int
  var metrics = SIMD2<Int>(0, 0)
  var fontSize: CGFloat = 0
  var fontFamily: String?
  var font: CTFont
  var boldFont: CTFont
  var italicFont: CTFont
  var boldItalicFont: CTFont
  var fontIdentity: String
  var boldFontIdentity: String
  var italicFontIdentity: String
  var boldItalicFontIdentity: String
  private struct PaletteCacheKey: Equatable {
    let palette: [[Int]]
    let defaultFg: [Int]
    let defaultBg: [Int]
    let reverseVideo: Bool
  }
  private var cachedPalette: (key: PaletteCacheKey, value: CellPalette)?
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
  private var scratchTextGlyphQuads: [[Quad]] = []
  private var scratchTextDirectGlyphQuads: [(quad: Quad, texture: MTLTexture, heap: MTLHeap?, legacyID: UUID?)] = []
  private var scratchOverlayQuads: [Quad] = []
  private var scratchOverlayGlyphQuads: [[Quad]] = []
  private var scratchOverlayDirectGlyphQuads: [(quad: Quad, texture: MTLTexture, heap: MTLHeap?, legacyID: UUID?)] = []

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
    let pressureSmoke = RenderingDiagnostics.atlasPressure
    let fallbackBudgetSmoke = RenderingDiagnostics.atlasFallbackBudget
    atlasSize = pressureSmoke ? 128 : 2048
    atlasPages = pressureSmoke ? 4 : 2
    directGlyphBudget = fallbackBudgetSmoke ? 0 : 8 * 1024 * 1024
    directGlyphLimit = fallbackBudgetSmoke ? 0 : 1024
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
    descriptor.fragmentFunction = library.makeFunction(name: "terminal_image_fragment")
    imagePipeline = try gpu.makeRenderPipelineState(descriptor: descriptor)
    let legacyDescriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: atlasSize, height: atlasSize, mipmapped: false)
    legacyDescriptor.storageMode = TextureStorage.mode(for: device); legacyDescriptor.usage = .shaderRead
    // The denial smoke leaves room for exactly the legacy solid texel atlas
    // that keeps allocation-free outlines visible.  It deliberately leaves
    // no native mask/direct heap capacity, so its result is a real global
    // budget denial rather than a legacy-atlas initialization failure.
    let sharedBudget = fallbackBudgetSmoke
      ? GlyphResidency.heapCapacity(device: gpu, descriptor: legacyDescriptor)
      : 64 * 1024 * 1024
    glyphResidency = GlyphResidency(device: gpu, owner: executor, budget: sharedBudget) {}
    font = TerminalFont.core(size: 14)
    boldFont = font
    italicFont = font
    boldItalicFont = font
    fontIdentity = CTFontCopyPostScriptName(font) as String
    boldFontIdentity = fontIdentity
    italicFontIdentity = fontIdentity
    boldItalicFontIdentity = fontIdentity
    guard appendAtlasPage() != nil else { throw RendererError.noMemory }
    resetAtlas()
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
    let displayLink = SurfaceDisplayLink(rendering: self, lease: lease, layer: layer)
    surfacesLock.lock()
    surfaces[lease.id] = SurfaceState(lease: lease, layer: layer, displayLink: displayLink)
    surfacesLock.unlock()
    return lease
  }
  func detach(_ lease: SurfaceLease) {
    precondition(Thread.isMainThread)
    surfacesLock.lock()
    let surface = surfaces.removeValue(forKey: lease.id)
    readySet.remove(lease.id)
    readySurfaces.removeAll { $0 == lease.id }
    surfacesLock.unlock()
    surface?.displayLink.invalidate()
    executor.async { [weak self] in
      self?.imageTextures = self?.imageTextures.filter { $0.key.surface != lease.id } ?? [:]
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
    var displayLinks: [SurfaceDisplayLink] = []
    surfacesLock.lock()
    if var surface = surfaces[lease.id] {
      surface.latest = value
      surface.generation &+= 1
      surface.failure.requested()
      surfaces[lease.id] = surface
      if surface.pendingDrawable != nil { enqueueReadyLocked(lease.id) }
      displayLinks = armEligibleSurfacesLocked()
    }
    surfacesLock.unlock()
    displayLinks.forEach { $0.requestFrame() }
    scheduleDrain()
  }
  private func beginDisplayLinkLocked(_ surface: SurfaceState) -> SurfaceDisplayLink? {
    guard !surface.failure.blocked, !surface.awaitingDrawable, surface.pendingDrawable == nil, !surface.rendering,
      surface.latest != nil
    else {
      return nil
    }
    var updated = surface
    updated.awaitingDrawable = true
    surfaces[surface.lease.id] = updated
    return surface.displayLink
  }
  private func armEligibleSurfacesLocked() -> [SurfaceDisplayLink] {
    Array(surfaces.values).compactMap { beginDisplayLinkLocked($0) }
  }
  private func enqueueReadyLocked(_ id: UUID) {
    guard readySet.insert(id).inserted else { return }
    readySurfaces.append(id)
  }
  private func nextSubmissionLocked() -> Submission? {
    guard !gpuBusy else { return nil }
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
      return Submission(request: request, drawable: drawable, surface: surface.lease, generation: generation)
    }
    return nil
  }
  private func submit(_ submission: Submission?) {
    guard let submission else { return }
    let outcome = draw(
      submission.request, texture: submission.drawable.texture, drawable: submission.drawable, surface: submission.surface,
      generation: submission.generation)
    if outcome != .submitted {
      finishedWithoutSubmission(
        surface: submission.surface, generation: submission.generation, failed: outcome == .failed)
    }
  }
  private func drainReady() {
    var displayLinks: [SurfaceDisplayLink] = []
    surfacesLock.lock()
    drainScheduled = false
    displayLinks = armEligibleSurfacesLocked()
    let submission = nextSubmissionLocked()
    surfacesLock.unlock()
    displayLinks.forEach { $0.requestFrame() }
    submit(submission)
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
  // Raster completion has no surface-local ownership.  It wakes the same
  // fair scheduler that accepts display-link drawables; a newer snapshot will
  // therefore present the resident glyph without a worker-side UI call.
  func redisplayAfterGlyphReady() {
    var displayLinks: [SurfaceDisplayLink] = []
    surfacesLock.lock()
    for id in surfaces.keys {
      guard var surface = surfaces[id],
        let previous = surface.lastRendered
      else { continue }
      // A result can arrive while this surface's fallback frame is in flight.
      // Bump the demand generation even when latest is already nonnil, so that
      // completion cannot clear the replacement request as if it were old.
      if surface.latest == nil { surface.latest = previous }
      surface.generation &+= 1
      surfaces[id] = surface
    }
    displayLinks = armEligibleSurfacesLocked()
    surfacesLock.unlock()
    displayLinks.forEach { $0.requestFrame() }
    scheduleDrain()
  }
  // The display-link callback can arrive on the main run loop. Keep it tiny:
  // ownership validation and Metal encoding remain serialized on executor.
  fileprivate func received(
    drawable: CAMetalDrawable, target: CFTimeInterval, presentationTarget: CFTimeInterval,
    surface lease: SurfaceLease
  ) {
    executor.async { [weak self, lease] in
      self?.accept(
        drawable: drawable, target: target, presentationTarget: presentationTarget, surface: lease)
    }
  }
  private func accept(
    drawable: CAMetalDrawable, target: CFTimeInterval, presentationTarget: CFTimeInterval,
    surface lease: SurfaceLease
  ) {
    var displayLinks: [SurfaceDisplayLink] = []
    var submission: Submission?
    surfacesLock.lock()
    guard var surface = surfaces[lease.id] else {
      surfacesLock.unlock()
      return
    }
    // Pausing a display link does not cancel a callback already enqueued by
    // Core Animation. Only the callback matching our outstanding demand may
    // retain a drawable; all late/duplicate updates are released immediately.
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
    displayLinks = armEligibleSurfacesLocked()
    submission = nextSubmissionLocked()
    surfacesLock.unlock()
    displayLinks.forEach { $0.requestFrame() }
    submit(submission)
  }
  /// A failed frame quiesces the surface until the view asks again. A frame
  /// dropped for a stale drawable leaves the request pending, so the display
  /// link supplies a drawable of the current size and the frame is retried.
  private func finishedWithoutSubmission(surface lease: SurfaceLease, generation: UInt64, failed: Bool) {
    surfacesLock.lock()
    if var surface = surfaces[lease.id] {
      surface.rendering = false
      surface.failure.finished(failed ? .failed : .staleDrawable,
        submittedGeneration: generation, currentGeneration: surface.generation)
      surfaces[lease.id] = surface
    }
    gpuBusy = false
    let displayLinks = armEligibleSurfacesLocked()
    let submission = nextSubmissionLocked()
    surfacesLock.unlock()
    displayLinks.forEach { $0.requestFrame() }
    submit(submission)
  }
  private func completed(
    surface lease: SurfaceLease, generation: UInt64, revision: UInt64, command: MTLCommandBuffer
  ) {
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
        surface.failure.failed(submittedGeneration: generation, currentGeneration: surface.generation)
      }
      surfaces[lease.id] = surface
    }
    gpuBusy = false
    let displayLinks = armEligibleSurfacesLocked()
    let submission = nextSubmissionLocked()
    surfacesLock.unlock()
    displayLinks.forEach { $0.requestFrame() }
    submit(submission)
  }
  struct PrewarmKey: Hashable { let cellWidth: Int; let cellHeight: Int; let fontSize: CGFloat; let family: String? }
  var prewarmed: Set<PrewarmKey> = []
  private func draw(
    _ request: RenderRequest, texture: MTLTexture, drawable: CAMetalDrawable?, surface: SurfaceLease,
    generation: UInt64, completion: (@Sendable (Bool) -> Void)? = nil
  ) -> DrawOutcome {
    guard request.width > 0, request.height > 0 else { return .failed }
    glyphResidency.beginFrame(surface: surface.id)
    var residencySubmitted = false
    var frameLegacyIDs: Set<UUID> = []
    defer {
      // Release direct-glyph texture/heap references immediately while keeping
      // array capacities warm for the next frame.
      scratchTextDirectGlyphQuads.removeAll(keepingCapacity: true)
      scratchOverlayDirectGlyphQuads.removeAll(keepingCapacity: true)
      if !residencySubmitted {
        glyphResidency.abandonedPreparedFrame()
        frameLegacyIDs.forEach { glyphResidency.releaseLegacyTexture($0) }
      }
    }
    if metrics != SIMD2(request.cellWidth, request.cellHeight) || fontSize != request.fontSize
      || fontFamily != request.fontFamily {
      metrics = SIMD2(request.cellWidth, request.cellHeight)
      fontSize = request.fontSize
      fontFamily = request.fontFamily
      font = TerminalFont.core(size: fontSize, family: fontFamily)
      boldFont = TerminalFont.core(size: fontSize, bold: true, family: fontFamily)
      italicFont = TerminalFont.core(size: fontSize, italic: true, family: fontFamily)
      boldItalicFont = TerminalFont.core(size: fontSize, bold: true, italic: true, family: fontFamily)
      fontIdentity = CTFontCopyPostScriptName(font) as String
      boldFontIdentity = CTFontCopyPostScriptName(boldFont) as String
      italicFontIdentity = CTFontCopyPostScriptName(italicFont) as String
      boldItalicFontIdentity = CTFontCopyPostScriptName(boldItalicFont) as String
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
    let whiteUV = SIMD4<Float>(0.5 / Float(atlasSize), 0.5 / Float(atlasSize), 0, 0)
    var buildingOverlay = false
    func clearGlyphQuads(_ pages: inout [[Quad]]) {
      if pages.count < atlases.count {
        pages.reserveCapacity(atlases.count)
        while pages.count < atlases.count { pages.append([]) }
      } else if pages.count > atlases.count {
        pages.removeLast(pages.count - atlases.count)
      }
      for i in pages.indices {
        pages[i].removeAll(keepingCapacity: true)
      }
    }
    func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: SIMD4<Float>) {
      let quad = Quad(rect: SIMD4(Float(x), Float(y), Float(w), Float(h)), uv: whiteUV, color: color)
      if buildingOverlay { scratchOverlayQuads.append(quad) }
      else { scratchTextQuads.append(quad) }
    }
    func decoration(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: SIMD4<Float>) {
      scratchDecorations.append(
        Quad(rect: SIMD4(Float(x), Float(y), Float(w), Float(h)), uv: whiteUV, color: color))
    }
    func appendGlyph(_ quad: Quad, _ glyph: Glyph) {
      var quad = quad
      quad.material = SIMD4(glyph.kind == .mask ? 0 : 1, 0, 0, 0)
      if let page = glyph.atlasPage {
        if buildingOverlay {
          while scratchOverlayGlyphQuads.count <= page { scratchOverlayGlyphQuads.append([]) }
          scratchOverlayGlyphQuads[page].append(quad)
        } else {
          while scratchTextGlyphQuads.count <= page { scratchTextGlyphQuads.append([]) }
          scratchTextGlyphQuads[page].append(quad)
        }
      } else if let texture = glyph.texture {
        if buildingOverlay {
          scratchOverlayDirectGlyphQuads.append((quad, texture, glyph.heap, glyph.legacyID))
        } else {
          scratchTextDirectGlyphQuads.append((quad, texture, glyph.heap, glyph.legacyID))
        }
        if let id = glyph.legacyID { frameLegacyIDs.insert(id) }
      }
    }
    var needsReset = false
    for pass in 0..<2 {
      scratchTextQuads.removeAll(keepingCapacity: true)
      scratchBackgrounds.removeAll(keepingCapacity: true)
      scratchDecorations.removeAll(keepingCapacity: true)
      clearGlyphQuads(&scratchTextGlyphQuads)
      scratchTextDirectGlyphQuads.removeAll(keepingCapacity: true)
      frameAtlasPages.removeAll(keepingCapacity: true)
      frameAtlasPages.insert(0)
      directGlyphBytes = 0
      directGlyphCount = 0
      directGlyphExhausted = false
      replacementGlyph = nil
      needsReset = false
      var linkSegment = 0
      var selectionSegment = 0
      for (r, row) in snap.rows.enumerated() {
        let currentSearch = currentSearchRows.isEmpty ? nil : currentSearchRows[r]
        let otherSearch = otherSearchRows.isEmpty ? nil : otherSearchRows[r]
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
          while selectionSegment < snap.selection.segments.count {
            let segment = snap.selection.segments[selectionSegment]
            if segment.row < r || segment.row == r && segment.end <= c {
              selectionSegment += 1
            } else { break }
          }
          let selected = selectionSegment < snap.selection.segments.count
            && snap.selection.segments[selectionSegment].row == r
            && snap.selection.segments[selectionSegment].start <= c
          if selected {
            bg = selectionBackgroundLinear
            fg = selectionForegroundLinear
          }
          if bg != baseBackground {
            scratchBackgrounds.append(
              Quad(
                rect: SIMD4(
                  Float(x), Float(y), Float(request.cellWidth), Float(request.cellHeight)),
                uv: whiteUV, color: bg))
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
                  let joined = GlyphKey(
                    text: run, cells: end - c, bold: cell.style.bold, italic: cell.style.italic,
                    width: request.cellWidth * (end - c), height: request.cellHeight,
                    pointSize: pointSize,
                    fontIdentity: cellFontIdentity, ligatures: true)
                  switch glyph(joined, cells: end - c, request: request) {
                  case .resident(let glyph):
                    appendGlyph(
                      Quad(
                        rect: SIMD4(Float(x), Float(y), Float(glyph.width), Float(request.cellHeight)),
                        uv: glyph.uv, color: glyph.kind == .color ? SIMD4(1, 1, 1, 1) : fg), glyph)
                    ligatureEnd = end
                    break ligatureCell
                  case .inFlight:
                    RendererMetrics.recordInFlightGlyph()
                    ligatureEnd = end
                    break ligatureCell
                  // Without room for the run, its cells are drawn one by one.
                  case .unavailable: break
                  }
                }
              }
              let displayText =
                CharacterSet.nonBaseCharacters.contains(firstScalar) ? "◌" + cell.text : cell.text
              let key = GlyphKey(
                text: displayText, cells: cells, bold: cell.style.bold, italic: cell.style.italic,
                width: request.cellWidth * cells, height: request.cellHeight,
                pointSize: pointSize,
                fontIdentity: cellFontIdentity)
              switch glyph(key, cells: cells, request: request) {
              case .resident(let glyph):
                appendGlyph(
                  Quad(
                    rect: SIMD4(Float(x), Float(y), Float(glyph.width), Float(request.cellHeight)),
                    uv: glyph.uv, color: glyph.kind == .color ? SIMD4(1, 1, 1, 1) : fg), glyph)
              case .inFlight:
                RendererMetrics.recordInFlightGlyph()
              case .unavailable:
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
      }
      if !needsReset || pass == 1 { break }
      resetAtlas()
    }
    buildingOverlay = true
    scratchOverlayQuads.removeAll(keepingCapacity: true)
    clearGlyphQuads(&scratchOverlayGlyphQuads)
    scratchOverlayDirectGlyphQuads.removeAll(keepingCapacity: true)
    if snap.cursor.visible && snap.following_tail && request.cursorVisible {
      let x = request.inset + snap.cursor.col * request.cellWidth
      let y = request.inset + snap.cursor.row * request.cellHeight
      let tint =
        request.focused
        ? TerminalTheme.linear(snap.cursor_color ?? request.colors.cursor, alpha: 0.65)
        : TerminalTheme.linear(chrome.muted, alpha: 0.25)
      switch request.cursorShape ?? snap.cursor.shape {
      case 3, 4: rect(x, y + request.cellHeight - 2, request.cellWidth, 2, tint)
      case 5, 6: rect(x, y, 2, request.cellHeight, tint)
      default: rect(x, y, request.cellWidth, request.cellHeight, tint)
      }
    }
    if let preedit = request.preedit {
      for span in preedit.spans {
        let x = request.inset + span.column * request.cellWidth
        let y = request.inset + span.row * request.cellHeight
        let key = GlyphKey(text: span.text, cells: span.cells, bold: false, italic: false,
          width: request.cellWidth * span.cells, height: request.cellHeight,
          pointSize: pointSize, fontIdentity: fontIdentity)
        rect(x, y, request.cellWidth * span.cells, request.cellHeight,
          TerminalTheme.linear(span.selected ? chrome.accent : chrome.raised))
        switch glyph(key, cells: span.cells, request: request) {
        case .resident(let glyph):
          appendGlyph(Quad(rect: SIMD4(Float(x), Float(y), Float(glyph.width), Float(request.cellHeight)),
            uv: glyph.uv, color: glyph.kind == .color ? SIMD4(1, 1, 1, 1)
              : TerminalTheme.linear(span.selected ? chrome.background : chrome.text)), glyph)
        case .inFlight: RendererMetrics.recordInFlightGlyph()
        case .unavailable:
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
    } else if !request.marked.isEmpty {
      let smokeMarkedLimit = RenderingDiagnostics.atlasPressure || RenderingDiagnostics.atlasFallbackBudget
      let cells = min(smokeMarkedLimit ? 160 : 20, max(1, request.marked.count))
      let key = GlyphKey(
        text: request.marked, cells: cells, bold: false, italic: false,
        width: request.cellWidth * cells, height: request.cellHeight,
        pointSize: pointSize,
        fontIdentity: fontIdentity)
      let lookup = glyph(key, cells: cells, request: request)
      switch lookup {
      case .resident, .inFlight:
        let x = request.inset + snap.cursor.col * request.cellWidth
        let y = request.inset + snap.cursor.row * request.cellHeight
        rect(
          x, y, cells * request.cellWidth, request.cellHeight,
          TerminalTheme.linear(chrome.raised))
        if case .resident(let g) = lookup {
          appendGlyph(
            Quad(
              rect: SIMD4(Float(x), Float(y), Float(g.width), Float(request.cellHeight)), uv: g.uv,
              color: SIMD4(1, 1, 1, 1)), g)
        } else {
          RendererMetrics.recordInFlightGlyph()
        }
        rect(
          x, y + request.cellHeight - 2, cells * request.cellWidth, 1,
          TerminalTheme.linear(chrome.accent))
      case .unavailable:
        let x = request.inset + snap.cursor.col * request.cellWidth
        let y = request.inset + snap.cursor.row * request.cellHeight
        let span = cells * request.cellWidth
        let tint = TerminalTheme.linear(chrome.text)
        rect(x, y, span, 1, tint)
        rect(x, y + request.cellHeight - 1, span, 1, tint)
        rect(x, y, 1, request.cellHeight, tint)
        rect(x + span - 1, y, 1, request.cellHeight, tint)
        RendererMetrics.recordSubstituteGlyphFallback()
      }
    }
    RendererMetrics.recordGlyphFallbackFrame(bytes: directGlyphBytes, count: directGlyphCount)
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
    // request. Drop it and keep the request for the next drawable.
    // This does not synchronize layer geometry with drawable presentation.
    guard matchesRequest else {
      RendererMetrics.recordStaleFrameDrop()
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
    encoder.setRenderPipelineState(pipeline)
    var extent = SIMD2<Float>(Float(drawableWidth), Float(drawableHeight))
    encoder.setVertexBytes(&extent, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
    // Every quad of the frame goes into one buffer, taken from the frame
    // buffers and returned when the GPU has finished the frame. Each image is
    // drawn in exactly one of the three image passes.
    let frameQuadCount =
      scratchBackgrounds.count + scratchTextQuads.count + scratchTextGlyphQuads.reduce(0) { $0 + $1.count }
      + scratchDecorations.count
      + scratchTextDirectGlyphQuads.count + scratchOverlayQuads.count + scratchOverlayGlyphQuads.reduce(0) { $0 + $1.count }
      + scratchOverlayDirectGlyphQuads.count + snap.images.count
    let frameQuads = takeQuadBuffer(bytes: MemoryLayout<Quad>.stride * frameQuadCount)
    var frameQuadOffset = 0
    func drawQuads(_ items: [Quad], texture: MTLTexture, state: MTLRenderPipelineState) {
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
      encoder.setRenderPipelineState(state)
      encoder.setVertexBuffer(frameQuads, offset: frameQuadOffset, index: 0)
      encoder.setFragmentTexture(texture, index: 0)
      encoder.drawPrimitives(
        type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: items.count)
      frameQuadOffset += length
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
      encoder.setRenderPipelineState(state)
      encoder.setVertexBuffer(frameQuads, offset: frameQuadOffset, index: 0)
      encoder.setFragmentTexture(texture, index: 0)
      encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
      frameQuadOffset += length
    }
    func drawImages(_ accepts: (Int) -> Bool) {
      let clipWidth = min(drawableWidth - request.inset, snap.cols * request.cellWidth)
      let clipHeight = min(drawableHeight - request.inset, (request.viewportRows ?? snap.rows.count) * request.cellHeight + max(0, request.viewportOverscanPixels))
      guard clipWidth > 0, clipHeight > 0 else { return }
      encoder.setScissorRect(
        MTLScissorRect(x: request.inset, y: request.inset, width: clipWidth, height: clipHeight))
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
      // Keep the same viewport clip for text, backgrounds, and decorations.
    }
    encoder.setScissorRect(MTLScissorRect(x: request.inset, y: request.inset, width: clipWidth, height: clipHeight))
    drawImages { $0 < -1_073_741_824 }
    drawQuads(scratchBackgrounds, texture: atlases[0], state: pipeline)
    drawImages { $0 < 0 && $0 >= -1_073_741_824 }
    drawQuads(scratchTextQuads, texture: atlases[0], state: pipeline)
    for (page, quads) in scratchTextGlyphQuads.enumerated() {
      drawQuads(quads, texture: atlases[page], state: pipeline)
    }
    for item in scratchTextDirectGlyphQuads { drawQuad(item.quad, texture: item.texture, state: pipeline) }
    // Glyph descenders and antialias coverage can overlap decorations. Draw
    // the requested solid ink after every glyph representation so its color
    // and shape do not depend on font coverage or asynchronous residency.
    drawQuads(scratchDecorations, texture: atlases[0], state: pipeline)
    drawImages { $0 >= 0 }
    drawQuads(scratchOverlayQuads, texture: atlases[0], state: pipeline)
    for (page, quads) in scratchOverlayGlyphQuads.enumerated() {
      drawQuads(quads, texture: atlases[page], state: pipeline)
    }
    for item in scratchOverlayDirectGlyphQuads { drawQuad(item.quad, texture: item.texture, state: pipeline) }
    encoder.endEncoding()
    RendererMetrics.recordPresentation(
      requestWidth: request.width, requestHeight: request.height,
      drawableWidth: drawableWidth, drawableHeight: drawableHeight)
    if let drawable { command.present(drawable) }
    #if os(macOS)
    if completion != nil, texture.storageMode == .managed, let blit = command.makeBlitCommandEncoder() {
      blit.synchronize(resource: texture)
      blit.endEncoding()
    }
    #endif
    let retiredFallbackIDs = frameLegacyIDs
    let completedRevision = snap.revision
    glyphResidency.finishFrameDemand()
    glyphResidency.submitted()
    RendererMetrics.recordResidency(glyphResidency.diagnostics())
    residencySubmitted = true
    command.addCompletedHandler { [weak self, retiredFallbackIDs, surface, frameQuads] command in
      guard let self else { return }
      self.executor.async {
        if let frameQuads { self.returnQuadBuffer(frameQuads) }
        RendererMetrics.completeGlyphFrame(revision: completedRevision)
        retiredFallbackIDs.forEach { self.glyphResidency.releaseLegacyTexture($0) }
        self.glyphResidency.completedSubmission()
        self.completed(
          surface: surface, generation: generation, revision: completedRevision, command: command)
        completion?(command.error == nil)
      }
    }
    command.commit()
    submissions += 1
    RendererMetrics.record(preparationMs: preparationMs)
    return .submitted
  }

  #if GLYPH_RESIDENCY_TESTING
  /// Runs the production frame assembly/shaders into a readable attachment.
  /// Tests own the renderer instance; no window, display link, or app focus.
  func renderPixelsForTesting(_ request: RenderRequest, completion: @escaping @Sendable ([UInt8]?) -> Void) {
    executor.async { [self] in
      guard request.width > 0, request.height > 0 else { completion(nil); return }
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
        width: request.width, height: request.height, mipmapped: false)
      descriptor.storageMode = TextureStorage.mode(for: device)
      descriptor.usage = [.renderTarget, .shaderRead]
      guard let target = device.makeTexture(descriptor: descriptor) else { completion(nil); return }
      let lease = SurfaceLease()
      let submitted = draw(request, texture: target, drawable: nil, surface: lease, generation: 0) { [self] success in
        defer {
          imageTextures = imageTextures.filter { $0.key.surface != lease.id }
          glyphResidency.detachSurface(lease.id)
        }
        guard success else { completion(nil); return }
        var bytes = [UInt8](repeating: 0, count: request.width * request.height * 4)
        bytes.withUnsafeMutableBytes {
          target.getBytes($0.baseAddress!, bytesPerRow: request.width * 4,
            from: MTLRegionMake2D(0, 0, request.width, request.height), mipmapLevel: 0)
        }
        completion(bytes)
      }
      if submitted != .submitted { completion(nil) }
    }
  }
  #endif
}

