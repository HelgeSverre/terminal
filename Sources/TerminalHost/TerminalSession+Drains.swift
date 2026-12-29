import Darwin
import Foundation
import TerminalEngine

extension TerminalSession {
  func updateReadInterest() { readEndpoint?.update(writeBytes: writeBytes) }
  func endRead() {
    readEnded = true
    readEndpoint?.close()
    endWrite()
    master = -1
    reap()
  }
  func endWrite() {
    stopAcceptingInput()
    notifyClipboardClosed()
    fileTransfer = nil
    writeEnded = true
    if writeSuspended {
      writer?.resume()
      writeSuspended = false
    }
    writer?.cancel()
    writes.removeAll()
  }
  func enqueueWrite(_ data: Data) {
    guard !data.isEmpty, !writeEnded else { return }
    writeID += 1
    writes.append(
      WriteTransaction(
        id: writeID, data: data,
        kind: collectingPaste
          ? .paste(bracketed: data.starts(with: Data("\u{1b}[200~".utf8))) : .ordinary))
  }
  func drainReplies() {
    guard let data = core?.takeReplies(), !data.isEmpty else { return }
    enqueueWrite(data)
  }
  func drainClipboardWrites() {
    for read in core?.takeClipboardReads() ?? [] {
      let request = ClipboardReadRequest(
        sessionID: clipboardSessionID,
        read: read,
        live: { [weak self] in self?.acceptingClipboardRequests == true }
      ) { [weak self] reply in
        self?.rawInput(reply)
      }
      DispatchQueue.main.async { [weak self, request] in
        guard let self, self.acceptingClipboardRequests, let handler = self.onClipboardRead else { return }
        handler(request)
      }
    }
    for (requestID, items) in core?.takeClipboardWrites() ?? [] {
      let request = ClipboardWriteRequest(
        sessionID: clipboardSessionID, data: items.plainText, items: items, credential: core?.clipboardCredential(requestID),
        live: { [weak self] in self?.acceptingClipboardRequests == true },
        completion: { [weak self] allowed, completion in
          guard let self else { DispatchQueue.main.async { completion(false) }; return }
          self.readBroker.submit {
            guard !self.closed else { DispatchQueue.main.async { completion(false) }; return }
            self.enqueue(.clipboardDecision(requestID, allowed, completion))
          }
        })
      DispatchQueue.main.async { [weak self, request] in
        guard let self, self.acceptingClipboardRequests else { request.resolve(false) { _ in }; return }
        if let handler = self.onClipboardWrite { handler(request) }
        else { request.resolve(false) { _ in } }
      }
    }
  }
  var downloadsAvailable: Bool {
    admission.lock(); defer { admission.unlock() }; return !interactionClosed
  }
  func drainCommandEvents() {
    guard let events = core?.takeCommandEvents(), !events.isEmpty,
          let generation = activeGenerationIfCurrent() else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isEventGenerationCurrent(generation), let handler = self.onCommandEvent else { return }
      for event in events {
        guard self.isEventGenerationCurrent(generation) else { return }
        handler(event)
      }
    }
  }
  func drainOSCEvents() {
    guard let events = core?.takeOSCEvents(), !events.isEmpty,
          let generation = activeGenerationIfCurrent() else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isEventGenerationCurrent(generation), let handler = self.onOSCEvent else { return }
      for event in events {
        guard self.isEventGenerationCurrent(generation) else { return }
        handler(event)
      }
    }
  }
  func drainDownloads() {
    guard let core else { return }
    let pending = core.pendingDownloads
    let retained = Set(pending.map(\.id))
    for id in Array(downloadRequests.keys) where !retained.contains(id) {
      downloadRequests.removeValue(forKey: id)?.invalidate()
    }
    for file in pending where downloadRequests[file.id] == nil {
      let request = TerminalDownloadRequest(suggestedFilename: file.suggestedFilename, byteCount: file.byteCount,
        generation: file.generation,
        live: { [weak self] in self?.downloadsAvailable == true },
        resolve: { [weak self] take, completion in
          guard let self else { DispatchQueue.main.async { completion(nil) }; return }
          self.readBroker.submit { [weak self] in
            guard let self, !self.closed else { DispatchQueue.main.async { completion(nil) }; return }
            self.enqueue(.downloadDecision(file.id, take, completion))
          }
        })
      downloadRequests[file.id] = request
      DispatchQueue.main.async { [weak self, request] in
        guard let self, request.isAvailable, let handler = self.onDownload else { request.dismiss(); return }
        handler(request)
      }
    }
  }
  package func setClipboardClosedHandler(_ handler: @escaping @MainActor (UUID) -> Void) {
    readBroker.submit { [weak self] in
      guard let self else { return }
      onClipboardClosed = handler
      deliverClipboardCloseIfPossible()
    }
  }
  func flush() {
    // During a handoff the bytes wait for the copy the next owner gets.
    guard !closed, !writeEnded, handoffDescriptor < 0 else { return }
    fillFileWrites()
    var turn = 0
    while !writes.isEmpty && turn < 65_536 {
      if writes[0].remaining == 0 {
        writes.removeFirst()
        continue
      }
      let first = writes[0]
      let count = first.data.withUnsafeBytes {
        buffer in
        descriptorLifetime?.withLease { fd in
          Darwin.write(fd, buffer.baseAddress! + first.offset, min(first.remaining, 65_536 - turn))
        } ?? { errno = EPIPE; return -1 }()
      }
      if count > 0 {
        streamTapLock.lock()
        let inputHandler = storedOnInput
        streamTapLock.unlock()
        if let inputHandler {
          let start = first.offset
          let chunk = first.data.subdata(in: start..<(start + count))
          inputHandler(chunk, DispatchTime.now().uptimeNanoseconds)
        }
        writes[0].offset += count
        turn += count
      } else if count < 0 && errno == EINTR {
        continue
      } else if count < 0 && errno == EAGAIN {
        if writeSuspended {
          writer?.resume()
          writeSuspended = false
        }
        updateReadInterest()
        return
      } else {
        report("PTY write closed")
        endWrite()
        scheduleOwner()
        return
      }
    }
    if writes.isEmpty {
      if fileTransfer?.streaming == true, !filePumpScheduled {
        filePumpScheduled = true
        readBroker.submit { [weak self] in
          self?.filePumpScheduled = false
          self?.flush()
        }
      }
      if !writeSuspended {
        writer?.suspend()
        writeSuspended = true
      }
    } else if writeSuspended {
      writer?.resume()
      writeSuspended = false
    }
    updateReadInterest()
    scheduleOwner()
  }
}
