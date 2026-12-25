import AppKit
import TerminalHost

/// Serializes writers and decisions across app instances. A prompt holds only
/// the keeper's identity, so waiting for an answer never reserves the sessions.
enum QuitHandoff {
  static func directory(state: URL?, update: URL?) -> URL? {
    (state ?? update)?.appendingPathExtension("quit")
  }

  static func allowsPrompt(arguments: [String]) -> Bool {
    var arguments = arguments.dropFirst()[...]
    while let option = arguments.popFirst() {
      guard option == "--state-directory" || option == "--handoff-directory",
        let path = arguments.popFirst(), !path.isEmpty, !path.hasPrefix("--")
      else { return false }
    }
    return true
  }

  private static func lock(_ directory: URL) -> Int32? {
    let parent = directory.deletingLastPathComponent()
    do {
      try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    } catch { return nil }
    let descriptor = open(directory.appendingPathExtension("lock").path,
      O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard descriptor >= 0 else { return nil }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      close(descriptor)
      return nil
    }
    return descriptor
  }

  static func hasLivePrograms(_ manifest: HandoffManifest) -> Bool {
    manifest.panes.contains { $0.started > 0 && ProcessIdentity.holds($0.pid, startedAt: $0.started) }
  }

  private static func remove(_ directory: URL) {
    try? FileManager.default.removeItem(at: directory)
  }

  /// Removes a manifest directory and the stale socket left behind by a keeper
  /// that exited without cleaning up (e.g. SIGKILL or a crash).
  private static func removeStale(directory: URL, socket: String) {
    unlink(socket)
    remove(directory)
  }

  static func discover(directory: URL) -> String? {
    guard FileManager.default.fileExists(atPath: directory.path), let descriptor = lock(directory) else { return nil }
    defer { close(descriptor) }
    guard let manifest = SessionHandoffCoordinator.manifest(in: directory) else {
      remove(directory)
      return nil
    }
    switch SessionKeeper.probe(socketPath: manifest.socket) {
    case .answered: break
    case .gone:
      removeStale(directory: directory, socket: manifest.socket)
      return nil
    case .unresponsive:
      return nil
    }
    guard hasLivePrograms(manifest) else {
      switch SessionKeeper.discard(socketPath: manifest.socket) {
      case .answered: remove(directory)
      case .gone: removeStale(directory: directory, socket: manifest.socket)
      case .unresponsive: break
      }
      return nil
    }
    return manifest.socket
  }

  static func claim(directory: URL, socket: String) -> SessionHandoffCoordinator.Claimed? {
    guard let descriptor = lock(directory) else { return nil }
    defer { close(descriptor) }
    guard SessionHandoffCoordinator.manifest(in: directory)?.socket == socket else { return nil }
    return SessionHandoffCoordinator.claim(directory: directory, preserveOnTransferFailure: true)
  }

  /// False means the keeper may still be alive and the choice can be retried.
  static func discard(directory: URL, socket: String) -> Bool {
    guard let descriptor = lock(directory) else { return false }
    defer { close(descriptor) }
    guard SessionHandoffCoordinator.manifest(in: directory)?.socket == socket else { return true }
    switch SessionKeeper.discard(socketPath: socket) {
    case .answered:
      remove(directory)
      return true
    case .gone:
      removeStale(directory: directory, socket: socket)
      return true
    case .unresponsive:
      return false
    }
  }

  static func removeExpired(directory: URL, socket: String) {
    guard let descriptor = lock(directory) else { return }
    defer { close(descriptor) }
    if SessionHandoffCoordinator.manifest(in: directory)?.socket == socket { remove(directory) }
  }

  @MainActor static func handOff(
    windows: [TerminalWindow], directory: URL, seconds: Int,
    executable: String? = Bundle.main.executablePath,
    completion: @escaping @MainActor (SessionHandoffCoordinator.Outcome) -> Void
  ) {
    guard let descriptor = lock(directory) else { return completion(.unchanged) }
    // Another app may have left sessions here. Preserve them until the user
    // makes a launch choice, even if this instance was launched by automation.
    if let manifest = SessionHandoffCoordinator.manifest(in: directory),
      FileManager.default.fileExists(atPath: manifest.socket) {
      if hasLivePrograms(manifest) {
        switch SessionKeeper.probe(socketPath: manifest.socket) {
        case .gone:
          removeStale(directory: directory, socket: manifest.socket)
        case .answered, .unresponsive:
          close(descriptor)
          return completion(.unchanged)
        }
      } else {
        switch SessionKeeper.discard(socketPath: manifest.socket) {
        case .answered:
          remove(directory)
        case .gone:
          removeStale(directory: directory, socket: manifest.socket)
        case .unresponsive:
          close(descriptor)
          return completion(.unchanged)
        }
      }
    }
    SessionHandoffCoordinator.handOff(
      windows: windows, directory: directory, quitSeconds: seconds, executable: executable
    ) { outcome in
      close(descriptor)
      completion(outcome)
    }
  }
}
