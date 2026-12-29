import CoreGraphics
import Foundation
@preconcurrency import Metal
@preconcurrency import QuartzCore
import TerminalEngine

extension TerminalRendering {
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
  private enum ScheduledWork {
    case surface(Submission)
    case offscreen(OffscreenRender)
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
      self?.releaseSurfaceResources(lease.id)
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
  func scheduleDrain() {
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
  func presented(surface lease: SurfaceLease, frameID: UInt64) {
    var demands: [DrawableDemand] = []
    surfacesLock.lock()
    if var surface = surfaces[lease.id], surface.presentation.presented(frameID) {
      surfaces[lease.id] = surface
      demands = armEligibleSurfacesLocked()
    }
    surfacesLock.unlock()
    requestDrawables(demands)
  }
  func completed(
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
  func offscreenCompleted(surface lease: SurfaceLease) {
    releaseSurfaceResources(lease.id)
    surfacesLock.lock()
    gpuBusy = false
    let demands = armEligibleSurfacesLocked()
    let work = nextWorkLocked()
    surfacesLock.unlock()
    requestDrawables(demands)
    submit(work)
  }
}
