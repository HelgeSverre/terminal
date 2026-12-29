import Darwin
import Foundation
import os
import TerminalEngine

extension TerminalSession {
  /// Calls `handler` once, off the main thread, when no child started by any
  /// session remains.
  public static func whenNoChildrenRemain(_ handler: @escaping @Sendable () -> Void) {
    LiveChildren.whenNoneRemain(handler)
  }
  /// Suspends until no child started by any session remains.
  public static func waitForChildrenToExit() async {
    await withCheckedContinuation { continuation in
      LiveChildren.whenNoneRemain { continuation.resume() }
    }
  }
  /// Hangs up a child whose session is gone, kills it after two seconds if
  /// it is still there, and reaps it. An unused early child was never added
  /// to LiveChildren; only an adopted session contributes to that count.
  static func endAbandonedChild(_ pid: Int32, counted: Bool = true, adoptedStart: UInt64? = nil) {
    // An adopted child that has ended left its number free for another
    // process, which must not be signalled in its place.
    let present: @Sendable () -> Bool = { adoptedStart.map { ProcessIdentity.holds(pid, startedAt: $0) } ?? true }
    guard present() else {
      if counted { LiveChildren.ended() }
      return
    }
    kill(pid, SIGHUP)
    abandonedQueue.async {
      _ = abandoned.withLock { $0.insert(pid) }
      reapAbandonedChild(pid, attempt: 0, counted: counted, adoptedStart: adoptedStart)
    }
    abandonedQueue.asyncAfter(deadline: .now() + .seconds(2)) {
      if abandoned.withLock({ $0.contains(pid) }), present() { kill(pid, SIGKILL) }
    }
  }
  /// On `abandonedQueue`. Asks again every 50 ms until the child can be
  /// reaped: an exit notification can arrive before `waitpid` will answer,
  /// so this polls instead of waiting for one.
  private static func reapAbandonedChild(_ pid: Int32, attempt: Int, counted: Bool, adoptedStart: UInt64?) {
    var status: Int32 = 0
    let result = waitpid(pid, &status, WNOHANG)
    // A child adopted from another process has another parent and cannot be
    // waited for: it is there while its number is still its own.
    let running = adoptedStart.map { ProcessIdentity.holds(pid, startedAt: $0) } ?? (result == 0)
    if running, attempt < 200 {
      abandonedQueue.asyncAfter(deadline: .now() + .milliseconds(50)) {
        reapAbandonedChild(pid, attempt: attempt + 1, counted: counted, adoptedStart: adoptedStart)
      }
      return
    }
    if result != 0, counted { LiveChildren.ended() }
    _ = abandoned.withLock { $0.remove(pid) }
  }
  private static let abandonedQueue = DispatchQueue(label: "no.helgesverre.terminal.abandoned-children")
  /// Children whose sessions are gone, until they are reaped.
  private static let abandoned = OSAllocatedUnfairLock<Set<Int32>>(initialState: [])

  private var isInteractionClosed: Bool {
    admission.lock(); defer { admission.unlock() }
    return interactionClosed
  }

