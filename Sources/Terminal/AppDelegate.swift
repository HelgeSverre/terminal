import AppKit
import TerminalHost
import TerminalUI

/// Builds the renderer on another thread while AppKit finishes launching:
/// Metal setup takes about 10 ms. It must be created after the application
/// object, never before it.
final class RenderingSetup: @unchecked Sendable {
  private var outcome: Result<TerminalRendering, Error>?
  private let finished = DispatchSemaphore(value: 0)
  init() {
    DispatchQueue.global(qos: .userInteractive).async { [self] in
      outcome = Result { try TerminalRendering() }
      finished.signal()
    }
  }
  /// Blocks until the renderer is built or has failed.
  func wait() -> Result<TerminalRendering, Error> {
    finished.wait()
    defer { finished.signal() }
    return outcome!
  }
}
/// Answers AppKit's terminate-later request, once. It is created and used on
/// the main thread; the queue that learns the last child has ended only hands
/// it back to the main run loop.
private final class TerminationReply: @unchecked Sendable {
  private var sent = false
  var isSent: Bool { sent }
  func send() {
    MainActor.assumeIsolated {
      guard !sent else { return }
      sent = true
      NSApp.reply(toApplicationShouldTerminate: true)
    }
  }
}
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  private lazy var tabNavigation = TerminalTabNavigation { [weak self] in
    (NSApp.keyWindow?.windowController as? TerminalWindow)?.window
      ?? self?.intendedPane()?.window
  }
  var windows: [TerminalWindow] = []
  // The renderer is collected at first use, when the app has finished
  // launching, so that building it overlaps AppKit's own launch work.
  private let renderingSetup: RenderingSetup
  private lazy var renderingOutcome = renderingSetup.wait()
  var rendering: TerminalRendering? { try? renderingOutcome.get() }
  var renderingError: String? {
    if case .failure(let error) = renderingOutcome { return String(describing: error) }
    return nil
  }
  private(set) lazy var clipboardAccess: ClipboardAccess = makeClipboardAccess()
  private var preferencesWindow: TerminalSettingsWindow?
  private weak var lastFocusedPane: TerminalCanvasView?
  private var terminationRequested = false
  private var terminationReply: TerminationReply?
  private var finishedLaunching = false
  private var pendingFileLaunches: [LaunchSpec] = []
  private let startupFiles = StartupTerminalFileFilter(arguments: CommandLine.arguments,
    currentDirectory: FileManager.default.currentDirectoryPath)
  let recovery: SessionStateStore?
  private lazy var recoveryCoordinator: RecoveryCoordinator? = makeRecoveryCoordinator()
  private var recoveryObservers: [NSObjectProtocol] = []
  private var initialPaneID: PaneID?
  private var resumeRecords: [PaneID: ResumeRecord] = [:]
  private lazy var restoredResumeRecords: [PaneID: ResumeRecord] = Dictionary(
    (recovery?.restored?.windows.flatMap(\.panes) ?? []).compactMap { pane in pane.resume.map { (pane.id, $0) } },
    uniquingKeysWith: { first, _ in first })
  private var resumeSampling = false
  private var resumePending: (layout: SessionLayout, restoring: Bool, revision: UInt64)?
  lazy var resumeRules = ResumeRules.load(Bundle.main.url(forResource: "ResumeRules", withExtension: "json"))
  private lazy var resumeSampler = ResumeSampler(rules: resumeRules, home: FileManager.default.homeDirectoryForCurrentUser)
  /// Where running programs are left for the app that replaces this one, or
  /// nil when this copy does not hand off.
  let handoffDirectory: URL?
  /// The windows a replaced app left, until they are rebuilt.
  private var claimedLayout: SessionLayout?
  private var adoptions: [PaneID: SessionHandoffCoordinator.Adoption]
  private var handingOff = false
  private var confirmingAppQuit = false
  private let quitDirectory: URL?
  private let promptForQuitHandoff: Bool
  private var resumeQuitAlert: NSAlert?
  init(rendering setup: RenderingSetup, recovery: SessionStateStore? = nil, paneID: PaneID? = nil,
       handoffDirectory: URL? = nil, handoff: SessionHandoffCoordinator.Claimed? = nil,
       quitDirectory: URL? = nil, promptForQuitHandoff: Bool = false) {
    self.recovery = recovery
    self.handoffDirectory = handoffDirectory
    self.quitDirectory = quitDirectory
    self.promptForQuitHandoff = promptForQuitHandoff
    claimedLayout = handoff?.layout
    adoptions = handoff?.adoptions ?? [:]
    initialPaneID = handoff == nil ? paneID : nil
    renderingSetup = setup
    super.init()
    _ = clipboardAccess
  }

  private func makeClipboardAccess() -> ClipboardAccess {
    let pasteboard: NSPasteboard
    #if TERMINAL_DIAGNOSTICS
    if let path = selectionSmokeReportPath() {
      pasteboard = NSPasteboard(name: selectionSmokePasteboardName(reportPath: path))
    } else {
      pasteboard = .general
    }
    #else
    pasteboard = .general
    #endif
    let access = ClipboardAccess(pasteboard: pasteboard, decideRead: { [weak self] sessionID, types, window, waitingCount, answer in
      guard let self else {
        return ClipboardAccess.askToReadCancellable(
          sessionID: sessionID, types: types, window: window, waitingCount: waitingCount, answer: answer
        )
      }
      return self.presentClipboardRead(
        sessionID: sessionID, types: types, window: window, waitingCount: waitingCount, answer: answer
      )
    })
    access.allowsReads = TerminalPreferences.current.desktop.allowsClipboardReads
    access.onAlwaysAllowReads = { [weak self] in
      var preferences = TerminalPreferences.current
      preferences.desktop.allowsClipboardReads = true
      self?.applyPreferences(preferences)
    }
    return access
  }

  private func presentClipboardRead(
    sessionID: UUID, types: [String], window: NSWindow?, waitingCount: Int,
    answer: @escaping (ClipboardReadAnswer) -> Void
  ) -> ClipboardAccess.ReadPromptHandle? {
    if let presentation = panePresentation(forClipboardSessionID: sessionID) {
      let token = presentation.clipboardReadStrip.present(
        types: types, waitingCount: waitingCount, answer: answer
      )
      return ClipboardAccess.ReadPromptHandle(
        dismiss: { [weak presentation] in presentation?.clipboardReadStrip.dismiss(token: token) },
        updateWaiting: { [weak presentation] count in presentation?.clipboardReadStrip.updateWaiting(count, token: token) }
      )
    }
    return ClipboardAccess.askToReadCancellable(
      sessionID: sessionID, types: types, window: window, waitingCount: waitingCount, answer: answer
    )
  }

  private func panePresentation(forClipboardSessionID sessionID: UUID) -> TerminalPanePresentationView? {
    for controller in windows {
      if let pane = controller.panes.first(where: { $0.session.clipboardSessionID == sessionID }),
         let presentation = controller.panePresentation(for: pane),
         presentation.window != nil {
        return presentation
      }
    }
    return nil
  }
  var acceptsAutomation: Bool { !terminationRequested }
  /// The login shell the first window will run, when it is safe to start it
  /// before the app: its startup then overlaps the app's own. A command given
  /// with `--execute` is not started early. Until the first pane has measured
  /// its font the PTY has no pixel size, and a program that reads the window
  /// size once as it starts, as the benchmark driver does, would see none; a
  /// shell asks again whenever the size changes. The smoke modes that build
  /// their own fixture launch are left to do so.
  static func firstLaunch() -> LaunchSpec? {
    #if TERMINAL_DIAGNOSTICS
    let arguments = CommandLine.arguments
    if paneLifecycleSmokeReportPath() != nil || arguments.contains("--resize-smoke")
      || arguments.contains(IntenseResizeSmokeTest.flag) || arguments.contains(PaneDragStressTest.flag)
      || arguments.contains("--glyph-smoke") || arguments.contains("--execute") { return nil }
    #endif
    return .shell
  }
  /// `--background` opens the launch window behind other apps and leaves
  /// focus where it is, for measurement runs on a desktop in use.
  private let launchesInBackground = CommandLine.arguments.prefix { $0 != "--execute" }.contains("--background")
  @objc func checkForUpdates(_ sender: Any?) {
    MainActor.assumeIsolated { Updates.shared.check(sender) }
  }
  /// The item is dimmed in a copy that does not update itself, such as a local build.
  @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
    if item.action == #selector(resumeAll(_:)) {
      return windows.contains { controller in controller.panes.contains { controller.panePresentation(for: $0)?.resumeStrip.isOffered == true } }
    }
    guard item.action == #selector(checkForUpdates(_:)) else { return true }
    return MainActor.assumeIsolated { Updates.shared.isEnabled }
  }
  func applicationDidFinishLaunching(_ notification: Notification) {
    if let renderingError { NSLog("Metal initialization failed: %@", renderingError) }
    NSApp.setActivationPolicy(.regular)
    menu()
    let startFresh = resolveQuitHandoff()
    finishedLaunching = true
    // Saved windows come back even when a file launched the app; skipping
    // them would let the next save discard their state.
    let adopted = claimedLayout != nil
    if let layout = claimedLayout {
      claimedLayout = nil
      restoreWindows(layout)
      // A program whose pane was not rebuilt has no terminal any more.
      for adoption in adoptions.values { Darwin.close(adoption.handoff.descriptor) }
      adoptions.removeAll()
      // Rebuilding passes each pane through sizes it does not keep. Once the
      // windows are laid out, the programs may be told the size that stayed.
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        windows.forEach { $0.window?.layoutIfNeeded() }
        windows.flatMap(\.panes).forEach { $0.session.finishAdoption() }
      }
    } else if !startFresh, let layout = recovery?.restored { restoreWindows(layout) }
    if !pendingFileLaunches.isEmpty {
      let launches = pendingFileLaunches
      pendingFileLaunches.removeAll()
      launches.forEach { openTerminalWindow(launch: $0) }
    } else if startFresh || (recovery?.restored == nil && !adopted) {
      #if TERMINAL_DIAGNOSTICS
      if !openDiagnosticWindow() { newWindow(nil) }
      #else
      newWindow(nil)
      #endif
    }
    if !launchesInBackground { NSApp.activate(ignoringOtherApps: true) }
    // A relaunch passes the same arguments on; the windows it takes over keep their size.
    if !adopted, let columns = TerminalPreferences.launchInteger("--columns", within: 10...4096),
      let rows = TerminalPreferences.launchInteger("--rows", within: 4...4096),
      let window = windows.first, let pane = window.panes.first
    {
      window.window?.setContentSize(pane.contentSize(columns: columns, rows: rows))
    }
    #if TERMINAL_DIAGNOSTICS
    startDiagnostics()
    MainActor.assumeIsolated { HandoffSmoke.startIfRequested(self, adopted: adopted) }
    #endif
    MainActor.assumeIsolated { Updates.shared.checkAtLaunch() }
    DispatchQueue.main.async { [weak self] in
      FullDiskAccess.promptOnLaunchIfNeeded(window: self?.windows.first?.window)
    }
    if recovery != nil {
      recoveryObservers.append(NotificationCenter.default.addObserver(
        forName: NSSplitView.didResizeSubviewsNotification, object: nil, queue: .main
      ) { [weak self] _ in MainActor.assumeIsolated { self?.recoveryChanged() } })
      recoveryObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
      ) { [weak self] _ in MainActor.assumeIsolated { self?.checkpointBeforeSleep() } })
      recoveryChanged()
    }
  }

  private func resolveQuitHandoff() -> Bool {
    guard promptForQuitHandoff, pendingFileLaunches.isEmpty, let quitDirectory,
      let socket = QuitHandoff.discover(directory: quitDirectory) else { return false }
    NSApp.activate(ignoringOtherApps: true)
    let alert = QuitConfirmation.resumeAlert()
    resumeQuitAlert = alert
    defer { resumeQuitAlert = nil }
    while pendingFileLaunches.isEmpty {
      let response = alert.runModal()
      guard pendingFileLaunches.isEmpty else { return false }
      if response == .alertFirstButtonReturn {
        if let claimed = QuitHandoff.claim(directory: quitDirectory, socket: socket) {
          claimedLayout = claimed.layout
          adoptions = claimed.adoptions
          initialPaneID = nil
        }
        return false
      }
      guard response == .alertSecondButtonReturn else { return false }
      if QuitHandoff.discard(directory: quitDirectory, socket: socket) { return true }
      let error = NSAlert()
      error.messageText = "Could not end the retained sessions"
      error.informativeText = "Another copy of Helge Terminal may be opening them. Try again."
      error.runModal()
    }
    return false
  }

  private func restoreWindows(_ layout: SessionLayout) {
    for saved in layout.windows {
      let controller = TerminalWindow(layout: saved)
      windows.append(controller)
    }
    let groups = Dictionary(grouping: layout.windows, by: \.tabGroup)
    // In the order they were saved: a dictionary's own order changes from run to run.
    var restored = Set<UUID>()
    for id in layout.windows.map(\.tabGroup) where restored.insert(id).inserted {
      let group = groups[id] ?? []
      let ordered = group.sorted { $0.tabIndex < $1.tabIndex }
      let controllers = ordered.compactMap { saved in windows.first { $0.automationID == saved.id.uuidString } }
      TerminalTabNavigation.join(controllers.compactMap(\.window))
      for controller in controllers { controller.showWindow(nil) }
      if let selected = ordered.first(where: \.selectedTab),
        let window = windows.first(where: { $0.automationID == selected.id.uuidString })?.window {
        window.tabGroup?.selectedWindow = window
      }
    }
    for saved in layout.windows {
      guard let window = windows.first(where: { $0.automationID == saved.id.uuidString })?.window else { continue }
      if saved.zoomed && !window.isZoomed { window.zoom(nil) }
      if saved.fullScreen { window.toggleFullScreen(nil) }
    }
    if let key = layout.keyWindow, let controller = windows.first(where: { $0.automationID == key.uuidString }) {
      if launchesInBackground { controller.window?.orderBack(nil) }
      else { controller.window?.makeKeyAndOrderFront(nil) }
    }
  }

  /// The running program a replaced app left for this pane, once.
  func takeAdoption(_ id: PaneID) -> SessionHandoffCoordinator.Adoption? { adoptions.removeValue(forKey: id) }

  /// Leaves every running program with a keeper, then ends this app. With
  /// `relaunch`, the app at this bundle's path starts once this one is gone
  /// and takes them over; without, whatever starts next does, as after an
  /// update that replaced the bundle. An updater that ends the app itself
  /// passes `terminates: false`. `completion` hears whether the programs
  /// were handed off.
  @MainActor func handOffSessions(relaunch: Bool, terminates: Bool = true, completion: (@MainActor (Bool) -> Void)? = nil) {
    guard let handoffDirectory, !handingOff, !confirmingAppQuit, !terminationRequested else { completion?(false); return }
    handingOff = true
    SessionHandoffCoordinator.handOff(windows: windows, directory: handoffDirectory) { [weak self] outcome in
      guard let self else { return }
      handingOff = false
      completion?(outcome == .handedOff)
      // With the sessions lost the windows show programs that are gone, so
      // the app still ends or relaunches as it was asked to.
      if outcome != .handedOff { NSSound.beep() }
      guard outcome != .unchanged else { return }
      if relaunch {
        let waiter = Process()
        waiter.executableURL = URL(fileURLWithPath: "/bin/sh")
        waiter.arguments = ["-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.05; done; shift; exec /usr/bin/open -n "$@""#,
          "sh", String(getpid()), Bundle.main.bundlePath]
          + (CommandLine.arguments.count > 1 ? ["--args"] + CommandLine.arguments.dropFirst() : [])
        try? waiter.run()
      }
      if terminates { NSApp.terminate(nil) }
    }
  }
  @objc func relaunchKeepingSessions(_ sender: Any?) {
    MainActor.assumeIsolated { handOffSessions(relaunch: true) }
  }
  @objc func quit(_ sender: Any?) {
    guard !terminationRequested, !handingOff, !confirmingAppQuit else { return }
    let keyWindow = NSApp.keyWindow
    let candidates = [keyWindow?.sheetParent ?? keyWindow, NSApp.mainWindow]
    guard let window = candidates.compactMap({ $0 }).first(where: { candidate in
      windows.contains { $0.window === candidate }
    }) else { return }
    QuitConfirmation.close(window: window, confirmBeforeQuit: TerminalPreferences.current.confirmBeforeQuit)
  }

  @objc func quitApplication(_ sender: Any?) {
    guard finishedLaunching, !terminationRequested, !handingOff, !confirmingAppQuit else { return }
    let window = NSApp.keyWindow?.sheetParent ?? NSApp.keyWindow ?? NSApp.mainWindow
    guard window?.attachedSheet == nil else { return }
    let preferences = TerminalPreferences.current
    let minutes = quitDirectory == nil ? 0 : preferences.quitRetentionMinutes
    guard preferences.confirmBeforeQuit else {
      finishAppQuit(minutes: minutes)
      return
    }
    confirmingAppQuit = true
    QuitConfirmation.present(QuitConfirmation.applicationAlert(minutes: minutes), on: window) { [weak self] response in
      guard let self else { return }
      confirmingAppQuit = false
      if response == .alertFirstButtonReturn { finishAppQuit(minutes: minutes) }
    }
  }

  private func finishAppQuit(minutes: Int) {
    guard !terminationRequested, !handingOff else { return }
    guard minutes > 0, let quitDirectory, !windows.isEmpty else {
      NSApp.terminate(nil)
      return
    }
    handingOff = true
    QuitHandoff.handOff(windows: windows, directory: quitDirectory, seconds: minutes * 60) { [weak self] outcome in
      guard let self else { return }
      handingOff = false
      guard !terminationRequested else { return }
      switch outcome {
      case .handedOff:
        NSApp.terminate(nil)
      case .unchanged:
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Could not keep your terminal sessions"
        alert.informativeText = "Cancel to keep your windows open. Quitting now ends the programs running in them."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit and End Sessions")
        confirmingAppQuit = true
        QuitConfirmation.present(alert, on: NSApp.mainWindow) { [weak self] response in
          self?.confirmingAppQuit = false
          if response == .alertSecondButtonReturn { NSApp.terminate(nil) }
        }
      case .lost:
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Could not keep your terminal sessions"
        alert.informativeText = "The session transfer failed and the retained programs were ended."
        alert.addButton(withTitle: "Quit")
        confirmingAppQuit = true
        QuitConfirmation.present(alert, on: NSApp.mainWindow) { [weak self] _ in
          self?.confirmingAppQuit = false
          NSApp.terminate(nil)
        }
      }
    }
  }

  private func makeRecoveryCoordinator() -> RecoveryCoordinator? {
    guard let recovery else { return nil }
    return RecoveryCoordinator(
      isPaneAlive: { [weak self] id in self?.livePane(for: id) != nil },
      saveLayout: { [weak self] in self?.saveRecoveryLayout() },
      captureCheckpoint: { [weak self] id, force, completion in
        guard let pane = self?.livePane(for: id) else {
          completion(nil, 0, nil)
          return
        }
        pane.session.recoveryCheckpoint(force: force) { text, rows, delay in
          completion(text, rows, delay)
        }
      },
      saveScrollback: { id, text, rows in
        guard let uuid = UUID(uuidString: id) else { return }
        recovery.saveScrollback(text, rows: rows, pane: PaneID(uuid))
      },
      cleanExit: { completion in
        recovery.cleanExit(completion: completion)
      },
      keepState: { completion in
        recovery.keepForNextLaunch(completion: completion)
      }
    )
  }
  private func livePane(for id: String) -> TerminalCanvasView? {
    for controller in windows {
      if let pane = controller.panes.first(where: { $0.automationID == id }) { return pane }
    }
    return nil
  }
  func recoveryChanged() {
    guard !terminationRequested else { return }
    recoveryCoordinator?.layoutChanged()
  }
  /// The layout as it is saved: each pane with the resume record sampling last
  /// found for it, or with the restored offer it still shows.
  private func withResumeRecords(_ layout: SessionLayout) -> SessionLayout {
    var offered: Set<String> = []
    for controller in windows {
      for pane in controller.panes where controller.panePresentation(for: pane)?.resumeStrip.isOffered == true {
        offered.insert(pane.automationID)
      }
    }
    var layout = layout
    for window in layout.windows.indices {
      for pane in layout.windows[window].panes.indices {
        let id = layout.windows[window].panes[pane].id
        layout.windows[window].panes[pane].resume = resumeRecords[id]
          ?? (offered.contains(id.string) ? restoredResumeRecords[id] : nil)
      }
    }
    return layout
  }
  private func saveRecoveryLayout() {
    guard let recovery, !terminationRequested else { return }
    let saved = windows.compactMap { $0.layout() }
    guard !saved.isEmpty else { return }
    let key = (NSApp.keyWindow?.windowController as? TerminalWindow).flatMap { UUID(uuidString: $0.automationID) }
    let layout = withResumeRecords(SessionLayout(
      appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
      windows: saved, keyWindow: key))
    guard layout.isValid else { return }
    let paneIDs = windows.flatMap { $0.panes }.map { $0.automationID }
    let restoring = recovery.restored != nil && !(recoveryCoordinator?.allPanesReady(paneIDs) ?? false)
    recovery.save(layout, restoring: restoring)
    resumePending = (layout, restoring, recoveryCoordinator?.layoutRevision ?? 0)
    sampleNextResume()
  }
  private func sampleNextResume() {
    guard !resumeSampling, !terminationRequested, let recovery, !resumeRules.rules.isEmpty,
      let pending = resumePending else { return }
    resumePending = nil
    resumeSampling = true
    let group = DispatchGroup()
    var requests: [ResumeSampler.Pane] = []
    for pane in windows.flatMap({ $0.panes }) {
      guard let raw = UUID(uuidString: pane.automationID) else { continue }
      let id = PaneID(raw)
      group.enter()
      pane.session.foregroundProcessIdentifier { [weak pane] pid in
        // A shell at its prompt is its own foreground group; no rule matches it.
        if let pid, pid != pane?.session.processIdentifier {
          requests.append(ResumeSampler.Pane(id: id, pid: pid, hook: recovery.resumeFile(id)))
        }
        group.leave()
      }
    }
    group.notify(queue: .main) { [weak self] in
      guard let self else { return }
      guard !terminationRequested else { resumeSampling = false; return }
      resumeSampler.sample(requests) { [weak self] records in
        guard let self else { return }
        resumeSampling = false
        // Kept for every later save; a layout change during sampling brings one.
        let changed = records != resumeRecords
        resumeRecords = records
        if changed, !terminationRequested, pending.revision == recoveryCoordinator?.layoutRevision {
          recovery.save(withResumeRecords(pending.layout), restoring: pending.restoring)
        }
        sampleNextResume()
      }
    }
  }
  func recoveryPaneReady(_ id: String) {
    guard !terminationRequested else { return }
    recoveryCoordinator?.paneReady(id)
  }
  func recoveryOutput(_ pane: TerminalCanvasView) {
    guard !terminationRequested else { return }
    recoveryCoordinator?.output(paneID: pane.automationID)
  }
  private func checkpointBeforeSleep() {
    guard !terminationRequested else { return }
    recoveryCoordinator?.flush()
  }
  #if TERMINAL_DIAGNOSTICS
  @MainActor private func openDiagnosticWindow() -> Bool {
    if let _ = paneLifecycleSmokeReportPath() {
      let shell = LaunchSpec.shell
      let launch = LaunchSpec(
        executable: "/bin/sh", arguments: ["/bin/sh", "-c", "stty raw -echo; exec /bin/cat"],
        cwd: shell.cwd, launcher: shell.launcher)
      show(TerminalWindow(launch: launch))
    } else if CommandLine.arguments.contains("--resize-smoke") {
      let fixtureDirectory = Bundle.main.bundleURL
        .appendingPathComponent("Contents/Resources/ResizeSmokeZsh").path
      setenv("ZDOTDIR", fixtureDirectory, 1)
      let shell = LaunchSpec.shell
      let launch = LaunchSpec(
        executable: "/bin/zsh", arguments: ["/bin/zsh", "-i"], cwd: shell.cwd, launcher: shell.launcher)
      show(TerminalWindow(launch: launch))
    } else if CommandLine.arguments.contains(IntenseResizeSmokeTest.flag) {
      IntenseResizeSmokeTest.seedNextStream(0)
      show(TerminalWindow(launch: IntenseResizeSmokeTest.launch(from: .shell)))
    } else if CommandLine.arguments.contains(PaneDragStressTest.flag) {
      PaneDragStressTest.seedNextStream(0)
      show(TerminalWindow(launch: SmokeStream.launch(from: .shell)))
    } else if CommandLine.arguments.contains("--glyph-smoke") {
      let shell = LaunchSpec.shell
      let launch = LaunchSpec(executable: "/bin/sh", arguments: ["/bin/sh", "-c",
        "stty raw -echo; printf 'GLYPH_READY'; exec /bin/cat"], cwd: shell.cwd, launcher: shell.launcher)
      show(TerminalWindow(launch: launch))
    } else if let index = CommandLine.arguments.firstIndex(of: "--execute"),
      CommandLine.arguments.count > index + 1
    {
      let argv = Array(CommandLine.arguments.dropFirst(index + 1))
      let shell = LaunchSpec.shell
      let launch = LaunchSpec(
        executable: argv[0], arguments: argv, cwd: shell.cwd, launcher: shell.launcher)
      // A measurement run can ask to stay behind whatever the user is doing.
      openTerminalWindow(launch: launch)
    } else {
      return false
    }
    return true
  }
  @MainActor private func startDiagnostics() {
    if let window = windows.first {
      RenderStress.start(window: window, arguments: Array(CommandLine.arguments.prefix { $0 != "--execute" }))
    }
    if let index = CommandLine.arguments.firstIndex(of: "--self-test"),
      CommandLine.arguments.count > index + 1, let window = windows.first
    {
      NativeSmokeTest.start(window: window, path: CommandLine.arguments[index + 1])
    }
    if let index = CommandLine.arguments.firstIndex(of: "--editing-smoke"),
      CommandLine.arguments.count > index + 1, let window = windows.first {
      EditingSmokeTest.start(window: window, path: CommandLine.arguments[index + 1])
    }
    if let index = CommandLine.arguments.firstIndex(of: "--glyph-smoke"),
      CommandLine.arguments.count > index + 1, let window = windows.first {
      GlyphSmokeTest.start(window: window, path: CommandLine.arguments[index + 1])
    }
    if let index = CommandLine.arguments.firstIndex(of: "--close-smoke"),
      CommandLine.arguments.count > index + 1, let window = windows.first {
      CloseSmokeTest.start(window: window, path: CommandLine.arguments[index + 1])
    }
    if let index = CommandLine.arguments.firstIndex(of: "--demo-smoke"),
      CommandLine.arguments.count > index + 1, let window = windows.first
    {
      DemoSmokeTest.start(window: window, path: CommandLine.arguments[index + 1])
    }
    if let index = CommandLine.arguments.firstIndex(of: "--cat-smoke"),
      CommandLine.arguments.count > index + 2, let window = windows.first,
      let bytes = UInt64(CommandLine.arguments[index + 2])
    {
      CatSmokeTest.start(window: window, path: CommandLine.arguments[index + 1], bytes: bytes)
    }
    if let index = CommandLine.arguments.firstIndex(of: "--resize-smoke"),
      CommandLine.arguments.count > index + 1, let window = windows.first
    {
      ResizeSmokeTest.start(window: window, path: CommandLine.arguments[index + 1])
    }
    if let index = CommandLine.arguments.firstIndex(of: IntenseResizeSmokeTest.flag),
      CommandLine.arguments.count > index + 1, let window = windows.first
    {
      IntenseResizeSmokeTest.start(window: window, path: CommandLine.arguments[index + 1])
    }
    if let index = CommandLine.arguments.firstIndex(of: PaneDragStressTest.flag),
      CommandLine.arguments.count > index + 1, let window = windows.first
    {
      PaneDragStressTest.start(window: window, path: CommandLine.arguments[index + 1])
    }
    if let path = selectionSmokeReportPath(), let window = windows.first {
      SelectionSmokeTest.start(window: window, path: path)
    }
    if let path = paneLifecycleSmokeReportPath(), let window = windows.first {
      PaneLifecycleSmokeTest.start(window: window, path: path)
    }
  }
  #endif
  @objc func newWindow(_ sender: Any?) {
    show(TerminalWindow(paneID: initialPaneID))
    initialPaneID = nil
  }
  /// Finder and Toolbox use the same open-document Apple event, on both a
  /// cold launch and an already running app. Queue early events until menus
  /// and app setup are ready; they replace the otherwise empty first window.
  func application(_ sender: NSApplication, openFiles filenames: [String]) {
    sender.reply(toOpenOrPrint: acceptTerminalFiles(filenames) ? .success : .failure)
  }
  func application(_ sender: NSApplication, openFile filename: String) -> Bool {
    acceptTerminalFiles([filename])
  }
  private func acceptTerminalFiles(_ filenames: [String]) -> Bool {
    guard !terminationRequested, !filenames.isEmpty else { return false }
    let filenames = startupFiles.documents(from: filenames, duringStartup: !finishedLaunching,
      currentEvent: NSAppleEventManager.shared().currentAppleEvent)
    // Acknowledge AppKit's synthetic request without queuing a launch or an
    // error panel. The normal diagnostic/recovery startup still runs below.
    guard !filenames.isEmpty else { return true }
    do {
      let launches = try filenames.map {
        try OpenTerminalFile.launch(path: $0, launcher: LaunchSpec.bundledLauncher)
      }
      if finishedLaunching { launches.forEach { openTerminalWindow(launch: $0) } }
      else {
        pendingFileLaunches.append(contentsOf: launches)
        if let resumeQuitAlert, NSApp.modalWindow === resumeQuitAlert.window { NSApp.abortModal() }
      }
      return true
    } catch {
      NSApp.presentError(error)
      return false
    }
  }
  private func openTerminalWindow(launch: LaunchSpec) {
    let window = TerminalWindow(launch: launch)
    windows.append(window)
    if launchesInBackground { window.window?.orderBack(nil) }
    else {
      window.showWindow(nil)
      window.window?.makeKeyAndOrderFront(nil)
    }
  }
  @objc func newTab(_ sender: Any?) {
    let previous = (NSApp.keyWindow?.windowController as? TerminalWindow)?.window
      ?? intendedPane()?.window
    let window = TerminalWindow()
    windows.append(window)
    if let tab = window.window {
      previous?.addTabbedWindow(tab, ordered: .above)
      tab.makeKeyAndOrderFront(nil)
    }
  }
  @objc func settings(_ sender: Any?) {
    if preferencesWindow == nil {
      preferencesWindow = TerminalSettingsWindow { [weak self] prefs in
        self?.applyPreferences(prefs)
      }
    }
    preferencesWindow?.present()
  }
  @objc func resumeAll(_ sender: Any?) {
    for controller in windows {
      for pane in controller.panes { controller.panePresentation(for: pane)?.resumeStrip.resumeIfOffered() }
    }
  }
  func rememberFocus(_ pane: TerminalCanvasView) {
    guard pane.window?.firstResponder === pane,
      windows.contains(where: { $0.panes.contains { $0 === pane } })
    else { return }
    lastFocusedPane = pane
  }
  func intendedPane() -> TerminalCanvasView? {
    if let current = NSApp.keyWindow?.firstResponder as? TerminalCanvasView {
      rememberFocus(current)
      if current === lastFocusedPane { return current }
    }
    guard let pane = lastFocusedPane, pane.window != nil,
      windows.contains(where: { $0.panes.contains { $0 === pane } })
    else { return nil }
    return pane
  }
  func applyPreferences(_ preferences: TerminalPreferences) {
    preferences.save()
    clipboardAccess.allowsReads = preferences.desktop.allowsClipboardReads
    windows.lazy.flatMap { $0.panes }.forEach { $0.apply(preferences.view) }
    windows.forEach { $0.applyPanePresentationPreferences(preferences) }
    menu()
    preferencesWindow?.reload()
  }
  func remove(_ window: TerminalWindow) { windows.removeAll { $0 === window }; recoveryChanged() }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    // A reopen can arrive during launch, before the first window is on
    // screen and counted as visible. Opening another then gives two windows,
    // so the test is whether any window exists. AppKit brings a minimised
    // one back itself.
    if finishedLaunching, windows.isEmpty { newWindow(nil) }
    return true
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    // Asked again: the first answer is still to come, or it was given and
    // the quit it allowed did not happen. Waiting for an answer that was
    // already given would never end.
    guard !terminationRequested else { return terminationReply?.isSent == true ? .terminateNow : .terminateLater }
    let reply = TerminationReply()
    terminationReply = reply
    // AppKit's terminate-later loop runs in modalPanel mode, so a default-mode
    // dispatch callback can remain blocked by the very termination it resolves.
    let modes: [RunLoop.Mode] = [.modalPanel, .default]
    let cleanups = DispatchGroup()
    // A logout, restart or shutdown ends the programs whatever the app does.
    // The saved state is then kept, and the next launch restores it as after
    // a crash. The last layout and the checkpoints still owed are written
    // while the panes are open, so this comes before the quit is recorded
    // and the windows close after it; two seconds is the limit for it.
    if let coordinator = recoveryCoordinator,
      Self.endsLoginSession(NSAppleEventManager.shared().currentAppleEvent) {
      let kept = DispatchGroup()
      kept.enter()
      coordinator.keepForNextLaunch { kept.leave() }
      terminationRequested = true
      resumePending = nil
      // Used on the main thread only; the notification's queue just passes it on.
      nonisolated(unsafe) let limit = Timer(timeInterval: 2, repeats: false) { [weak self] _ in
        MainActor.assumeIsolated { self?.recoveryCoordinator?.keepForNextLaunch() }
      }
      modes.forEach { RunLoop.main.add(limit, forMode: $0) }
      kept.notify(queue: .global(qos: .userInteractive)) { [weak self] in
        RunLoop.main.perform(inModes: modes) { [weak self] in
          MainActor.assumeIsolated {
            limit.invalidate()
            self?.closeWindowsForTermination(cleanups: cleanups, reply: reply, modes: modes)
          }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
      }
      return .terminateLater
    }
    terminationRequested = true
    resumePending = nil
    if let coordinator = recoveryCoordinator {
      cleanups.enter()
      coordinator.cancelForNormalQuit { cleanups.leave() }
    }
    closeWindowsForTermination(cleanups: cleanups, reply: reply, modes: modes)
    return .terminateLater
  }
  /// Whether the quit request comes from a logout, restart or shutdown.
  nonisolated static func endsLoginSession(_ event: NSAppleEventDescriptor?) -> Bool {
    guard let reason = event?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue else { return false }
    return [kAELogOut, kAEReallyLogOut, kAERestart, kAEShutDown].contains { OSType($0) == reason }
  }
  private func closeWindowsForTermination(cleanups: DispatchGroup, reply: TerminationReply, modes: [RunLoop.Mode]) {
    let closing = windows
    windows.removeAll()
    closing.forEach { $0.closeForTermination() }
    // Closing hangs every child up. The app leaves as soon as the last one
    // has been reaped, which for a shell at its prompt is a few milliseconds.
    // That includes children of panes closed earlier: closing the last window
    // is what brings the app here. A child that ignores the hang-up is killed
    // by its session after two seconds; the timer is the limit for anything
    // that outlasts even that.
    Self.waitForTerminationCleanups(cleanups: cleanups, reply: reply, modes: modes)
    let limit = Timer(timeInterval: 3, repeats: false) { _ in reply.send() }
    modes.forEach { RunLoop.main.add(limit, forMode: $0) }
  }
  private nonisolated static func waitForTerminationCleanups(
    cleanups: DispatchGroup, reply: TerminationReply, modes: [RunLoop.Mode]
  ) {
    cleanups.enter()
    LiveChildren.whenNoneRemain { cleanups.leave() }
    cleanups.notify(queue: .global(qos: .userInteractive)) {
      RunLoop.main.perform(inModes: modes) { reply.send() }
      CFRunLoopWakeUp(CFRunLoopGetMain())
    }
  }
  private func menu() {
    let menus = MainMenu.build(delegate: self, tabNavigation: tabNavigation,
      configuration: TerminalPreferences.current.desktop)
    NSApp.mainMenu = menus.bar
    NSApp.windowsMenu = menus.windows
  }
  /// Adds a window to the app and brings it forward.
  func show(_ window: TerminalWindow) {
    windows.append(window)
    window.showWindow(nil)
    window.window?.makeKeyAndOrderFront(nil)
  }
}
