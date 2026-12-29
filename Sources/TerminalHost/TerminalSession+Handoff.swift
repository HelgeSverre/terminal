import Darwin
import Foundation
import TerminalEngine

extension TerminalSession {
  /// Takes over a child another process started. The terminal is restored at
  /// the size it had there; the view's own size follows as an ordinary
  /// resize, and only if it differs.
  func adopt(_ handoff: SessionHandoff, cellWidth: Int, cellHeight: Int) {
    guard let core else { Darwin.close(handoff.descriptor); return }
    let value = initialRecoveryConfiguration ?? configuration
    initialRecoveryConfiguration = nil
    core.setHistoryLimits(rows: value.historyRows, bytes: value.historyBytes)
    core.setGraphemeClusteringDefault(value.graphemeClustering)
    let terminal = handoff.terminal
    guard core.resize(columns: terminal.columns, rows: terminal.rows,
                      cellWidth: max(0, cellWidth), cellHeight: max(0, cellHeight)) else {
      Darwin.close(handoff.descriptor)
      return fail(.engineUnavailable, "Unable to prepare adopted terminal grid")
    }
    if !core.restoreHandoff(terminal, now: Self.now) {
      report("Adopted terminal state was only partly readable")
    }
    columns = terminal.columns; rowCount = terminal.rows
    cellWidthPx = cellWidth; cellHeightPx = cellHeight
    master = handoff.descriptor
    pid = handoff.processIdentifier
    adoptedStart = handoff.processStart
    _ = fcntl(master, F_SETFD, FD_CLOEXEC)
    _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
    let started = pid
    DispatchQueue.main.async { [weak self] in self?.processIdentifier = started }
    LiveChildren.started()
    attach()
    let p = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
    p.setEventHandler { [weak self] in self?.reap(afterExitEvent: true) }
    process = p
    p.resume()
    reap()
    if !adoptionFinished {
      adoptionSettling = true
      queue.asyncAfter(deadline: .now() + .seconds(Self.adoptionSettleSeconds)) { [weak self] in self?.finishAdoption() }
    }
    publish()
    scheduleOwner()
  }
  /// Says that an adopted session's pane now has the size it keeps: the
  /// windows are rebuilt. Until then the child is told of no size.
  package func finishAdoption() {
    readBroker.submit { [self] in
      adoptionFinished = true
      guard adoptionSettling else { return }
      adoptionSettling = false
      resizeToWanted()
    }
  }
  /// On the broker. Queues a resize to the size the view last asked for,
  /// unless one is queued already or the terminal has that size.
  func resizeToWanted() {
    guard !closed, queuedResizeCount == 0, let wanted = wantedGrid,
      wanted.cols != columns || wanted.rows != rowCount
        || wanted.cellWidth != cellWidthPx || wanted.cellHeight != cellHeightPx
    else { return }
    queuedResizeCount += 1
    enqueue(.resize(wanted.cols, wanted.rows, wanted.cellWidth, wanted.cellHeight, false))
  }
  /// A copy of the PTY's controlling end, for a process that keeps the child
  /// from being hung up while this one is replaced. Nil when there is no
  /// running child. The session itself is unchanged; the caller closes the
  /// copy.
  package func duplicatePTY(_ completion: @escaping @MainActor (Int32?) -> Void) {
    readBroker.submit { [self] in
      var copy: Int32 = -1
      if !closed, connection == nil, pid > 0, !reaped, !readEnded, master >= 0, handoffDescriptor < 0 {
        copy = fcntl(master, F_DUPFD_CLOEXEC, 10)
      }
      DispatchQueue.main.async { completion(copy >= 0 ? copy : nil) }
    }
  }
  /// Gives up the running child for another process to adopt, once
  /// everything already read is on screen. The session shows what it has and
  /// does nothing more; closing it afterwards leaves the child alone. Nil
  /// when there is no child to give: not started, already ended, or a
  /// transport.
  package func detachForHandoff(_ completion: @escaping @MainActor (SessionHandoff?) -> Void) {
    readBroker.submit { [self] in
      guard !closed, core != nil, connection == nil, pid > 0, !reaped, !readEnded, master >= 0,
        handoffDescriptor < 0 else { DispatchQueue.main.async { completion(nil) }; return }
      let copy = fcntl(master, F_DUPFD_CLOEXEC, 10)
      guard copy >= 0 else { DispatchQueue.main.async { completion(nil) }; return }
      handoffDescriptor = copy
      // Nothing more is read. What was read is delivered ahead of the event
      // queued below, so the capture follows the last byte this session took.
      readEndpoint?.close()
      readBroker.submit { [self] in enqueue(.handoff(completion)) }
    }
  }
  func completeHandoff(_ completion: @escaping @MainActor (SessionHandoff?) -> Void) {
    guard let core, handoffDescriptor >= 0 else { DispatchQueue.main.async { completion(nil) }; return }
    let descriptor = handoffDescriptor
    // A sequence cut in two by the last read is finished from the PTY itself:
    // the next owner starts with a parser that has seen nothing.
    let deadline = DispatchTime.now().uptimeNanoseconds + 250_000_000
    var buffer = [UInt8](repeating: 0, count: 4096)
    while DispatchTime.now().uptimeNanoseconds < deadline {
      if core.hasPendingWork {
        _ = core.feed(nil, count: 0, now: Self.now)
        drainReplies()
        continue
      }
      if core.handoffBoundary { break }
      var waiting = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
      guard poll(&waiting, 1, 10) > 0 else { continue }
      let count = Darwin.read(descriptor, &buffer, buffer.count)
      guard count > 0 else { if count < 0, errno == EAGAIN || errno == EINTR { continue }; break }
      var offset = 0
      while offset < count {
        let used = buffer.withUnsafeBufferPointer {
          core.feed($0.baseAddress! + offset, count: count - offset, now: Self.now)
        }
        drainReplies()
        if used == 0 && !core.hasPendingWork { break }
        offset += used
      }
    }
    // Answers the terminal owes the program, and input typed but not yet
    // written, go out now or not at all.
    let writeDeadline = DispatchTime.now().uptimeNanoseconds + 200_000_000
    sending: for var transaction in writes {
      while transaction.remaining > 0 {
        let count = transaction.data.withUnsafeBytes {
          Darwin.write(descriptor, $0.baseAddress! + transaction.offset, transaction.remaining)
        }
        if count > 0 { transaction.offset += count; continue }
        guard count < 0, errno == EAGAIN || errno == EINTR,
          DispatchTime.now().uptimeNanoseconds < writeDeadline else { break sending }
        var waiting = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        _ = poll(&waiting, 1, 20)
      }
    }
    let handoff = SessionHandoff(descriptor: descriptor, processIdentifier: pid,
                                 processStart: ProcessIdentity.start(of: pid) ?? 0,
                                 terminal: core.captureHandoff())
    // The child is no longer this session's to end or to wait for.
    reaped = true
    LiveChildren.ended()
    process?.cancel()
    process = nil
    endWrite()
    master = -1
    report("Session handed off")
    DispatchQueue.main.async { completion(handoff) }
  }
}
