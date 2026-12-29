import Foundation
import Darwin

struct ResumeRecord: Codable, Equatable, Sendable {
  var rule: String
  var session: String?
  var exact: Bool
  var warned: Bool
}

/// Only the bundled rule table can supply executable/argument templates.
/// Neither persisted state nor a hook may supply a command or launch flags.
struct ResumeRules: Decodable {
  struct Rule: Decodable {
    struct Match: Decodable { var argv0: String }
    struct SessionLookup: Decodable {
      var jsonFile: String
      var key: String
      enum CodingKeys: String, CodingKey { case jsonFile = "json_file", key }
    }
    struct OpenFileLookup: Decodable {
      var directory: String
      var prefix: String?
      var suffix: String?
    }
    struct PidLockLookup: Decodable {
      var directory: String
      var file: String
    }
    struct ArgvSessionLookup: Decodable {
      var options: [String]?
      var subcommands: [String]?
    }
    var id: String
    var label: String
    var match: Match
    var session: SessionLookup?
    var openFile: OpenFileLookup?
    var pidLock: PidLockLookup?
    var argvSession: ArgvSessionLookup?
    var sessionPattern: String
    var resume: [String]
    var guess: [String]
    var warnArgv: [String]
    enum CodingKeys: String, CodingKey {
      case id, label, match, session, resume, guess
      case openFile = "open_file"
      case pidLock = "pid_lock"
      case argvSession = "argv_session"
      case sessionPattern = "session_pattern"
      case warnArgv = "warn_argv"
    }
    func accepts(_ value: String) -> Bool {
      guard !value.isEmpty, value.utf8.count <= 256,
        let expression = try? NSRegularExpression(pattern: sessionPattern) else { return false }
      let range = NSRange(value.startIndex..., in: value)
      return expression.firstMatch(in: value, range: range)?.range == range
    }
    func arguments(for record: ResumeRecord) -> [String]? {
      guard record.rule == id else { return nil }
      if let value = record.session {
        guard accepts(value) else { return nil }
        return resume.map { $0 == "{session}" ? value : $0 }
      }
      return guess
    }
    func sessionFromArguments(_ arguments: [String]) -> String? {
      guard let lookup = argvSession, arguments.count > 1 else { return nil }
      if let options = lookup.options, !options.isEmpty {
        for index in 1..<arguments.count {
          let argument = arguments[index]
          if argument == "--" { break }
          for option in options {
            if argument == option {
              if index + 1 < arguments.count {
                let candidate = arguments[index + 1]
                if accepts(candidate) { return candidate }
              }
            } else if argument.hasPrefix(option + "=") {
              let candidate = String(argument.dropFirst(option.count + 1))
              if accepts(candidate) { return candidate }
            }
          }
        }
      }
      if let subcommands = lookup.subcommands, !subcommands.isEmpty {
        for index in 1..<arguments.count {
          let argument = arguments[index]
          if argument == "--" { break }
          if subcommands.contains(argument) {
            for candidateIndex in (index + 1)..<arguments.count {
              let token = arguments[candidateIndex]
              if token == "--" || token.hasPrefix("-") { continue }
              if accepts(token) { return token }
            }
            break
          }
        }
      }
      return nil
    }
  }
  var version: Int
  var rules: [Rule]
  static let empty = ResumeRules(version: 1, rules: [])

  private static func isValidText(_ value: String, maxBytes: Int, allowEmpty: Bool = false) -> Bool {
    (allowEmpty || !value.isEmpty) && value.utf8.count <= maxBytes
      && !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
  }
  private static func isValidComponent(_ value: String, maxBytes: Int, allowEmpty: Bool = false) -> Bool {
    guard isValidText(value, maxBytes: maxBytes, allowEmpty: allowEmpty) else { return false }
    if value.isEmpty { return true }
    return !value.contains("/") && value != "." && value != ".."
  }
  private static func isValidLookup(_ rule: Rule) -> Bool {
    if let session = rule.session {
      guard isValidText(session.jsonFile, maxBytes: 4096),
        isValidText(session.key, maxBytes: 256) else { return false }
    }
    if let openFile = rule.openFile {
      guard isValidText(openFile.directory, maxBytes: 4096),
        isValidComponent(openFile.prefix ?? "", maxBytes: 256, allowEmpty: true),
        isValidComponent(openFile.suffix ?? "", maxBytes: 256, allowEmpty: true) else { return false }
    }
    if let pidLock = rule.pidLock {
      guard isValidText(pidLock.directory, maxBytes: 4096),
        isValidComponent(pidLock.file, maxBytes: 256) else { return false }
    }
    if let argvSession = rule.argvSession {
      let options = argvSession.options ?? []
      let subcommands = argvSession.subcommands ?? []
      guard !options.isEmpty || !subcommands.isEmpty,
        options.count <= 32, subcommands.count <= 32,
        options.allSatisfy({
          isValidText($0, maxBytes: 256) && $0.hasPrefix("-") && $0.count >= 2
            && !$0.contains(where: \.isWhitespace)
        }),
        subcommands.allSatisfy({
          isValidText($0, maxBytes: 256) && !$0.hasPrefix("-")
            && !$0.contains(where: \.isWhitespace)
        }) else { return false }
    }
    return true
  }

