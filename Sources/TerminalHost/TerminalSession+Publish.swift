import Darwin
import Foundation
import TerminalEngine

/// Tracks main-thread snapshot coalescing state on `TerminalSession.queue`.
/// When a frame has already been rendered directly and no main-thread metadata
/// changed, main-actor updates coalesce to ~15 Hz with a trailing flush.
struct MainDeliveryState {
  static let coalesceNanoseconds: UInt64 = 64_000_000
  var timerScheduled = false
  private var lastDeliveryUptime: UInt64 = 0
  private var lastTitle: String?
  private var lastCwd: String?
  private var lastSelectionRevision: UInt64 = 0
  private var lastGeometryEpoch: UInt64 = 0
  private var lastAlternate = false

  func coalesceDelay(for snapshot: TerminalSnapshot, renderedDirectly: Bool, now: UInt64) -> UInt64? {
    guard renderedDirectly, lastDeliveryUptime != 0 else { return nil }
    let metadataChanged = snapshot.title != lastTitle
      || snapshot.cwd != lastCwd
      || snapshot.selection.revision != lastSelectionRevision
      || snapshot.geometry_epoch != lastGeometryEpoch
      || snapshot.alternate != lastAlternate
    guard !metadataChanged else { return nil }
    let elapsed = now &- lastDeliveryUptime
    guard elapsed < Self.coalesceNanoseconds else { return nil }
    return Self.coalesceNanoseconds - elapsed
  }

  mutating func reset() {
    lastDeliveryUptime = 0
  }

  mutating func record(_ snapshot: TerminalSnapshot, at now: UInt64) {
    lastDeliveryUptime = now
    lastTitle = snapshot.title
    lastCwd = snapshot.cwd
    lastSelectionRevision = snapshot.selection.revision
    lastGeometryEpoch = snapshot.geometry_epoch
    lastAlternate = snapshot.alternate
  }
}

extension TerminalSession {
  /// Leading-edge publish throttle: publishes immediately when the session has
  /// been quiet for at least 8 ms (so idle keystrokes do not wait on a timer),
  /// and coalesces rapid output to at most one snapshot every 8 ms.
  func schedulePublish(interactive: Bool = false) {
    let now = DispatchTime.now().uptimeNanoseconds
    // One early delivery per accepted key. Keep a lower bound even during
    // auto-repeat and retire an outstanding timer before bypassing it.
    if interactive, now &- lastPublishUptime >= 4_000_000 {
      publishTicket &+= 1
      publishScheduled = false
      publish()
      return
    }
    guard !publishScheduled else { return }
    if lastPublishUptime == 0 || now &- lastPublishUptime >= Self.publishIntervalNanoseconds {
      publish()
      return
    }
    let remaining = Self.publishIntervalNanoseconds - (now &- lastPublishUptime)
    publishScheduled = true
    let ticket = publishTicket
    queue.asyncAfter(deadline: .now() + .nanoseconds(Int(remaining))) { [self] in
      guard ticket == publishTicket else { return }
      publishScheduled = false
      publish()
    }
  }
  /// An animated image on screen needs a frame published when its next
  /// frame is due, whether or not output arrives.
  private func scheduleAnimationFrame() {
    guard !animationPublishScheduled, !closed, let core else { return }
    let now = Self.now
    guard let due = core.nextFrameTime(now: now) else { return }
    let delay = due > now ? due - now : 0
    animationPublishScheduled = true
    queue.asyncAfter(deadline: .now() + .milliseconds(Int(max(4, min(delay, 10_000))))) { [weak self] in
      guard let self else { return }
      self.animationPublishScheduled = false
      self.publish()
    }
  }
  func publish() {
    guard !closed else { return }
    lastPublishUptime = DispatchTime.now().uptimeNanoseconds
    defer { scheduleAnimationFrame() }
    streamStatistics?.publishCalls += 1
    let snapshotStarted = streamStatistics == nil ? 0 : DispatchTime.now().uptimeNanoseconds
    let (published, error) = core?.snapshotValue(scroll: nil, now: Self.now) ?? (nil, nil)
    if streamStatistics != nil { streamStatistics!.snapshotNanoseconds &+= DispatchTime.now().uptimeNanoseconds - snapshotStarted }
    guard var snapshot = published else {
      if let error { report(error) }
      queue.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in self?.publish() }
      return
    }
    let presentationImages = snapshot.presentationOverscan?.images ?? snapshot.images
    let visibleKeys = Set(presentationImages.map { $0.key })
    imageCache = imageCache.filter { visibleKeys.contains($0.key) }
    for image in presentationImages where imageCache[image.key] == nil {
      if let data = core?.imageRGBA(id: image.image, generation: image.generation) {
        imageCache[image.key] = ImagePixels(data)
      }
    }
    snapshot.imagePixels = imageCache
    let renderedDirectly = onSnapshotImmediate?(snapshot) ?? false
    publication.lock()
    latest = snapshot
    if deliveryScheduled {
      publication.unlock()
      return
    }
    let now = DispatchTime.now().uptimeNanoseconds
    if let remaining = mainDelivery.coalesceDelay(for: snapshot, renderedDirectly: renderedDirectly, now: now) {
      publication.unlock()
      if !mainDelivery.timerScheduled {
        mainDelivery.timerScheduled = true
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(remaining))) { [weak self] in
          guard let self else { return }
          self.mainDelivery.timerScheduled = false
          self.dispatchMainDelivery()
        }
      }
      return
    }
    deliveryScheduled = true
    publication.unlock()
    mainDelivery.record(snapshot, at: now)
    enqueueMainDelivery()
  }
  private func dispatchMainDelivery() {
    publication.lock()
    guard !deliveryScheduled, let snapshot = latest else {
      publication.unlock()
      return
    }
    deliveryScheduled = true
    publication.unlock()
    mainDelivery.record(snapshot, at: DispatchTime.now().uptimeNanoseconds)
    enqueueMainDelivery()
  }
  private func enqueueMainDelivery() {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      publication.lock()
      let snapshot = latest
      latest = nil
      deliveryScheduled = false
      publication.unlock()
      if let snapshot {
        let previousDirectoryURL = workingDirectory
        let directoryChanged = deliveredDirectory != snapshot.cwd
        deliveredDirectory = snapshot.cwd
        onSnapshot?(snapshot)
        if !recoveryReadyDelivered {
          recoveryReadyDelivered = true
          onRecoveryReady?()
        }
        if previousDirectoryURL != workingDirectory { onWorkingDirectory?(workingDirectory) }
        if directoryChanged { onRecoveryMetadata?() }
      }
    }
  }
  /// A foreground group on this session's own PTY, never an arbitrary PID.
  package func foregroundProcessIdentifier(completion: @escaping @MainActor (Int32?) -> Void) {
    readBroker.submit { [self] in
      let foreground = !closed && master >= 0 ? tcgetpgrp(master) : -1
      DispatchQueue.main.async { completion(foreground > 0 ? foreground : nil) }
    }
  }
}