  func start() {
    let startColumns = initialGrid?.columns ?? 80
    let startRows = initialGrid?.rows ?? 24
    let emulator = TerminalEmulator(columns: startColumns, rows: startRows)
    columns = startColumns
    rowCount = startRows
    core = emulator
    emulator.notificationsAvailable = notificationsAvailable
    emulator.setNotificationFeatures(actions: notificationActions, icons: notificationIcons)
    emulator.setObservedOSCCodes(observedOSCCodes)
    emulator.pointerShapes = pointerShapes
    emulator.glyphCoverage = glyphCoverage
    emulator.enableAsynchronousGraphics()
    guard launchSpec?.isValid != false else { return fail(.invalidArguments, "Invalid launch arguments") }
    if let initialGrid {
      return launch(columns: initialGrid.columns, rows: initialGrid.rows, cellWidth: 0, cellHeight: 0)
    }
    guard awaitsGrid else { return launch(columns: 80, rows: 24, cellWidth: 0, cellHeight: 0) }
    awaitingGrid = true
    // A pane that is never laid out still gets its shell.
    queue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
      guard let self else { return }
      self.readBroker.submit { [self] in
        guard self.awaitingGrid, !self.closed else { return }
        self.awaitingGrid = false
        self.launch(columns: 80, rows: 24, cellWidth: 0, cellHeight: 0)
      }
    }
  }
  /// Starts the child on a terminal of the given size and attaches to it.
  func launch(columns: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
    if let text = recoverySeed, let core {
      // The saved lines belong to this pane's first measured grid. Seeding
      // at the placeholder 80-column size can wrap twice as many physical
      // rows and evict the oldest half before a 160-column pane is resized.
      let value = initialRecoveryConfiguration ?? configuration
      core.setHistoryLimits(rows: value.historyRows, bytes: value.historyBytes)
      core.setGraphemeClusteringDefault(value.graphemeClustering)
      guard core.resize(columns: columns, rows: rows, cellWidth: max(0, cellWidth), cellHeight: max(0, cellHeight)) else {
        return fail(.engineUnavailable, "Unable to prepare restored terminal grid")
      }
      self.columns = columns; rowCount = rows
      cellWidthPx = cellWidth; cellHeightPx = cellHeight
      recoverySeed = nil
      initialRecoveryConfiguration = nil
      core.seedRecovery(text)
      schedulePublish()
    }
    guard let spec = launchSpec else {
      return connect(columns: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
    }
    if let handoff = adoption {
      adoption = nil
      return adopt(handoff, cellWidth: cellWidth, cellHeight: cellHeight)
    }
    let adopted = EarlyChild.adopt(spec)
    let child = adopted ?? spec.spawn(columns: columns, rows: rows)
    guard child.error == 0 else {
      let reason = String(cString: strerror(child.error))
      // Without a launcher the failing step is known here, and no child follows.
      guard child.stage == 0 else {
        stopAcceptingInput()
        return fail(.stage(SessionLaunchFailure.Stage(rawValue: child.stage), errno: child.error),
                    "Launch stage \(child.stage) failed: \(reason)")
      }
      return fail(.spawn(errno: child.error), "Launch failed: \(reason)")
    }
    master = child.master
    pid = child.pid
    let started = child.pid
    DispatchQueue.main.async { [weak self] in self?.processIdentifier = started }
    if adopted == nil, cellWidth > 0 {
      // The pixel size too, before the child looks: the resize that follows
      // then changes nothing and sends it no signal.
      var size = winsize(
        ws_row: UInt16(rows), ws_col: UInt16(columns),
        ws_xpixel: UInt16(clamping: columns * cellWidth), ws_ypixel: UInt16(clamping: rows * cellHeight))
      _ = ioctl(master, TIOCSWINSZ, &size)
    }
    LiveChildren.started()
    attach()
    let fd = child.status
    let status = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    var failure = Data()
    status.setEventHandler { [weak self, weak status] in
      var bytes = [UInt8](repeating: 0, count: 64)
      let count = Darwin.read(fd, &bytes, bytes.count)
      if count > 0 {
        failure.append(contentsOf: bytes.prefix(count))
        if failure.count >= 8 {
          let stage = failure.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
          let error = failure.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: 4, as: Int32.self)
          }
          self?.fail(
            .stage(SessionLaunchFailure.Stage(rawValue: stage), errno: error),
            "Launch stage \(stage) failed: \(String(cString:strerror(error)))")
          status?.cancel()
        }
      } else if count == 0 {
        status?.cancel()
      } else if errno != EAGAIN && errno != EINTR {
        self?.fail(.handshake, "Launch handshake failed")
        status?.cancel()
      }
    }
    status.setCancelHandler { Darwin.close(fd) }
    statusReader = status
    status.resume()
    let p = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
    // Weak: a session its host has let go of is not kept alive by its child.
    p.setEventHandler { [weak self] in self?.reap(afterExitEvent: true) }
    process = p
    p.resume()
    reap()
    publish()
    scheduleOwner()
  }
  /// Starts the transport on a terminal of the given size.
  private func connect(columns: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
    guard let transport else { return }
    switch TerminalConnection.socketPair() {
    case .failure(let error):
      fail(.spawn(errno: error.code.rawValue), "Transport failed: \(String(cString: strerror(error.code.rawValue)))")
    case .success(let ends):
      master = ends.session
      // There is no child to wait for: the end of the stream is the end.
      reaped = true
      let line = TerminalConnection(descriptor: ends.transport, transport: transport)
      line.onResizeRequest = { [weak self] columns, rows in
        DispatchQueue.main.async { [weak self] in
          guard let self, !self.isInteractionClosed else { return }
          self.onTransportResizeRequest?(columns, rows)
        }
      }
      connection = line
      attach()
      line.start(columns: columns, rows: rows)
      if cellWidth > 0 {
        line.resize(columns: columns, rows: rows, pixelWidth: columns * cellWidth, pixelHeight: rows * cellHeight)
      }
      publish()
      scheduleOwner()
    }
  }
  /// Reads and writes `master`, a PTY or a transport's socket.
  func attach() {
    startedNanoseconds = DispatchTime.now().uptimeNanoseconds
    let lifetime = PTYDescriptorLifetime(descriptor: master, sources: 2)
    descriptorLifetime = lifetime
    let w = DispatchSource.makeWriteSource(fileDescriptor: master, queue: queue)
    writer = w
    w.setEventHandler { [weak self] in self?.flush() }
    w.setCancelHandler { lifetime.sourceCancelled(1) }
    readEndpoint = PTYReadEndpoint(fd: master, broker: readBroker, lifetime: lifetime,
      eofObserved: { [weak self] in self?.stopAcceptingInput() })
    w.resume()
    w.suspend()
    writeSuspended = true
  }
  /// The child is gone and everything it wrote is on screen.
  func finish() {
    report("Session finished")
    // WIFEXITED and a zero WEXITSTATUS.
    let failure = connection?.failure
    let clean = exitStatus & 0x7f == 0 && (exitStatus >> 8) & 0xff == 0 && failure == nil
    let seconds = Double(DispatchTime.now().uptimeNanoseconds &- startedNanoseconds) / 1e9
    let end = SessionEnd(
      exitedCleanly: clean, seconds: seconds, ranLoginShell: launchSpec?.isLoginShell == true,
      waitStatus: exitStatus, hadChild: launchSpec != nil, transportError: failure)
    DispatchQueue.main.async { [weak self] in self?.onEnd?(end) }
  }
  func reap(afterExitEvent: Bool = false) {
    guard !reaped, pid > 0 else { return }
    var status: Int32 = 0
    #if SESSION_IO_TESTING
    let result = waitChildForTesting?(pid, &status) ?? waitpid(pid, &status, WNOHANG)
    #else
    let result = waitpid(pid, &status, WNOHANG)
    #endif
    // An adopted child has another parent: it can only be seen to be gone,
    // which it is once its number is no longer its own.
    if result == pid || (result < 0 && adoptedStart.map { !ProcessIdentity.holds(pid, startedAt: $0) } == true) {
      reaped = true
      reapRetryPending = false
      killWorkItem?.cancel()
      killWorkItem = nil
      LiveChildren.ended()
      process?.cancel()
      process = nil
      exitStatus = result == pid ? status : 0
      report("Process exited (status \(status)); draining output")
      if parserEnded { finish() }
      return
    }
    // On macOS, EVFILT_PROC/NOTE_EXIT is edge-triggered and can fire before
    // waitpid(..., WNOHANG) reports the zombie (returning 0). Retry quickly on
    // `queue` instead of stranding reaping until the 2-second close timer.
    if afterExitEvent, !reapRetryPending {
      reapRetryPending = true
      scheduleReapRetry(delayMilliseconds: 1, attempt: 0)
    }
  }
  private func scheduleReapRetry(delayMilliseconds: Int, attempt: Int) {
    queue.asyncAfter(deadline: .now() + .milliseconds(delayMilliseconds)) { [weak self] in
      guard let self, !self.reaped else { return }
      self.reapRetryPending = false
      self.reap()
      if !self.reaped, attempt < 100 {
        self.reapRetryPending = true
        self.scheduleReapRetry(delayMilliseconds: min(25, delayMilliseconds * 2), attempt: attempt + 1)
      }
    }
  }
}