  static func load(_ url: URL?) -> ResumeRules {
    guard let url, let data = try? boundedFile(url, limit: 65_536),
      let table = try? JSONDecoder().decode(ResumeRules.self, from: data), table.version == 1,
      Set(table.rules.map(\.id)).count == table.rules.count,
      table.rules.allSatisfy({ rule in
        !rule.id.isEmpty && rule.id.utf8.count <= 64
          && rule.id.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
          && !rule.match.argv0.isEmpty && rule.match.argv0 == URL(fileURLWithPath: rule.match.argv0).lastPathComponent
          && rule.label.utf8.count <= 256 && !rule.label.unicodeScalars.contains(where: { $0.value < 32 })
          && (try? NSRegularExpression(pattern: rule.sessionPattern)) != nil
          && isValidLookup(rule)
          && rule.resume.contains("{session}") && !rule.guess.contains("{session}")
          && [rule.resume, rule.guess].allSatisfy { arguments in
            !arguments.isEmpty && arguments.count <= 256
              && arguments.allSatisfy { argument in
                !argument.isEmpty && argument.utf8.count <= 8192
                  && !argument.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
                  && (argument == "{session}" || (!argument.contains("{") && !argument.contains("}")))
              } && arguments[0] != "{session}"
          }
      }) else { return .empty }
    return table
  }
  func rule(_ id: String) -> Rule? { rules.first { $0.id == id } }
  func matching(command: String) -> Rule? {
    guard let first = command.split(whereSeparator: \.isWhitespace).first else { return nil }
    return matching(arguments: [String(first)])
  }
  func matching(arguments: [String]) -> Rule? {
    guard let first = arguments.first, !first.isEmpty else { return nil }
    let name = URL(fileURLWithPath: first).lastPathComponent
    return rules.first { $0.match.argv0 == name }
  }
  static func shellCommand(_ arguments: [String]) -> String {
    arguments.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
  }
  static func boundedFile(_ url: URL, limit: Int) throws -> Data {
    try boundedFileWithModified(url, limit: limit).data
  }
  static func boundedFileWithModified(_ url: URL, limit: Int) throws -> (data: Data, modified: (Int, Int)) {
    let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw POSIXError(.ENOENT) }
    defer { Darwin.close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
      info.st_size >= 0, info.st_size <= limit else { throw POSIXError(.EFBIG) }
    var result = Data(), buffer = [UInt8](repeating: 0, count: 4096)
    while result.count <= limit {
      let count = Darwin.read(fd, &buffer, min(buffer.count, limit + 1 - result.count))
      if count == 0 {
        return (result, (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec))
      }
      if count < 0 { if errno == EINTR { continue }; throw POSIXError(.EIO) }
      result.append(contentsOf: buffer.prefix(count))
    }
    throw POSIXError(.EFBIG)
  }
}

final class ResumeSampler: @unchecked Sendable {
  struct Pane { var id: PaneID; var pid: Int32; var hook: URL }
  private let queue = DispatchQueue(label: "terminal.recovery.foreground", qos: .utility)
  let rules: ResumeRules
  let home: URL
  private let commandForTesting: ((Int32) -> String?)?
  private let argumentsForTesting: ((Int32) -> [String]?)?
  private let openFilesForTesting: ((Int32) -> [String])?
  init(
    rules: ResumeRules,
    home: URL,
    commandForTesting: ((Int32) -> String?)? = nil,
    argumentsForTesting: ((Int32) -> [String]?)? = nil,
    openFilesForTesting: ((Int32) -> [String])? = nil
  ) {
    self.rules = rules
    self.home = home
    self.commandForTesting = commandForTesting
    self.argumentsForTesting = argumentsForTesting
    self.openFilesForTesting = openFilesForTesting
  }

