import Foundation
import TerminalEngine
import TerminalInterop

/// The children every session has started and not yet reaped, including those
/// of panes that are already closed. Quitting waits for this to empty, so a
/// child that ignores the hang-up is still killed by its session first.
package enum LiveChildren {
  private static let group = DispatchGroup()
  static func started() { group.enter() }
  static func ended() { group.leave() }
  /// Calls `handler` once, off the main thread, when no child remains.
  package static func whenNoneRemain(_ handler: @escaping @Sendable () -> Void) {
    group.notify(queue: .global(qos: .userInteractive), execute: handler)
  }
}

/// How a session's child ended, for deciding what becomes of its pane.
public struct SessionEnd: Sendable {
  /// Whether the child exited with status zero or the transport ended without error.
  public let exitedCleanly: Bool
  /// From the start of the session, not of the child: a shell started ahead
  /// of the app is adopted later.
  public let seconds: Double
  package let ranLoginShell: Bool
  /// The status `waitpid` gave for the child.
  package var waitStatus: Int32 = 0
  /// False for a session over a transport.
  package var hadChild = true
  /// The error a transport ended its connection with, if it gave one.
  public var transportError: (any Error)? = nil
  /// The child's exit code, or nil when a signal ended it.
  public var exitCode: Int32? { hadChild && waitStatus & 0x7f == 0 ? (waitStatus >> 8) & 0xff : nil }
  /// The signal that ended the child, or nil when it exited by itself.
  public var terminatingSignal: Int32? {
    let signal = waitStatus & 0x7f
    return signal != 0 && signal != 0x7f ? signal : nil
  }

  /// A shell that was left, by `exit` or end of input, takes its pane with
  /// it. One that fails as it starts stays, so what it printed can be read;
  /// so does any other command, whose output is the point of running it.
  public var closesPane: Bool { ranLoginShell && (exitedCleanly || seconds >= 1) }
}

/// Why a session's child did not start. After `engineUnavailable`,
/// `invalidArguments` or `spawn` there is no child and the session never
/// reports an end. After `stage` or `handshake` the launcher itself exits,
/// and the end follows as for any child; a launch without a launcher has no
/// child after `stage` and reports no end.
public enum SessionLaunchFailure: Error, Equatable, Sendable {
  /// What the launcher was doing when it failed.
  public enum Stage: Int32, Sendable {
    /// Setting up the status pipe descriptor between host and launcher.
    case statusDescriptor = 1
    /// Attaching the new PTY as the child's controlling terminal.
    case controllingTerminal
    /// Changing into the requested working directory (`cwd`).
    case workingDirectory
    /// Resetting inherited signal handlers for the child process.
    case signals
    /// Executing the target program (`execve`).
    case execute
  }
  /// The emulator could not be created.
  case engineUnavailable
  /// The launch has no arguments, or more than a launch accepts.
  case invalidArguments
  /// The PTY or the launcher could not be started; `errno` says why.
  case spawn(errno: Int32)
  /// The launcher started and failed at `stage`. A missing program fails at
  /// `.execute`, a missing directory at `.workingDirectory`.
  case stage(Stage?, errno: Int32)
  /// The launcher's report could not be read.
  case handshake
}

