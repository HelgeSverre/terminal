import Foundation
#if SWIFT_PACKAGE
import CryptoKit
#endif

private final class ShellIntegrationResourceAnchor {}

/// The package's shell hooks, for a host packaging or configuring a launcher.
/// Libraries use embedded resources under SwiftPM or their own bundle in
/// manually linked builds; the host's main bundle is never inspected.
public enum TerminalShellIntegration {
  #if SWIFT_PACKAGE
  private static let lock = NSLock()
  // Guarded exclusively by `lock`; caches the materialized directory URL after disk setup.
  nonisolated(unsafe) private static var materializedURL: URL?

  private static let embeddedFiles: [(path: String, bytes: [UInt8])] = [
    ("zsh/.zshenv", PackageResources._zshenv),
    ("zsh/.zprofile", PackageResources._zprofile),
    ("zsh/.zshrc", PackageResources._zshrc),
    ("zsh/hooks.zsh", PackageResources.hooks_zsh),
    ("zsh/restore.zsh", PackageResources.restore_zsh),
    ("zsh/save.zsh", PackageResources.save_zsh),
    ("bash/rc.bash", PackageResources.rc_bash),
    ("bash/hooks.bash", PackageResources.hooks_bash),
    ("fish/hooks.fish", PackageResources.hooks_fish),
  ]

  private static let contentHash: String = {
    var hasher = SHA256()
    for entry in embeddedFiles {
      hasher.update(data: Data(entry.path.utf8))
      hasher.update(data: Data([0]))
      hasher.update(data: Data(entry.bytes))
      hasher.update(data: Data([0]))
    }
    return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
  }()

  private static func allFilesPresent(in root: URL) -> Bool {
    let fm = FileManager.default
    return embeddedFiles.allSatisfy { fm.isReadableFile(atPath: root.appendingPathComponent($0.path).path) }
  }

  private static func materializeEmbeddedDirectory() -> URL? {
    lock.lock()
    defer { lock.unlock() }
    if let existing = materializedURL, allFilesPresent(in: existing) {
      return existing
    }
    let fm = FileManager.default
    let base = fm.temporaryDirectory
    let target = base.appendingPathComponent("HelgeTerminalShellIntegration-\(contentHash)", isDirectory: true)
    if allFilesPresent(in: target) {
      materializedURL = target
      return target
    }
    let staging = base.appendingPathComponent(
      "HelgeTerminalShellIntegration-\(contentHash)-\(UUID().uuidString)", isDirectory: true)
    do {
      try fm.createDirectory(
        at: staging, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      for entry in embeddedFiles {
        let destination = staging.appendingPathComponent(entry.path)
        try fm.createDirectory(
          at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        try Data(entry.bytes).write(to: destination, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destination.path)
      }
      do {
        try fm.moveItem(at: staging, to: target)
      } catch {
        try? fm.removeItem(at: staging)
        guard allFilesPresent(in: target) else { return nil }
      }
      materializedURL = target
      return target
    } catch {
      try? fm.removeItem(at: staging)
      return nil
    }
  }
  #endif

  /// Root containing `zsh`, `bash` and `fish`. Materialized from embedded
  /// resources under SwiftPM, or read from this library's resource bundle
  /// when linked manually. Nil if resources cannot be located or written.
  public static var directory: URL? {
    #if SWIFT_PACKAGE
    return materializeEmbeddedDirectory()
    #else
    let bundle = Bundle(for: ShellIntegrationResourceAnchor.self)
    guard let url = bundle.url(forResource: "ShellIntegration", withExtension: nil),
          FileManager.default.fileExists(atPath: url.path) else { return nil }
    return url
    #endif
  }
}
