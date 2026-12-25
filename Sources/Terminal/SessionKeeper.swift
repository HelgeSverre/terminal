import Darwin
import Foundation
import TerminalInterop
import TerminalHost

/// Holds the PTYs of running programs while the app that showed them is
/// replaced. The app starts one keeper as it leaves; the keeper does nothing
/// but keep the descriptors open, so no program is hung up, and gives them
/// to the next app that asks. It never reads a PTY: a program that writes
/// meanwhile waits, as it would behind a slow terminal.
///
/// The keeper is this executable in another role, so there is no second
/// binary to ship. It runs before AppKit is touched and has no window.
enum SessionKeeper {
  static let flag = "--session-keeper"
  private static let request: UInt8 = 0x63, acknowledgement: UInt8 = 0x6b
  private static let probe: UInt8 = 0x70, discard: UInt8 = 0x64
  /// The first inherited descriptor; the rest follow it.
  private static let firstDescriptor: Int32 = 3
  /// `sockaddr_un.sun_path` holds 104 bytes with its terminator.
  static let maximumSocketPath = 103

  /// Becomes the keeper when the arguments ask for it, and never returns.
  /// Arguments: the flag, the socket path, seconds to wait, descriptor count.
  static func runIfRequested(_ arguments: [String] = CommandLine.arguments) {
    guard (5...6).contains(arguments.count), arguments[1] == flag, let seconds = Int(arguments[3]), (1...86_400).contains(seconds),
      let count = Int32(arguments[4]), count > 0, count <= 1024 else { return }
    let directory = arguments.count == 6 ? URL(fileURLWithPath: arguments[5], isDirectory: true) : nil
    let descriptors = (0..<count).map { firstDescriptor + $0 }
    exit(keep(socketPath: arguments[2], seconds: seconds, descriptors: descriptors, quitDirectory: directory))
  }

  private static func keep(socketPath: String, seconds: Int, descriptors: [Int32], quitDirectory: URL?) -> Int32 {
    // The app that started the keeper is leaving; nothing of its ending may
    // end the keeper too.
    signal(SIGHUP, SIG_IGN); signal(SIGPIPE, SIG_IGN); signal(SIGINT, SIG_IGN)
    // Told to end, it leaves by the same way out, which removes its socket.
    // The app may have started it with that signal held back.
    var none = sigset_t()
    sigemptyset(&none)
    sigprocmask(SIG_SETMASK, &none, nil)
    signal(SIGTERM) { _ in keeperToldToEnd = 1 }
    guard let listener = listen(socketPath) else { return 1 }
    var quitManifest: HandoffManifest?
    var claimed = false
    defer {
      unlink(socketPath)
      descriptors.forEach { close($0) }
      if !claimed, let quitDirectory {
        QuitHandoff.removeExpired(directory: quitDirectory, socket: socketPath)
        if let quitManifest { endPrograms(quitManifest.panes) }
      }
    }
    func now() -> UInt64 {
      // The raw monotonic clock advances during sleep. Update keepers use
      // their original uptime clock.
      quitDirectory == nil ? DispatchTime.now().uptimeNanoseconds : clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
    }
    let deadline = now() + UInt64(seconds) * 1_000_000_000
    while true {
      if quitManifest == nil, let quitDirectory,
        let manifest = SessionHandoffCoordinator.manifest(in: quitDirectory), manifest.socket == socketPath {
        quitManifest = manifest
      }
      if let quitManifest, !QuitHandoff.hasLivePrograms(quitManifest) { return 2 }
      guard keeperToldToEnd == 0 else { return 3 }
      let current = now()
      // Unclaimed: closing the descriptors, by exiting, hangs the programs up
      // as closing their windows would have.
      guard current < deadline else { return 2 }
      var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
      guard poll(&waiting, 1, Int32(min(1000, (deadline - current) / 1_000_000 + 1))) > 0 else { continue }
      let client = accept(listener, nil, nil)
      guard client >= 0 else { continue }
      defer { close(client) }
      var user: uid_t = 0, group: gid_t = 0
      guard getpeereid(client, &user, &group) == 0, user == getuid() else { continue }
      configure(client)
      guard let command = byte(from: client, milliseconds: 5_000), now() < deadline else { continue }
      switch command {
      case probe: _ = sendByte(acknowledgement, to: client); continue
      case discard:
        // Read the identities before acknowledging; the caller may then
        // remove the manifest before the keeper finishes closing.
        if quitManifest == nil, let quitDirectory,
          let manifest = SessionHandoffCoordinator.manifest(in: quitDirectory), manifest.socket == socketPath {
          quitManifest = manifest
        }
        _ = sendByte(acknowledgement, to: client)
        return 4
      case request: break
      default: continue
      }
      guard descriptors.allSatisfy({ helge_descriptor_send(client, $0) }) else { continue }
      // The descriptors are let go only when the receiver says it has them.
      if byte(from: client, milliseconds: 10_000) == acknowledgement {
        claimed = true
        return 0
      }
    }
  }
  private static func endPrograms(_ panes: [HandoffManifest.Pane]) {
    let running = panes.filter { $0.started > 0 && ProcessIdentity.holds($0.pid, startedAt: $0.started) }
    guard !running.isEmpty else { return }
    for pane in running { kill(pane.pid, SIGHUP) }
    // Match normal session closure for a program that ignores hangup.
    for _ in 0..<20 {
      usleep(100_000)
      if !running.contains(where: { ProcessIdentity.holds($0.pid, startedAt: $0.started) }) { return }
    }
    for pane in running where ProcessIdentity.holds(pane.pid, startedAt: pane.started) { kill(pane.pid, SIGKILL) }
  }