/// Describes the child process to launch on a new PTY for a `TerminalSession`.
public struct LaunchSpec: Equatable, Sendable {
  /// Absolute path to the executable to run.
  public let executable: String
  /// Argument vector (`argv`), including the program name as its first element.
  public let arguments: [String]
  /// Initial working directory for the child process.
  public let cwd: String
  /// The path of the `TerminalLauncher` helper, or nil to start the program
  /// with no helper.
  public let launcher: String?
  /// Directory containing the bundled `zsh`, `bash` and `fish` integrations.
  /// With nil, resources are discovered beside the launcher or in the package. Hosts
  /// carrying resources elsewhere can supply their own absolute directory.
  public var shellIntegrationDirectory: String?
  /// Variables set for the child, replacing what it would otherwise get.
  /// The child inherits the host's environment, with `TERM`, `COLORTERM`,
  /// `TERM_PROGRAM` and `LANG` set by the terminal and the variables that
  /// describe another terminal removed. `TERM_PROGRAM` is `HelgeTerminal`
  /// unless named here.
  public var environment: [String: String] = [:]
  /// Creates a launch specification for a child process on a PTY.
  public init(executable: String, arguments: [String], cwd: String, launcher: String? = nil,
              environment: [String: String] = [:], shellIntegrationDirectory: String? = nil) {
    self.executable = executable
    self.arguments = arguments
    self.cwd = cwd
    self.launcher = launcher
    self.environment = environment
    self.shellIntegrationDirectory = shellIntegrationDirectory
  }
  /// Whether the arguments are within what a launch accepts.
  public var isValid: Bool {
    !arguments.isEmpty && arguments.count <= 256
      && arguments.reduce(0, { $0 + $1.utf8.count }) <= 1_048_576
  }
  /// Starts the child on a new PTY of the given size.
  package func spawn(columns: Int, rows: Int) -> TerminalProcess {
    let integration = preparedShellIntegration()
    var argv = integration.arguments.map { strdup($0) } + [nil]
    var extra = integration.environment.sorted { $0.key < $1.key }.map { strdup($0.key + "=" + $0.value) } + [nil]
    defer {
      for value in argv { free(value) }
      for value in extra { free(value) }
    }
    return argv.withUnsafeMutableBufferPointer { argv in
      extra.withUnsafeMutableBufferPointer { extra in
        helge_terminal_spawn_environment(
          launcher, executable, cwd, UInt16(columns), UInt16(rows), argv.baseAddress, extra.baseAddress)
      }
    }
  }
  /// The user's login shell, started with `-l`.
  public static func loginShell(cwd: String, launcher: String? = nil) -> LaunchSpec {
    let executable = loginShellPath
    return LaunchSpec(executable: executable, arguments: [executable, "-l"], cwd: cwd, launcher: launcher)
  }
  package static var loginShellPath: String { ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh" }
  /// Whether this starts the user's login shell, as `loginShell` does.
  package var isLoginShell: Bool { executable == Self.loginShellPath && arguments == [executable, "-l"] }
}
package final class ClipboardWriteRequest {
  package let credential: KittyClipboard.Credential?
  package let sessionID: UUID
  /// The text: OSC 52's, or an OSC 5522 write's text/plain (empty without one).
  package let data: Data
  /// Every MIME type of the write; OSC 52's is text/plain alone.
  package let items: [ClipboardItem]
  private let live: () -> Bool
  private let completion: (Bool, @escaping @MainActor (Bool) -> Void) -> Void
  private var resolved = false
  package init(sessionID: UUID, data: Data, items: [ClipboardItem]? = nil, credential: KittyClipboard.Credential? = nil, live: @escaping () -> Bool,
       completion: @escaping (Bool, @escaping @MainActor (Bool) -> Void) -> Void) {
    self.sessionID = sessionID; self.data = data; self.live = live; self.completion = completion
    self.credential = credential
    self.items = items ?? [.text(data)]
  }
  package var isLive: Bool { live() }
  package func resolve(_ allowed: Bool, _ result: @escaping @MainActor (Bool) -> Void) {
    guard !resolved else { return }
    resolved = true
    completion(allowed, result)
  }
}

// The PTY and emulator handle are confined to this queue. Main receives immutable decoded values.

/// A program's request to read the clipboard with OSC 5522. The host
/// answers once, on the main thread; a request it drops is refused.
package final class ClipboardReadRequest {
  package let credential: KittyClipboard.Credential?
  package let sessionID: UUID
  /// The MIME types asked for, or nil to ask which there are.
  package let types: [String]?
  /// The one-time password of a paste event the program sent, if any.
  package let password: String?
  private let live: () -> Bool
  private let send: (Data) -> Void
  private var answered = false
  package init(
    sessionID: UUID,
    read: KittyClipboard.Read,
    live: @escaping () -> Bool = { true },
    send: @escaping (Data) -> Void
  ) {
    self.sessionID = sessionID; types = read.types; password = read.password; credential = read.credential
    self.live = live; self.send = send
  }
  package var isLive: Bool { live() }
  deinit { if !answered { send(KittyClipboard.readReply(items: nil)) } }
  /// Answers a listing request with the MIME types on the clipboard.
  package func answer(types: [String]) { reply(KittyClipboard.readReply(types: types)) }
  /// Answers with the data asked for, or refuses with nil.
  package func answer(items: [ClipboardItem]?) { reply(KittyClipboard.readReply(items: items)) }
  private func reply(_ data: Data) {
    guard !answered else { return }
    answered = true
    send(data)
  }
}
