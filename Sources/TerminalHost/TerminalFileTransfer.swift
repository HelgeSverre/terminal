import Darwin
import Foundation

/// A fresh user selection is required for every OSC 5113 transfer.
public struct TerminalFileOffer: Sendable {
  public enum Direction: Sendable { case save, open }
  public let direction: Direction
  public let id: String
}

/// Confined to the owner queue. The wire name never becomes a file URL.
final class FileTransferState {
  let offer: TerminalFileOffer
  let token = UUID()
  var handle: FileHandle?
  var temporary: URL?
  var selected: URL?
  var fileID: String?
  var streaming = false
  var complete = false
  var bytes = 0
  var size: Int?
  var lastReport = 0
  init(_ offer: TerminalFileOffer) { self.offer = offer }
  deinit {
    try? handle?.close()
    if let temporary { try? FileManager.default.removeItem(at: temporary) }
  }

  static func validID(_ value: String) -> Bool {
    (1...64).contains(value.utf8.count) && value.utf8.allSatisfy {
      (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
        || [43, 45, 46, 95].contains($0)
    }
  }

  static func decode(_ value: String) -> Data? {
    Data(base64Encoded: value + String(repeating: "=", count: (4 - value.utf8.count % 4) % 4))
  }

  static func validName(_ name: String) -> Bool {
    !name.isEmpty && name.utf8.count <= 4096 && !name.utf8.contains(0)
      && name.split(separator: "/").allSatisfy { $0 != ".." && $0 != "." && $0.utf8.count <= 255 }
  }

  func approve(_ url: URL) throws {
    guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
    if offer.direction == .save {
      let temp = url.deletingLastPathComponent().appendingPathComponent(".terminal-\(token.uuidString)")
      let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
      temporary = temp
      handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    } else {
      let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
      handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      var info = stat()
      guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
        info.st_size >= 0, info.st_size <= 1_073_741_824 else { throw CocoaError(.fileReadUnknown) }
      size = Int(info.st_size)
    }
    selected = url
  }

  func commit() throws {
    guard let temporary, let selected else { throw CocoaError(.fileWriteUnknown) }
    try handle?.close()
    handle = nil
    // link fails atomically if anything already occupies the destination.
    guard Darwin.link(temporary.path, selected.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
  }
}

extension TerminalSession {
  public func cancelFileTransfer() {
    readBroker.submit { [weak self] in
      guard let self, let state = self.fileTransfer else { return }
      self.fileStatus(state.offer.id, "CANCELED")
      self.fileTransfer = nil
      self.flush()
    }
  }

  private func filePacket(_ fields: String) {
    enqueueWrite(Data("\u{1b}]5113;\(fields)\u{1b}\\".utf8))
  }
  private func fileStatus(_ id: String, _ code: String, file: String? = nil, size: Int? = nil) {
    filePacket("ac=status;id=\(id);st=\(Data(code.utf8).base64EncodedString())"
      + (file.map { ";fid=\($0)" } ?? "") + (size.map { ";sz=\($0)" } ?? ""))
  }

  private func askForFile(_ state: FileTransferState) {
    let token = state.token, offer = state.offer
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let answer: @Sendable (URL?) -> Void = { [weak self] url in
        self?.readBroker.submit { [weak self] in
          guard let self, let current = self.fileTransfer, current.token == token,
            current.selected == nil, !self.closed, !self.writeEnded else { return }
          defer { self.flush() }
          guard let url else {
            self.fileStatus(offer.id, "EPERM")
            self.fileTransfer = nil
            return
          }
          do {
            try current.approve(url)
            self.fileStatus(offer.id, "OK")
            if offer.direction == .open, let fid = current.fileID, let size = current.size {
              let name = Data(("/" + url.lastPathComponent).utf8).base64EncodedString()
              self.filePacket("ac=file;id=\(offer.id);fid=\(fid);n=\(name);sz=\(size);st=MQ==;prm=384;mod=0")
              self.filePacket("ac=status;id=\(offer.id);st=T0s=;n=Lw==")
            }
          } catch {
            self.fileStatus(offer.id, "EIO")
            self.fileTransfer = nil
          }
        }
      }
      if let callback = self.onFileTransfer { callback(offer, answer) } else { answer(nil) }
    }
  }

  func receiveFileControl(_ value: String?) {
    guard let value, value.utf8.count <= 16_384 else { fileTransfer = nil; return }
    var fields: [String: String] = [:]
    for field in value.split(separator: ";") {
      let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard pair.count == 2, fields.updateValue(String(pair[1]), forKey: String(pair[0])) == nil else {
        fileTransfer = nil
        return
      }
    }
    guard let id = fields["id"], FileTransferState.validID(id), let action = fields["ac"] else { return }
    if action == "send" || action == "receive" {
      guard fileTransfer == nil else { fileStatus(id, "EBUSY"); return }
      guard fields["pw"] == nil, (fields["q"] ?? "0") == "0",
        action == "send" || fields["sz"] == "1" else { fileStatus(id, "ENOSYS"); return }
      let state = FileTransferState(TerminalFileOffer(direction: action == "send" ? .save : .open, id: id))
      fileTransfer = state
      if action == "send" { askForFile(state) }
      return
    }
    guard let state = fileTransfer, state.offer.id == id else { return }
    func fail(_ code: String) {
      fileStatus(id, code, file: state.fileID)
      fileTransfer = nil
    }
    if action == "cancel" { fileStatus(id, "CANCELED"); fileTransfer = nil; return }
    if action == "finish" {
      guard state.complete else { fail("EINVAL"); return }
      if state.offer.direction == .save {
        do { try state.commit() } catch { fail("EIO"); return }
      }
      fileTransfer = nil
      return
    }
    guard let fid = fields["fid"], FileTransferState.validID(fid), !state.complete,
      !state.streaming else { fail("EINVAL"); return }
    guard (fields["zip"] ?? "none") == "none", (fields["ft"] ?? "regular") == "regular",
      (fields["tt"] ?? "simple") == "simple" else { fail("ENOSYS"); return }
    if action == "file" {
      guard let encoded = fields["n"], let raw = FileTransferState.decode(encoded),
        let name = String(data: raw, encoding: .utf8), FileTransferState.validName(name) else { fail("EINVAL"); return }
      if state.offer.direction == .open {
        if state.fileID == nil { state.fileID = fid; askForFile(state); return }
        guard let url = state.selected, name == "/" + url.lastPathComponent else { fail("EPERM"); return }
        state.fileID = fid
        state.streaming = true
        return
      }
      guard state.selected != nil, state.fileID == nil else { fail("EINVAL"); return }
      if let raw = fields["sz"] {
        guard let size = Int(raw), (0...1_073_741_824).contains(size) else { fail("EFBIG"); return }
        state.size = size
      }
      state.fileID = fid
      fileStatus(id, "STARTED", file: fid)
      return
    }
    guard state.offer.direction == .save, let handle = state.handle, state.fileID == fid,
      action == "data" || action == "end_data", let data = FileTransferState.decode(fields["d"] ?? ""),
      data.count <= 4096, state.bytes + data.count <= (state.size ?? 1_073_741_824) else { fail("EINVAL"); return }
    do { try handle.write(contentsOf: data) } catch { fail("EIO"); return }
    state.bytes += data.count
    state.complete = action == "end_data"
    if state.complete, let size = state.size, size != state.bytes { fail("EINVAL"); return }
    fileStatus(id, state.complete ? "OK" : "PROGRESS", file: fid, size: state.bytes)
    fileProgress(state)
  }

  private func fileProgress(_ state: FileTransferState) {
    guard state.complete || state.bytes - state.lastReport >= 262_144 else { return }
    state.lastReport = state.bytes
    let id = state.offer.id, bytes = state.bytes
    DispatchQueue.main.async { [weak self] in self?.onFileProgress?(id, bytes) }
  }

  func fillFileWrites() {
    guard let state = fileTransfer, state.streaming, let handle = state.handle,
      let fid = state.fileID, let size = state.size else { return }
    do {
      while writeBytes < 32_768 && state.streaming {
        let data = state.bytes == size ? Data() : (try handle.read(upToCount: min(4096, size - state.bytes)) ?? Data())
        guard !data.isEmpty || state.bytes == size else { throw CocoaError(.fileReadCorruptFile) }
        state.bytes += data.count
        state.complete = state.bytes == size
        state.streaming = !state.complete
        let action = state.complete ? "end_data" : "data"
        filePacket("ac=\(action);id=\(state.offer.id);fid=\(fid);d=\(data.base64EncodedString())")
        fileProgress(state)
      }
    } catch {
      fileStatus(state.offer.id, "EIO", file: fid)
      fileTransfer = nil
    }
  }
}