  private static func byte(from client: Int32, milliseconds: Int32) -> UInt8? {
    var value: UInt8 = 0
    var waiting = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
    guard poll(&waiting, 1, milliseconds) > 0, read(client, &value, 1) == 1 else { return nil }
    return value
  }

  private static func address(_ path: String) -> sockaddr_un? {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard !bytes.isEmpty, bytes.count <= maximumSocketPath else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    return address
  }
  private static func listen(_ path: String) -> Int32? {
    guard var address = address(path) else { return nil }
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return nil }
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard bound == 0 else { close(descriptor); return nil }
    guard chmod(path, 0o600) == 0, Darwin.listen(descriptor, 4) == 0 else {
      close(descriptor)
      unlink(path)
      return nil
    }
    return descriptor
  }

  /// Starts a keeper holding `descriptors` and returns its process, once it
  /// is listening. The caller still owns its own copies.
  static func start(executable: String, socketPath: String, seconds: Int, descriptors: [Int32],
                    quitDirectory: URL? = nil) -> pid_t? {
    guard !descriptors.isEmpty, address(socketPath) != nil else { return nil }
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
    defer { posix_spawn_file_actions_destroy(&actions) }
    guard posix_spawnattr_init(&attributes) == 0 else { return nil }
    defer { posix_spawnattr_destroy(&attributes) }
    // Copies above the target range first, so that placing one descriptor
    // cannot overwrite another that is still to be placed.
    let base = firstDescriptor + Int32(descriptors.count)
    var copies: [Int32] = []
    defer { copies.forEach { close($0) } }
    for descriptor in descriptors {
      let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, base)
      guard copy >= 0 else { return nil }
      copies.append(copy)
    }
    let null = open("/dev/null", O_RDWR | O_CLOEXEC)
    guard null >= 0 else { return nil }
    defer { close(null) }
    for target in 0..<firstDescriptor { posix_spawn_file_actions_adddup2(&actions, null, target) }
    for (index, copy) in copies.enumerated() {
      posix_spawn_file_actions_adddup2(&actions, copy, firstDescriptor + Int32(index))
    }
    // Its own session: the keeper belongs to no terminal and no job.
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
    let arguments = [executable, flag, socketPath, String(seconds), String(descriptors.count)] + (quitDirectory.map { [$0.path] } ?? [])
    var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    var pid: pid_t = 0
    guard posix_spawn(&pid, executable, &actions, &attributes, &argv, environ) == 0 else { return nil }
    // Listening is the keeper's word that it holds the descriptors.
    for _ in 0..<200 {
      if let probe = connect(socketPath) { close(probe); return pid }
      var status: Int32 = 0
      if waitpid(pid, &status, WNOHANG) == pid { return nil }
      usleep(10_000)
    }
    kill(pid, SIGKILL)
    return nil
  }

  /// Outcome of probing or discarding a keeper over its Unix domain socket.
  enum Response {
    /// The keeper answered the request.
    case answered
    /// No keeper is listening (the socket is missing or refused the connection).
    case gone
    /// A keeper may still be alive (slow to answer or another error).
    case unresponsive
  }

  private enum Connection {
    case open(Int32)
    case gone
    case failed
  }

  private static func openConnection(_ path: String) -> Connection {
    guard var address = address(path) else { return .failed }
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return .failed }
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard connected == 0 else {
      let error = errno
      close(descriptor)
      return (error == ENOENT || error == ECONNREFUSED) ? .gone : .failed
    }
    _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
    var user: uid_t = 0, group: gid_t = 0
    guard getpeereid(descriptor, &user, &group) == 0, user == getuid() else { close(descriptor); return .failed }
    configure(descriptor)
    return .open(descriptor)
  }

  private static func connect(_ path: String) -> Int32? {
    if case .open(let descriptor) = openConnection(path) { return descriptor }
    return nil
  }

  private static func configure(_ client: Int32) {
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    var noSignal: Int32 = 1
    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
  }

  private static func sendByte(_ command: UInt8, to client: Int32) -> Bool {
    var value = command
    return write(client, &value, 1) == 1
  }

  private static func ask(_ command: UInt8, socketPath: String) -> Response {
    switch openConnection(socketPath) {
    case .gone: return .gone
    case .failed: return .unresponsive
    case .open(let client):
      defer { close(client) }
      return sendByte(command, to: client) && byte(from: client, milliseconds: 1_000) == acknowledgement
        ? .answered : .unresponsive
    }
  }

  static func probe(socketPath: String) -> Response { ask(probe, socketPath: socketPath) }
  static func discard(socketPath: String) -> Response { ask(discard, socketPath: socketPath) }

  /// Takes `count` descriptors from the keeper at `socketPath`, which then
  /// exits. Nil when no keeper answers or it holds something else.
  static func claim(socketPath: String, count: Int) -> [Int32]? {
    guard count > 0, let client = connect(socketPath) else { return nil }
    defer { close(client) }
    guard sendByte(request, to: client) else { return nil }
    var descriptors: [Int32] = []
    for _ in 0..<count {
      let descriptor = helge_descriptor_receive(client)
      guard descriptor >= 0 else { descriptors.forEach { close($0) }; return nil }
      _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
      descriptors.append(descriptor)
    }
    guard sendByte(acknowledgement, to: client) else { descriptors.forEach { close($0) }; return nil }
    return descriptors
  }
}

/// Set by the keeper's SIGTERM handler, which may do nothing else.
nonisolated(unsafe) private var keeperToldToEnd: sig_atomic_t = 0
