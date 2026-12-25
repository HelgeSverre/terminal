import AppKit
import TerminalEngine
import TerminalHost
import TerminalUI

/// What one app leaves for the next: the windows as recovery saves them, and
/// for each pane whose program is still running, where its terminal state is
/// and which of the keeper's descriptors is its PTY.
struct HandoffManifest: Codable {
  struct Pane: Codable {
    var id: PaneID
    /// Position among the keeper's descriptors.
    var index: Int
    var pid: Int32
    /// When that process started: a number alone can come to name another.
    var started: UInt64
    var columns: Int
    var rows: Int
    var executable: String
    var arguments: [String]
    var cwd: String
    var environment: [String: String]
  }
  var version = 1
  var created = Date()
  var appBuild: String
  var socket: String
  var descriptorCount: Int
  var layout: SessionLayout
  var panes: [Pane]
}

enum SessionHandoffLocation {
  /// The preference that controls handoff for an installed copy. It is on
  /// unless turned off:
  /// `defaults write no.helgesverre.terminal KeepSessionsAcrossRelaunch -bool false`.
  static let preference = "KeepSessionsAcrossRelaunch"
  static var isEnabled: Bool { UserDefaults.standard.object(forKey: preference) as? Bool ?? true }
  /// Where handoffs are left: where `--handoff-directory` says, or, for an
  /// installed copy with the preference on, beside its recovery state. A
  /// copy with neither does not hand off, so a development build cannot
  /// take an installed app's panes.
  static func directory(arguments: [String], bundle: URL, home: URL,
                        enabled: Bool = isEnabled) -> URL? {
    #if TERMINAL_DIAGNOSTICS
    if let rehearsal = UpdateRehearsal.current { return rehearsal.handoffDirectory }
    #endif
    let args = Array(arguments.dropFirst().prefix { $0 != "--execute" })
    if let index = args.firstIndex(of: "--handoff-directory") {
      guard args.indices.contains(index + 1), !args[index + 1].isEmpty, !args[index + 1].hasPrefix("--") else { return nil }
      return URL(fileURLWithPath: args[index + 1], isDirectory: true).standardizedFileURL
    }
    guard enabled else { return nil }
    return StateLocation.directory(arguments: arguments, bundle: bundle, home: home)?
      .deletingLastPathComponent().appendingPathComponent("Handoff", isDirectory: true)
  }
}

/// Moves running programs from this app to the one that replaces it.
enum SessionHandoffCoordinator {
  struct Adoption {
    let handoff: SessionHandoff
    let launch: LaunchSpec
  }
  struct Claimed {
    let layout: SessionLayout
    var adoptions: [PaneID: Adoption]
  }
  enum Outcome {
    /// The keeper holds every running program and the manifest is written.
    case handedOff
    /// Nothing was given up; every session works as before.
    case unchanged
    /// The sessions were given up but nothing can take them: their programs
    /// are hung up, as when their windows close.
    case lost
  }
  /// How long a keeper waits for the next app before it lets the programs go.
  static let keeperSeconds = 900
  static let manifestName = "manifest.json"
  private static let maximumBytes = 64 * 1024 * 1024

  static func manifest(in directory: URL) -> HandoffManifest? {
    guard let data = read(directory.appendingPathComponent(manifestName)),
      let manifest = try? JSONDecoder().decode(HandoffManifest.self, from: data),
      manifest.version == 1, manifest.layout.isValid, (1...1024).contains(manifest.descriptorCount)
    else { return nil }
    return manifest
  }

  /// Takes what a previous app left, if anything. Whatever happens, the
  /// directory is emptied: a handoff is claimed once.
  static func claim(directory: URL?, preserveOnTransferFailure: Bool = false) -> Claimed? {
    guard let directory, FileManager.default.fileExists(atPath: directory.appendingPathComponent(manifestName).path) else { return nil }
    var consume = !preserveOnTransferFailure
    defer { if consume { try? FileManager.default.removeItem(at: directory) } }
    #if TERMINAL_DIAGNOSTICS
    // A smoke run keeps what it claimed, to compare with what it shows.
    if CommandLine.arguments.contains(HandoffSmoke.flag) || UpdateRehearsal.current != nil {
      let kept = directory.deletingLastPathComponent().appendingPathComponent("claimed-\(Int(Date().timeIntervalSince1970))")
      try? FileManager.default.copyItem(at: directory, to: kept)
    }
    #endif
    guard let manifest = manifest(in: directory),
      let descriptors = SessionKeeper.claim(socketPath: manifest.socket, count: manifest.descriptorCount)
    else { return nil }
    consume = true
    var unused = Set(descriptors.indices)
    var adoptions: [PaneID: Adoption] = [:]
    let known = Set(manifest.layout.windows.flatMap { $0.root.panes })
    for pane in manifest.panes where descriptors.indices.contains(pane.index) && unused.contains(pane.index) {
      // A program that ended meanwhile leaves a pane for a new shell.
      guard known.contains(pane.id), adoptions[pane.id] == nil, pane.started > 0,
        ProcessIdentity.holds(pane.pid, startedAt: pane.started),
        let content = read(directory.appendingPathComponent(pane.id.string + ".content")),
        let state = read(directory.appendingPathComponent(pane.id.string + ".state")) else { continue }
      unused.remove(pane.index)
      adoptions[pane.id] = Adoption(
        handoff: SessionHandoff(descriptor: descriptors[pane.index], processIdentifier: pane.pid,
          processStart: pane.started, terminal: TerminalHandoff(columns: pane.columns, rows: pane.rows, content: content, state: state)),
        launch: LaunchSpec(executable: pane.executable, arguments: pane.arguments, cwd: pane.cwd,
          launcher: LaunchSpec.bundledLauncher, environment: pane.environment))
    }
    for index in unused { Darwin.close(descriptors[index]) }
    return adoptions.isEmpty ? nil : Claimed(layout: manifest.layout, adoptions: adoptions)
  }