  func sample(_ panes: [Pane], completion: @escaping @MainActor ([PaneID: ResumeRecord]) -> Void) {
    queue.async { [self] in
      var records: [PaneID: ResumeRecord] = [:]
      for pane in panes {
        let arguments: [String]?
        if let argumentsForTesting {
          arguments = argumentsForTesting(pane.pid)
        } else if let commandForTesting {
          arguments = commandForTesting(pane.pid).map {
            $0.split(whereSeparator: \.isWhitespace).map(String.init)
          }
        } else {
          arguments = Self.foregroundArguments(pane.pid)
        }
        guard let arguments, !arguments.isEmpty,
          let rule = rules.matching(arguments: arguments) else { continue }
        var session = lookupHook(pane.hook, rule: rule)
        if session == nil, let lookup = rule.session {
          session = lookupJsonFile(lookup, rule: rule, pid: pane.pid)
        }
        if session == nil, let lookup = rule.openFile {
          session = lookupOpenFile(lookup, rule: rule, pid: pane.pid)
        }
        if session == nil, let lookup = rule.pidLock {
          session = lookupPidLock(lookup, rule: rule, pid: pane.pid)
        }
        if session == nil {
          session = rule.sessionFromArguments(arguments)
        }
        let command = arguments.joined(separator: " ")
        records[pane.id] = ResumeRecord(
          rule: rule.id,
          session: session,
          exact: session != nil,
          warned: rule.warnArgv.contains { command.contains($0) }
        )
      }
      DispatchQueue.main.async { completion(records) }
    }
  }

  private func resolvePath(_ raw: String) -> URL {
    if raw == "~" { return home }
    if raw.hasPrefix("~/") { return home.appendingPathComponent(String(raw.dropFirst(2))) }
    return URL(fileURLWithPath: raw)
  }

  private func lookupHook(_ url: URL, rule: ResumeRules.Rule) -> String? {
    guard let data = try? ResumeRules.boundedFile(url, limit: 65_536),
      let hook = try? JSONSerialization.jsonObject(with: data) as? [String: String],
      hook["rule"] == rule.id, let value = hook["session"], rule.accepts(value) else { return nil }
    return value
  }

  private func lookupJsonFile(_ lookup: ResumeRules.Rule.SessionLookup, rule: ResumeRules.Rule, pid: Int32) -> String? {
    let path = lookup.jsonFile.replacingOccurrences(of: "{pid}", with: String(pid))
    let url = resolvePath(path)
    guard let data = try? ResumeRules.boundedFile(url, limit: 65_536),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let value = object[lookup.key] as? String, rule.accepts(value) else { return nil }
    return value
  }

