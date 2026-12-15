import Darwin
import Foundation
import TerminalEngine

extension TerminalSession {
  /// Leading-edge publish throttle: publishes immediately when the session has
  /// been quiet for at least 8 ms (so idle keystrokes do not wait on a timer),
  /// and coalesces rapid output to at most one snapshot every 8 ms.
  func schedulePublish() {
    guard !publishScheduled else { return }
    let now = DispatchTime.now().uptimeNanoseconds
    if lastPublishUptime == 0 || now &- lastPublishUptime >= Self.publishIntervalNanoseconds {
      publish()
      return
    }
    let remaining = Self.publishIntervalNanoseconds - (now &- lastPublishUptime)
    publishScheduled = true
    queue.asyncAfter(deadline: .now() + .nanoseconds(Int(remaining))) { [self] in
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
    let metadataChanged = lastMainDeliveryUptime == 0
      || snapshot.title != lastMainTitle
      || snapshot.cwd != lastMainCwd
      || snapshot.selection.revision != lastMainSelectionRevision
      || snapshot.geometry_epoch != lastMainGeometryEpoch
      || snapshot.alternate != lastMainAlternate
    publication.lock()
    latest = snapshot
    if deliveryScheduled {
      publication.unlock()
      return
    }
    let now = DispatchTime.now().uptimeNanoseconds
    if renderedDirectly && !metadataChanged && now &- lastMainDeliveryUptime < Self.mainDeliveryCoalesceNanoseconds {
      publication.unlock()
      if !mainDeliveryTimerScheduled {
        mainDeliveryTimerScheduled = true
        let remaining = Self.mainDeliveryCoalesceNanoseconds - (now &- lastMainDeliveryUptime)
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(remaining))) { [weak self] in
          guard let self else { return }
          self.mainDeliveryTimerScheduled = false
          self.dispatchMainDelivery()
        }
      }
      return
    }
    deliveryScheduled = true
    publication.unlock()
    recordMainDeliveryMetadata(snapshot, at: now)
    enqueueMainDelivery()
  }
  private func recordMainDeliveryMetadata(_ snapshot: TerminalSnapshot, at now: UInt64) {
    lastMainDeliveryUptime = now
    lastMainTitle = snapshot.title
    lastMainCwd = snapshot.cwd
    lastMainSelectionRevision = snapshot.selection.revision
    lastMainGeometryEpoch = snapshot.geometry_epoch
    lastMainAlternate = snapshot.alternate
  }
  private func dispatchMainDelivery() {
    publication.lock()
    guard !deliveryScheduled, let snapshot = latest else {
      publication.unlock()
      return
    }
    deliveryScheduled = true
    publication.unlock()
    recordMainDeliveryMetadata(snapshot, at: DispatchTime.now().uptimeNanoseconds)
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
        let directoryChanged = deliveredDirectory != snapshot.cwd
        deliveredDirectory = snapshot.cwd
        onSnapshot?(snapshot)
        if !recoveryReadyDelivered {
          recoveryReadyDelivered = true
          onRecoveryReady?()
        }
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