  /// Leaves every running program with a keeper and a manifest in
  /// `directory`. Once handed off, the windows show what they had and their
  /// programs belong to the keeper; the app should end.
  @MainActor static func handOff(
    windows: [TerminalWindow], directory: URL, quitSeconds: Int? = nil,
    executable: String? = Bundle.main.executablePath,
    completion: @escaping @MainActor (Outcome) -> Void
  ) {
    let saved = windows.compactMap { $0.layout() }
    let key = (NSApp.keyWindow?.windowController as? TerminalWindow).flatMap { UUID(uuidString: $0.automationID) }
    let layout = SessionLayout(appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
                               windows: saved, keyWindow: key)
    let panes = windows.flatMap(\.panes)
    guard layout.isValid, !panes.isEmpty, let executable,
      let socket = socketPath() else { return completion(.unchanged) }
    do {
      try? FileManager.default.removeItem(at: directory)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                              attributes: [.posixPermissions: 0o700])
    } catch { return completion(.unchanged) }

    // First a copy of every PTY for the keeper. Until it holds them, every
    // session is untouched and a failure costs nothing.
    var copies: [(pane: TerminalCanvasView, descriptor: Int32)] = []
    var pending = panes.count
    for pane in panes {
      pane.session.duplicatePTY { descriptor in
        if let descriptor { copies.append((pane, descriptor)) }
        pending -= 1
        guard pending == 0 else { return }
        defer { copies.forEach { Darwin.close($0.descriptor) } }
        guard !copies.isEmpty, let keeper = SessionKeeper.start(executable: executable, socketPath: socket,
          seconds: quitSeconds ?? keeperSeconds, descriptors: copies.map(\.descriptor),
          quitDirectory: quitSeconds == nil ? nil : directory) else {
          try? FileManager.default.removeItem(at: directory)
          return completion(.unchanged)
        }
        detach(copies.map(\.pane), keeper: keeper, layout: layout, socket: socket, directory: directory,
               requireAllSnapshots: quitSeconds != nil, completion: completion)
      }
    }
  }

  @MainActor private static func detach(
    _ panes: [TerminalCanvasView], keeper: pid_t, layout: SessionLayout, socket: String, directory: URL,
    requireAllSnapshots: Bool, completion: @escaping @MainActor (Outcome) -> Void
  ) {
    var detached: [(pid: Int32, started: UInt64)] = []
    var records: [HandoffManifest.Pane] = []
    var pending = panes.count
    for (index, pane) in panes.enumerated() {
      let launch = pane.session.launch
      pane.session.detachForHandoff { handoff in
        if let handoff {
          detached.append((handoff.processIdentifier, handoff.processStart))
          // The keeper has its own copy of this PTY.
          Darwin.close(handoff.descriptor)
          if let launch, let id = UUID(uuidString: pane.automationID).map(PaneID.init),
            write(handoff.terminal.content, to: directory.appendingPathComponent(id.string + ".content")),
            write(handoff.terminal.state, to: directory.appendingPathComponent(id.string + ".state")) {
            records.append(HandoffManifest.Pane(
              id: id, index: index, pid: handoff.processIdentifier, started: handoff.processStart,
              columns: handoff.terminal.columns, rows: handoff.terminal.rows,
              executable: launch.executable, arguments: launch.arguments, cwd: launch.cwd,
              environment: launch.environment))
          }
        }
        pending -= 1
        guard pending == 0 else { return }
        let manifest = HandoffManifest(
          appBuild: layout.appBuild, socket: socket, descriptorCount: panes.count, layout: layout, panes: records)
        guard !records.isEmpty, !requireAllSnapshots || records.count == detached.count, let data = try? JSONEncoder().encode(manifest),
          write(data, to: directory.appendingPathComponent(manifestName)) else {
          // Nothing will ask the keeper for what it holds. Ending it now
          // hangs the programs up at once, not when its wait runs out.
          kill(keeper, SIGTERM)
          try? FileManager.default.removeItem(at: directory)
          if requireAllSnapshots {
            for program in detached where ProcessIdentity.holds(program.pid, startedAt: program.started) {
              kill(program.pid, SIGKILL)
            }
          }
          return completion(requireAllSnapshots && detached.isEmpty ? .unchanged : .lost)
        }
        completion(.handedOff)
      }
    }
  }

  /// A socket path short enough for `sockaddr_un`: in this user's own
  /// temporary directory, or in `/tmp` when that path is too long. The
  /// keeper makes the socket for its owner only and checks who connects.
  private static func socketPath() -> String? {
    let name = "helge-terminal-\(UUID().uuidString.prefix(8)).sock"
    let temporary = (NSTemporaryDirectory() as NSString).appendingPathComponent(name)
    if temporary.utf8.count <= SessionKeeper.maximumSocketPath { return temporary }
    let fallback = "/tmp/\(getuid())-\(name)"
    return fallback.utf8.count <= SessionKeeper.maximumSocketPath ? fallback : nil
  }
  private static func read(_ url: URL) -> Data? {
    guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
      size <= maximumBytes else { return nil }
    return try? Data(contentsOf: url)
  }
  private static func write(_ data: Data, to url: URL) -> Bool {
    guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
    return true
  }
}
