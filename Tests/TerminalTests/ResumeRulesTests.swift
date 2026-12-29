import AppKit
import Darwin
import Testing
@testable import TerminalApp

@Suite @MainActor struct ResumeRulesTests {
  private let fixture = #"""
    {"version":1,"rules":[{
      "id":"fake-agent","label":"Fake Agent","match":{"argv0":"fake-agent"},
      "session":{"json_file":"~/lookup/{pid}.json","key":"sessionId"},
      "session_pattern":"^[a-z0-9-]+$",
      "resume":["fake-agent","resume","{session}"],
      "guess":["fake-agent","resume","--last"],"warn_argv":["--wide"]
    }]}
    """#
  private func directory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("resume-rules-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return url
  }
  private func rules(_ directory: URL, text: String? = nil) throws -> ResumeRules {
    let url = directory.appendingPathComponent("rules.json")
    try Data((text ?? fixture).utf8).write(to: url)
    return ResumeRules.load(url)
  }
  @Test func onlyValidatedRuleTemplatesCanConstructCommands() throws {
    let dir = try directory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let table = try rules(dir)
    let rule = try #require(table.rule("fake-agent"))
    #expect(table.matching(command: "/private/tool/fake-agent --wide")?.id == rule.id)
    #expect(table.matching(command: "/bin/zsh -l") == nil)
    #expect(rule.arguments(for: ResumeRecord(rule: rule.id, session: "one-id", exact: true, warned: false)) == ["fake-agent", "resume", "one-id"])
    #expect(rule.arguments(for: ResumeRecord(rule: rule.id, session: nil, exact: false, warned: false)) == ["fake-agent", "resume", "--last"])
    #expect(rule.arguments(for: ResumeRecord(rule: rule.id, session: "one;$(touch /x)", exact: true, warned: false)) == nil)
    #expect(rule.arguments(for: ResumeRecord(rule: "unknown", session: "one-id", exact: true, warned: false)) == nil)
    #expect(ResumeRules.shellCommand(["fake-agent", "one'two", "$(never-execute)"]) == "'fake-agent' 'one'\\''two' '$(never-execute)'")
    #expect(try rules(dir, text: fixture.replacingOccurrences(of: "\"version\":1", with: "\"version\":999")).rules.isEmpty)
    #expect(try rules(dir, text: fixture.replacingOccurrences(of: "\"{session}\"", with: "\"{command}\"")).rules.isEmpty)
  }
  @Test func bundledResumeRulesLoadAndValidateAllShippedAgents() throws {
    let url = TestEnvironment.repository.appendingPathComponent("Resources/Terminal/ResumeRules.json")
    let table = ResumeRules.load(url)
    #expect(Set(table.rules.map(\.id)) == ["claude-code", "codex", "antigravity", "glue"])

    let agy = try #require(table.rule("antigravity"))
    let agyID = "e98517c6-9323-486c-b3d2-2c7c13150331"
    #expect(table.matching(arguments: ["/Users/test/.local/bin/agy"])?.id == "antigravity")
    #expect(agy.arguments(for: ResumeRecord(rule: "antigravity", session: agyID, exact: true, warned: false)) == ["agy", "--resume", agyID])
    #expect(agy.arguments(for: ResumeRecord(rule: "antigravity", session: nil, exact: false, warned: false)) == ["agy", "--continue"])
    #expect(agy.sessionFromArguments(["agy", "--conversation", agyID]) == agyID)
    #expect(agy.sessionFromArguments(["agy", "--resume=\(agyID)"]) == agyID)
    #expect(agy.sessionFromArguments(["agy", "-r", agyID]) == agyID)
    #expect(agy.sessionFromArguments(["agy", "--continue"]) == nil)
    #expect(agy.warnArgv.contains("--dangerously-skip-permissions"))

    let glue = try #require(table.rule("glue"))
    let glueID = "1798512158819-39502-lor4ky"
    #expect(table.matching(arguments: ["/Users/test/.local/bin/glue"])?.id == "glue")
    #expect(glue.arguments(for: ResumeRecord(rule: "glue", session: glueID, exact: true, warned: false)) == ["glue", "--resume", glueID])
    #expect(glue.arguments(for: ResumeRecord(rule: "glue", session: nil, exact: false, warned: false)) == ["glue", "--continue"])
    #expect(glue.sessionFromArguments(["glue", "--resume", glueID]) == glueID)
    #expect(glue.sessionFromArguments(["glue", "-r", glueID]) == glueID)
    #expect(glue.sessionFromArguments(["glue", "--resume=\(glueID)"]) == glueID)
    #expect(glue.sessionFromArguments(["glue", "-r", "not-a-session-id"]) == nil)
    #expect(glue.warnArgv.isEmpty)

    let codex = try #require(table.rule("codex"))
    let codexID = "01a2bf23-3518-7e41-9255-b757b237ce80"
    #expect(codex.sessionFromArguments(["codex", "resume", codexID]) == codexID)
    #expect(codex.sessionFromArguments(["codex", "--sandbox", "danger-full-access", "resume", codexID]) == codexID)
    #expect(codex.sessionFromArguments(["codex", "resume", "--sandbox", "danger-full-access", codexID]) == codexID)
    #expect(codex.sessionFromArguments(["codex", "resume", "--last"]) == nil)
    #expect(codex.sessionFromArguments(["codex", "please resume \(codexID)"]) == nil)

    let claude = try #require(table.rule("claude-code"))
    let claudeID = "0b6c1234-5678-90ab-cdef-1234567890ab"
    #expect(claude.sessionFromArguments(["claude", "--resume", claudeID]) == claudeID)
    #expect(claude.sessionFromArguments(["claude", "-r", claudeID]) == claudeID)
  }
  @Test func exactHooksDisambiguateAndExitedAgentsAreNotOffered() async throws {
    let dir = try directory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let table = try rules(dir)
    let first = PaneID(), second = PaneID(), exited = PaneID()
    let entries = [first, second, exited].enumerated().map { index, id in
      ResumeSampler.Pane(id: id, pid: Int32(index + 1), hook: dir.appendingPathComponent(id.string + ".resume"))
    }
    for (index, entry) in entries.enumerated() {
      try JSONSerialization.data(withJSONObject: ["rule": "fake-agent", "session": "session-\(index)"])
        .write(to: entry.hook)
    }
    let sampler = ResumeSampler(rules: table, home: dir, commandForTesting: { pid in
      pid == 3 ? "/bin/zsh -l" : "/private/bin/fake-agent --wide"
    })
    let records = await withCheckedContinuation { continuation in
      sampler.sample(entries) { continuation.resume(returning: $0) }
    }
    #expect(records[first]?.session == "session-0")
    #expect(records[second]?.session == "session-1")
    #expect(records[first]?.exact == true)
    #expect(records[first]?.warned == true)
    #expect(records[exited] == nil)
  }
  @Test func invalidHookFallsBackToBoundedLookupOrHonestGuess() async throws {
    let dir = try directory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let table = try rules(dir)
    let first = PaneID(), second = PaneID()
    let entries = [first, second].enumerated().map { index, id in
      ResumeSampler.Pane(id: id, pid: Int32(index + 10), hook: dir.appendingPathComponent(id.string + ".resume"))
    }
    try JSONSerialization.data(withJSONObject: ["rule": "unrelated", "session": "not-ours"]).write(to: entries[0].hook)
    let lookup = dir.appendingPathComponent("lookup")
    try FileManager.default.createDirectory(at: lookup, withIntermediateDirectories: false)
    try JSONSerialization.data(withJSONObject: ["sessionId": "looked-up-id"]).write(to: lookup.appendingPathComponent("10.json"))
    let sampler = ResumeSampler(rules: table, home: dir, commandForTesting: { _ in "fake-agent" })
    let records = await withCheckedContinuation { continuation in
      sampler.sample(entries) { continuation.resume(returning: $0) }
    }
    #expect(records[first]?.session == "looked-up-id")
    #expect(records[second]?.exact == false)
    #expect(records[second]?.session == nil)
  }
  @Test func openFileLookupSelectsUniqueMatchAndRejectsAmbiguousMatches() async throws {
    let dir = try directory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let text = #"""
      {"version":1,"rules":[{
        "id":"open-agent","label":"Open Agent","match":{"argv0":"open-agent"},
        "open_file":{"directory":"~/presence","suffix":".lock"},
        "argv_session":{"options":["--resume","-r"]},
        "session_pattern":"^[a-z0-9-]+$",
        "resume":["open-agent","--resume","{session}"],
        "guess":["open-agent","--continue"],
        "warn_argv":["--yolo"]
      }]}
      """#
    let table = try rules(dir, text: text)
    let presence = dir.appendingPathComponent("presence").path
    let other = dir.appendingPathComponent("conversations").path

    let unique = PaneID(), duplicateFD = PaneID(), ambiguous = PaneID(), argvFallback = PaneID(), blank = PaneID()
    let entries = [unique, duplicateFD, ambiguous, argvFallback, blank].enumerated().map { index, id in
      ResumeSampler.Pane(id: id, pid: Int32(index + 100), hook: dir.appendingPathComponent(id.string + ".resume"))
    }
    let sampler = ResumeSampler(
      rules: table,
      home: dir,
      argumentsForTesting: { pid in
        switch pid {
        case 103: return ["open-agent", "--resume", "from-argv", "--yolo"]
        default: return ["open-agent"]
        }
      },
      openFilesForTesting: { pid in
        switch pid {
        case 100:
          return [
            "\(other)/subagent-1.db",
            "\(presence)/nested/ignored-1.lock",
            "\(presence)/active-1.lock",
          ]
        case 101:
          return ["\(presence)/same-id.lock", "\(presence)/same-id.lock"]
        case 102:
          return ["\(presence)/first-id.lock", "\(presence)/second-id.lock"]
        default:
          return []
        }
      }
    )
    let records = await withCheckedContinuation { continuation in
      sampler.sample(entries) { continuation.resume(returning: $0) }
    }
    #expect(records[unique] == ResumeRecord(rule: "open-agent", session: "active-1", exact: true, warned: false))
    #expect(records[duplicateFD] == ResumeRecord(rule: "open-agent", session: "same-id", exact: true, warned: false))
    #expect(records[ambiguous] == ResumeRecord(rule: "open-agent", session: nil, exact: false, warned: false))
    #expect(records[argvFallback] == ResumeRecord(rule: "open-agent", session: "from-argv", exact: true, warned: true))
    #expect(records[blank] == ResumeRecord(rule: "open-agent", session: nil, exact: false, warned: false))
  }
  @Test func pidLockLookupMatchesLivePidIgnoresSymlinksAndPrefersNewest() async throws {
    let dir = try directory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let text = #"""
      {"version":1,"rules":[{
        "id":"lock-agent","label":"Lock Agent","match":{"argv0":"lock-agent"},
        "pid_lock":{"directory":"~/sessions","file":".lock"},
        "argv_session":{"options":["--resume"]},
        "session_pattern":"^[0-9]+-[0-9]+-[a-z0-9]+$",
        "resume":["lock-agent","--resume","{session}"],
        "guess":["lock-agent","--continue"],
        "warn_argv":[]
      }]}
      """#
    let table = try rules(dir, text: text)
    let sessions = dir.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

    let olderDir = sessions.appendingPathComponent("1000-200-old1")
    let newerDir = sessions.appendingPathComponent("2000-200-new1")
    let otherDir = sessions.appendingPathComponent("3000-201-oth1")
    for sub in [olderDir, newerDir, otherDir] {
      try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
    }
    let olderLock = olderDir.appendingPathComponent(".lock")
    let newerLock = newerDir.appendingPathComponent(".lock")
    let otherLock = otherDir.appendingPathComponent(".lock")
    try Data("200\n".utf8).write(to: olderLock)
    try Data("200\n".utf8).write(to: newerLock)
    try Data("201\n".utf8).write(to: otherLock)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: olderLock.path)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000)], ofItemAtPath: newerLock.path)

    // Symlinked lock file must never be followed.
    let targetLock = dir.appendingPathComponent("outside.lock")
    try Data("202\n".utf8).write(to: targetLock)
    let symlinkDir = sessions.appendingPathComponent("4000-202-sym1")
    try FileManager.default.createDirectory(at: symlinkDir, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: symlinkDir.appendingPathComponent(".lock"), withDestinationURL: targetLock)

    let reusedPid = PaneID(), singlePid = PaneID(), symlinked = PaneID()
    let entries = [
      ResumeSampler.Pane(id: reusedPid, pid: 200, hook: dir.appendingPathComponent(reusedPid.string + ".resume")),
      ResumeSampler.Pane(id: singlePid, pid: 201, hook: dir.appendingPathComponent(singlePid.string + ".resume")),
      ResumeSampler.Pane(id: symlinked, pid: 202, hook: dir.appendingPathComponent(symlinked.string + ".resume")),
    ]
    let sampler = ResumeSampler(rules: table, home: dir, argumentsForTesting: { _ in ["lock-agent"] })
    let records = await withCheckedContinuation { continuation in
      sampler.sample(entries) { continuation.resume(returning: $0) }
    }
    #expect(records[reusedPid]?.session == "2000-200-new1")
    #expect(records[singlePid]?.session == "3000-201-oth1")
    #expect(records[symlinked]?.session == nil)
    #expect(records[symlinked]?.exact == false)
  }
  @Test func lookupValidationRejectsMalformedLookupRules() throws {
    let dir = try directory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let base = #"""
      {"version":1,"rules":[{
        "id":"bad-agent","label":"Bad","match":{"argv0":"bad"},
        LOOKUP
        "session_pattern":"^[a-z0-9-]+$",
        "resume":["bad","--resume","{session}"],
        "guess":["bad","--continue"],
        "warn_argv":[]
      }]}
      """#
    #expect(try rules(dir, text: base.replacingOccurrences(of: "LOOKUP", with: "\"open_file\":{\"directory\":\"~/p\",\"suffix\":\"../.lock\"},")).rules.isEmpty)
    #expect(try rules(dir, text: base.replacingOccurrences(of: "LOOKUP", with: "\"pid_lock\":{\"directory\":\"~/s\",\"file\":\"..\"},")).rules.isEmpty)
    #expect(try rules(dir, text: base.replacingOccurrences(of: "LOOKUP", with: "\"pid_lock\":{\"directory\":\"~/s\",\"file\":\"sub/.lock\"},")).rules.isEmpty)
    #expect(try rules(dir, text: base.replacingOccurrences(of: "LOOKUP", with: "\"argv_session\":{},")).rules.isEmpty)
    #expect(try rules(dir, text: base.replacingOccurrences(of: "LOOKUP", with: "\"argv_session\":{\"options\":[\"resume\"]},")).rules.isEmpty)
    #expect(try rules(dir, text: base.replacingOccurrences(of: "LOOKUP", with: "\"argv_session\":{\"subcommands\":[\"--resume\"]},")).rules.isEmpty)
  }
  @Test func openVnodePathsListsCurrentlyOpenRegularFileForSelfAndRejectsInvalidPIDs() async throws {
    let dir = try directory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let presence = dir.appendingPathComponent("presence")
    try FileManager.default.createDirectory(at: presence, withIntermediateDirectories: true)
    let sessionID = "e98517c6-9323-486c-b3d2-2c7c13150331"
    let file = presence.appendingPathComponent("\(sessionID).lock")
    let fd = Darwin.open(file.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
    #expect(fd >= 0)
    defer { Darwin.close(fd) }
    let resolvedPtr = Darwin.realpath(file.path, nil)
    let resolved = try #require(resolvedPtr)
    let expected = String(cString: resolved)
    free(resolved)
    let paths = ResumeSampler.openVnodePaths(getpid())
    #expect(paths.contains(expected))
    #expect(ResumeSampler.openVnodePaths(0).isEmpty)
    #expect(ResumeSampler.openVnodePaths(-1).isEmpty)

    // End-to-end live open_file lookup through libproc without mocking FDs.
    let text = #"""
      {"version":1,"rules":[{
        "id":"live-open","label":"Live Open","match":{"argv0":"live-open"},
        "open_file":{"directory":"~/presence","suffix":".lock"},
        "session_pattern":"^[0-9a-f-]{36}$",
        "resume":["live-open","--resume","{session}"],
        "guess":["live-open","--continue"],
        "warn_argv":[]
      }]}
      """#
    let table = try rules(dir, text: text)
    let pane = PaneID()
    let sampler = ResumeSampler(rules: table, home: dir, argumentsForTesting: { _ in ["live-open"] })
    let records = await withCheckedContinuation { continuation in
      sampler.sample([ResumeSampler.Pane(id: pane, pid: getpid(), hook: dir.appendingPathComponent("none.resume"))]) {
        continuation.resume(returning: $0)
      }
    }
    #expect(records[pane] == ResumeRecord(rule: "live-open", session: sessionID, exact: true, warned: false))
  }
  @Test func offeringNeverRunsAndResumeIsConsumedOnce() {
    let strip = TerminalResumeStrip(frame: CGRect(x: 0, y: 0, width: 800, height: 28))
    var executions = 0
    strip.offer(label: "Fake Agent", exact: false, command: "fake-agent resume --last") {
      executions += 1; return true
    }
    strip.layoutSubtreeIfNeeded()
    #expect(executions == 0)
    #expect(strip.isOffered)
    #expect(strip.offeredText == "Was running Fake Agent · resumes latest session")
    #expect(strip.offeredToolTip == "Resume runs: fake-agent resume --last\nExact session ID was not recorded, so Resume opens the most recent session.")
    #expect(strip.resumeIfOffered())
    #expect(executions == 1)
    #expect(!strip.resumeIfOffered())
    #expect(executions == 1)
    #expect(strip.offeredToolTip == nil)

    strip.offer(label: "Fake Agent", exact: true, command: "fake-agent resume abc-123") { true }
    #expect(strip.offeredText == "Was running Fake Agent")
    #expect(strip.offeredToolTip == "Resume runs: fake-agent resume abc-123")
  }
  @Test func foregroundCommandReadsCurrentProcessViaSysctlAndRejectsInvalidPIDs() throws {
    let command = try #require(ResumeSampler.foregroundCommand(getpid()))
    #expect(!command.isEmpty)
    if let argv0 = CommandLine.arguments.first, !argv0.isEmpty {
      let executable = URL(fileURLWithPath: argv0).lastPathComponent
      #expect(command.contains(executable))
    }
    #expect(ResumeSampler.foregroundCommand(0) == nil)
    #expect(ResumeSampler.foregroundCommand(-1) == nil)
  }
  @Test func parseProcArgs2StopsAtArgcAndRejectsMalformedBuffers() {
    var payload = Data()
    var argc: Int32 = 3
    withUnsafeBytes(of: &argc) { payload.append(contentsOf: $0) }
    payload.append(contentsOf: "/usr/local/bin/agent".utf8)
    payload.append(contentsOf: [0, 0, 0, 0]) // exec_path NUL + padding
    payload.append(contentsOf: "/usr/local/bin/agent".utf8); payload.append(0)
    payload.append(0) // empty argv[1] is skipped
    payload.append(contentsOf: "--flag".utf8); payload.append(0)
    payload.append(contentsOf: "SECRET_TOKEN=do-not-read".utf8); payload.append(0)

    let parsed = Array(payload).withUnsafeBufferPointer { ResumeSampler.parseProcArgs2($0) }
    #expect(parsed == "/usr/local/bin/agent --flag")
    let parsedArgv = Array(payload).withUnsafeBufferPointer { ResumeSampler.parseProcArgv2($0) }
    #expect(parsedArgv == ["/usr/local/bin/agent", "--flag"])

    let empty = [UInt8]().withUnsafeBufferPointer { ResumeSampler.parseProcArgs2($0) }
    #expect(empty == nil)

    var zeroArgc = Data()
    var zero: Int32 = 0
    withUnsafeBytes(of: &zero) { zeroArgc.append(contentsOf: $0) }
    zeroArgc.append(contentsOf: "/bin/sh\0\0/bin/sh\0".utf8)
    #expect(Array(zeroArgc).withUnsafeBufferPointer { ResumeSampler.parseProcArgs2($0) } == nil)

    // Truncated before all argc arguments are terminated.
    let truncated = Array(payload.prefix(payload.count - 30))
    #expect(truncated.withUnsafeBufferPointer { ResumeSampler.parseProcArgs2($0) } == nil)
  }
}