  private static func realPath(_ path: String) -> String? {
    guard let resolved = Darwin.realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  private func lookupOpenFile(_ lookup: ResumeRules.Rule.OpenFileLookup, rule: ResumeRules.Rule, pid: Int32) -> String? {
    let dirURL = resolvePath(lookup.directory)
    var directories = Set([
      dirURL.standardizedFileURL.path,
      dirURL.resolvingSymlinksInPath().standardizedFileURL.path,
    ])
    if let canonical = Self.realPath(dirURL.path) {
      directories.insert(canonical)
    }
    let prefix = lookup.prefix ?? ""
    let suffix = lookup.suffix ?? ""
    let paths = openFilesForTesting.map { $0(pid) } ?? Self.openVnodePaths(pid)
    var matches: Set<String> = []
    for rawPath in paths {
      let url = URL(fileURLWithPath: rawPath).standardizedFileURL
      let parent = url.deletingLastPathComponent().path
      guard directories.contains(parent) else { continue }
      let name = url.lastPathComponent
      guard name.hasPrefix(prefix), name.hasSuffix(suffix),
        name.count >= prefix.count + suffix.count else { continue }
      let start = name.index(name.startIndex, offsetBy: prefix.count)
      let end = name.index(name.endIndex, offsetBy: -suffix.count)
      let candidate = String(name[start..<end])
      if rule.accepts(candidate) { matches.insert(candidate) }
    }
    return matches.count == 1 ? matches.first : nil
  }

  private func lookupPidLock(_ lookup: ResumeRules.Rule.PidLockLookup, rule: ResumeRules.Rule, pid: Int32) -> String? {
    let dirURL = resolvePath(lookup.directory)
    let dirFD = Darwin.open(dirURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK)
    guard dirFD >= 0 else { return nil }
    Darwin.close(dirFD)
    guard let entries = try? FileManager.default.contentsOfDirectory(
      at: dirURL,
      includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
      options: [.skipsHiddenFiles]
    ) else { return nil }
    let maxEntries = 16_384
    var best: (session: String, modified: (Int, Int))?
    var tie = false
    for entry in entries.prefix(maxEntries) {
      let name = entry.lastPathComponent
      guard rule.accepts(name) else { continue }
      guard let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
        values.isDirectory == true, values.isSymbolicLink != true else { continue }
      let lockURL = entry.appendingPathComponent(lookup.file)
      guard let result = try? ResumeRules.boundedFileWithModified(lockURL, limit: 64),
        let text = String(data: result.data, encoding: .utf8),
        let holder = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
        holder == pid else { continue }
      if let current = best {
        if result.modified > current.modified {
          best = (name, result.modified)
          tie = false
        } else if result.modified == current.modified {
          tie = true
        }
      } else {
        best = (name, result.modified)
      }
    }
    return tie ? nil : best?.session
  }

  /// Lists regular-file vnode paths open in `pid` via `libproc`, without
  /// spawning a subprocess. Bounded to avoid large allocations on FD-heavy
  /// processes.
  static func openVnodePaths(_ pid: Int32) -> [String] {
    guard pid > 0 else { return [] }
    let entryStride = MemoryLayout<proc_fdinfo>.stride
    let maxEntries = 16_384
    let required = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard required > 0 else { return [] }
    let capacity = min(maxEntries, Int(required) / entryStride + 64)
    let bufferSize = Int32(capacity * entryStride)
    var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
    let actualBytes = descriptors.withUnsafeMutableBytes { raw in
      proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw.baseAddress, bufferSize)
    }
    guard actualBytes > 0 else { return [] }
    let count = min(capacity, Int(actualBytes) / entryStride)
    let maxVnodes = 4_096
    var inspected = 0
    var paths: [String] = []
    for index in 0..<count {
      let entry = descriptors[index]
      guard entry.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { continue }
      inspected += 1
      if inspected > maxVnodes { break }
      var info = vnode_fdinfowithpath()
      let infoSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
      let filled = proc_pidfdinfo(pid, entry.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, infoSize)
      guard filled == infoSize else { continue }
      guard (info.pvip.vip_vi.vi_stat.vst_mode & UInt16(S_IFMT)) == UInt16(S_IFREG) else { continue }
      let path = withUnsafePointer(to: info.pvip.vip_path) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
          String(cString: $0)
        }
      }
      if !path.isEmpty { paths.append(path) }
    }
    return paths
  }

  /// Reads argv directly from the kernel via `KERN_PROCARGS2` without spawning
  /// a subprocess or reading environment variables. The command text never
  /// leaves this sampler or enters saved state.
  static func foregroundCommand(_ pid: Int32) -> String? {
    guard let arguments = foregroundArguments(pid) else { return nil }
    let command = arguments.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    return command.isEmpty ? nil : command
  }

  static func foregroundArguments(_ pid: Int32) -> [String]? {
    guard pid > 0 else { return nil }
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard Darwin.sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0,
      size > MemoryLayout<Int32>.size, size <= 4 * 1024 * 1024 else { return nil }
    var buffer = [UInt8](repeating: 0, count: size)
    guard Darwin.sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0,
      size > MemoryLayout<Int32>.size else { return nil }
    return buffer.withUnsafeBufferPointer { pointer in
      parseProcArgv2(UnsafeBufferPointer(rebasing: pointer[..<size]))
    }
  }

  static func parseProcArgs2(_ buffer: UnsafeBufferPointer<UInt8>) -> String? {
    guard let arguments = parseProcArgv2(buffer) else { return nil }
    let command = arguments.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !command.isEmpty, command.utf8.count <= 65_536 else { return nil }
    return command
  }

  static func parseProcArgv2(_ buffer: UnsafeBufferPointer<UInt8>) -> [String]? {
    let int32Size = MemoryLayout<Int32>.size
    guard buffer.count > int32Size, let base = buffer.baseAddress else { return nil }
    let argc = UnsafeRawPointer(base).loadUnaligned(as: Int32.self)
    guard argc > 0 else { return nil }
    var index = int32Size
    // Skip NUL-terminated exec_path.
    while index < buffer.count && buffer[index] != 0 { index += 1 }
    guard index < buffer.count else { return nil }
    // Skip one or more NUL padding bytes between exec_path and argv[0].
    while index < buffer.count && buffer[index] == 0 { index += 1 }
    guard index < buffer.count else { return nil }
    // Read exactly argc NUL-terminated argv strings; never read envp.
    let maximumBytes = 65_536
    var arguments: [String] = []
    arguments.reserveCapacity(min(Int(argc), 64))
    var totalBytes = 0
    for _ in 0..<argc {
      guard index < buffer.count else { return nil }
      let start = index
      while index < buffer.count && buffer[index] != 0 { index += 1 }
      guard index < buffer.count else { return nil }
      let length = index - start
      if length > 0 {
        let separatorBytes = arguments.isEmpty ? 0 : 1
        guard totalBytes + separatorBytes + length <= maximumBytes else { return nil }
        guard let argument = String(bytes: buffer[start..<index], encoding: .utf8) else { return nil }
        arguments.append(argument)
        totalBytes += separatorBytes + length
      }
      index += 1
    }
    return arguments.isEmpty ? nil : arguments
  }
}
