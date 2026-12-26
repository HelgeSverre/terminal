import AppKit
import func TerminalFonts.register
import TerminalInterop
import TerminalHost
import TerminalUI

// A keeper holds the PTYs of a replaced app. It is this executable with no
// interface, decided before anything of the app is set up.
SessionKeeper.runIfRequested()
// The app owns its bundle policy; embedded views use embedded shaders and
// optional TerminalFonts registration.
TerminalResources.bundle = .main
if Bundle.main.resourceURL.map({
  FileManager.default.fileExists(atPath: $0.appendingPathComponent("Fonts").path)
}) != true {
  register()
}

#if TERMINAL_DIAGNOSTICS
let catalogArguments = Array(CommandLine.arguments.prefix { $0 != "--execute" })
if let index = catalogArguments.firstIndex(of: "--font-catalog"),
  catalogArguments.count > index + 1 {
  do {
    let path = CommandLine.arguments[index + 1]
    try FontCatalog.write(to: path)
    let report = FontCatalog.inspect()
    try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
      .write(to: URL(fileURLWithPath: path + ".json"), options: .atomic)
    exit(report["passed"] as? Bool == true ? 0 : 1)
  } catch { fputs("Font catalog failed: \(error)\n", stderr); exit(1) }
}
SmokeStream.runIfRequested()
#endif
// Children are told which version of this terminal they run in.
helge_terminal_set_program_version(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
let stateDirectory = StateLocation.directory(
  arguments: CommandLine.arguments, bundle: Bundle.main.bundleURL, home: FileManager.default.homeDirectoryForCurrentUser)
let recoveryState = SessionStateStore.open(directory: stateDirectory)
// Programs a replaced app left running come before anything saved or new.
let handoffDirectory = SessionHandoffLocation.directory(
  arguments: CommandLine.arguments, bundle: Bundle.main.bundleURL, home: FileManager.default.homeDirectoryForCurrentUser)
let claimedHandoff = SessionHandoffCoordinator.claim(directory: handoffDirectory)
let quitDirectory = QuitHandoff.directory(state: stateDirectory, update: handoffDirectory)
let promptForQuitHandoff = claimedHandoff == nil && QuitHandoff.allowsPrompt(arguments: CommandLine.arguments)
  && (quitDirectory.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
let restoredFirstPane = claimedHandoff != nil || promptForQuitHandoff ? nil : recoveryState?.restored?.windows.first.flatMap { window in
  window.panes.first { $0.id == window.root.panes.first }
}
let firstPaneID = restoredFirstPane?.id ?? (recoveryState != nil ? PaneID() : nil)
if claimedHandoff == nil, !promptForQuitHandoff, let baseLaunch = restoredFirstPane.map({ LaunchSpec.recoveryShell(inheriting: URL(fileURLWithPath: $0.directory).absoluteString) })
  ?? AppDelegate.firstLaunch() {
  let launch = baseLaunch.withResumeFile(firstPaneID.flatMap { recoveryState?.resumeFile($0) })
  let columns = TerminalPreferences.launchInteger("--columns", within: 10...4096)
  let rows = TerminalPreferences.launchInteger("--rows", within: 4...4096)
  let explicitGrid = columns.flatMap { columns in rows.map { (columns, $0) } }
  let launchGridKey = "LaunchGrid"
  let savedGrid: (rows: Int, columns: Int, pixelWidth: Int, pixelHeight: Int)? = {
    guard explicitGrid == nil,
          let saved = UserDefaults.standard.array(forKey: launchGridKey) as? [Int],
          saved.count == 4,
          saved.allSatisfy({ (1...Int(UInt16.max)).contains($0) }) else { return nil }
    return (saved[0], saved[1], saved[2], saved[3])
  }()
  EarlyChild.start(launch, grid: explicitGrid, savedGrid: savedGrid) { rows, columns, pixelWidth, pixelHeight in
    UserDefaults.standard.set([rows, columns, pixelWidth, pixelHeight], forKey: launchGridKey)
  }
}
// The libraries take their measurement switches from the app; they do not
// read its command line.
#if TERMINAL_DIAGNOSTICS
do {
  let arguments = Array(CommandLine.arguments.prefix { $0 != "--execute" })
  SessionDiagnostics.collectsStreamStatistics = arguments.contains("--session-statistics-file")
  RenderingDiagnostics.atlasFallbackBudget = CommandLine.arguments.contains("--atlas-fallback-budget-smoke")
  // These measure or read frames, whatever covers the window they run in.
  RenderingDiagnostics.drawsWhenOccluded =
    arguments.contains("--glyph-smoke") || arguments.contains(PaneDragStressTest.flag)
  if let index = arguments.firstIndex(of: "--first-frame-file"), index + 1 < arguments.count {
    RenderingDiagnostics.firstFrameFile = arguments[index + 1]
  }
  if let index = arguments.firstIndex(of: "--frame-log"), index + 1 < arguments.count {
    RenderingDiagnostics.frameLogFile = arguments[index + 1]
  }
}
#endif
let application = NSApplication.shared
// Started only now: touching Metal before the application object exists
// leaves the first window unable to become key when the app is launched
// without coming to the front, and its first click is then spent on focus.
let delegate = AppDelegate(rendering: RenderingSetup(), recovery: recoveryState, paneID: firstPaneID,
                           handoffDirectory: handoffDirectory, handoff: claimedHandoff,
                           quitDirectory: quitDirectory, promptForQuitHandoff: promptForQuitHandoff)
application.delegate = delegate
application.run()
