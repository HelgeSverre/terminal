import Foundation
import os
import TerminalEngine

/// A live terminal session bridging a `TerminalEmulator` to either a local PTY
/// child process or a custom `TerminalTransport`.
///
/// Unchecked Sendable: mutable emulator, PTY, transport, and write state is
/// confined to `queue` (scheduled through `readBroker`); cross-thread admission,
/// snapshot publication, event generations, stream/immediate taps, and recovery
/// activity observation are guarded by `admission`, `publication`, `eventLock`,
/// `streamTapLock`, and `recoveryActivityEnabled`; view attachment and
/// `@MainActor` callbacks are owned by `MainActor`.
public final class TerminalSession: @unchecked Sendable {
  struct StreamStatistics {
    var outputEvents = 0, pumpSchedules = 0, pumpTurns = 0, feedCalls = 0, queueHighWater = 0, publishCalls = 0
    var feedBytes: UInt64 = 0, feedNanoseconds: UInt64 = 0, snapshotNanoseconds: UInt64 = 0, pumpNanoseconds: UInt64 = 0
    mutating func observeEventQueue(_ count: Int) { queueHighWater = max(queueHighWater, count) }
  }
  let queue = DispatchQueue(label: "no.helgesverre.terminal.owner", qos: .userInteractive)
  enum Event {
    case output(Data, Int)
    case input(String, UInt32, UInt32, UInt32, Int)
    case keyInput(TerminalKeyEvent, Int)
    case raw(Data, Int)
    case shortcut(Data, Int)
    case resize(Int, Int, Int, Int, Bool)
    // A selection operation remains at the FIFO head until the core's bounded
    // builder resolves it. `began` prevents a resumed owner turn from
    // reinterpreting a hit against a newer document.
    case selection(TerminalSelectionAction, SelectionCompletion?, Int, Bool, Bool)
    // A link validator owns only immutable displayed-row proof plus the
    // already-recognized URL. It remains FIFO head until Core accepts or
    // rejects the proof; Session never reparses policy or terminal text.
    case link(TerminalPresentedContent, URL, LinkCompletion, Int, Bool)
    case configure(TerminalSessionConfiguration)
    case scroll(Int)
    case accessibilityHistory(TerminalHistoryPageRequest, @MainActor (TerminalHistoryPage?) -> Void)
    case find(String, TerminalSearchOptions, SearchCompletion)
    case commandNavigate(Bool)
    case commandHistory(@MainActor ([TerminalCommandRecord]) -> Void)
    case searchAdvance
    case searchNavigate(Bool, @MainActor (HistorySearchPosition?) -> Void)
    case searchClear
    case clearDisplay
    case reset(UInt64)
    case probe(UInt64, @MainActor (Double) -> Void)
    case clipboardDecision(UInt64, Bool, @MainActor (Bool) -> Void)
    case recoveryCheckpoint(Bool, @MainActor (String?, Int, Double?) -> Void)
    case recoveryRead(Int, @MainActor (String?) -> Void)
    case downloadDecision(UInt64, Bool, @MainActor (Data?) -> Void)
    case handoff(@MainActor (SessionHandoff?) -> Void)
    case eof, idle
  }
  private let launchSpec: LaunchSpec?
  package var launchDirectory: String? { launchSpec?.cwd }
  /// How the child was started, or nil for a transport.
  package var launch: LaunchSpec? { launchSpec }
  private var recoverySeed: String?
  /// A child another process started, waiting for this session's first grid.
  private var adoption: SessionHandoff?
  /// When an adopted child started. Such a child is not this process's own:
  /// it cannot be waited for, only watched, its exit status is unknown, and
  /// once it has ended its number may be another process's.
  var adoptedStart: UInt64?
  /// An adopted child's window is still being rebuilt: its pane passes
  /// through sizes it will not keep. They are not sent to the child, which
  /// would redraw for each; the size the pane has at `finishAdoption` is,
  /// if it differs.
  var adoptionSettling = false
  var adoptionFinished = false
  /// A host that never calls `finishAdoption` is taken to have settled.
  static let adoptionSettleSeconds = 2
  /// A copy of the PTY kept for the process that takes this session over.
  var handoffDescriptor: Int32 = -1
  var initialRecoveryConfiguration: TerminalSessionConfiguration?
  var recoveryTiming = RecoveryCheckpointTiming()
  var recoveryCapturing = false
  let recoveryActivityEnabled = OSAllocatedUnfairLock(initialState: false)
  @MainActor package var onRecoveryActivity: (@MainActor () -> Void)? {
    didSet {
      let enabled = onRecoveryActivity != nil
      recoveryActivityEnabled.withLock { $0 = enabled }
    }
  }
  @MainActor package var onRecoveryMetadata: (@MainActor () -> Void)?
  @MainActor package var onRecoveryReady: (@MainActor () -> Void)?
  @MainActor var recoveryReadyDelivered = false
  private let transport: TerminalTransport?
  var connection: TerminalConnection?
  private let awaitsGrid: Bool
  private let initialGrid: (columns: Int, rows: Int)?
  /// The core exists and the child is still to be started.
  private var awaitingGrid = false
  private var exitStatus: Int32 = 0
  private var startedNanoseconds = DispatchTime.now().uptimeNanoseconds
  var ingress = SessionEventQueue<Event>()
  private var queuedOutput: Int { ingress.outputBytes }
  // The broker owns read admission and immutable transfer; terminal state stays on queue.
  var readBroker: PTYReadBroker!
  var readEndpoint: PTYReadEndpoint?
  private var descriptorLifetime: PTYDescriptorLifetime?
  private var bytesParsed: UInt64 = 0
  private var lastParseNs: UInt64 = 0
  private var parserEnded = false
  private var ownerScheduled = false
  private var graphicsTransportWaiting = false
  private var downloadRequests: [UInt64: TerminalDownloadRequest] = [:]
  var core: TerminalEmulator?
  /// Owner queue only; given to the emulator when it starts.
  private var notificationsAvailable = false
  private var observedOSCCodes: Set<Int> = []
  private var pointerShapes: Set<String> = []
  private var glyphCoverage: (@Sendable (UInt32) -> Bool)?
  private let eventLock = NSLock()
  private var requestedEventGeneration: UInt64 = 0
  /// Owner queue only.
  private var activeEventGeneration: UInt64 = 0
  private let streamTapLock = NSLock()
  private var storedOnOutput: (@Sendable (Data, UInt64) -> Void)?
  private var storedOnInput: (@Sendable (Data, UInt64) -> Void)?
  private var storedOnSnapshotImmediate: (@Sendable (TerminalSnapshot) -> Bool)?
  var master: Int32 = -1
  var pid: Int32 = -1
  var reaped = false
  var readEnded = false
  var writeEnded = false
  var closed = false
  private var writeSuspended = false
  private var clipboardClosedNotified = false
  private var clipboardCloseDelivered = false
  private var writer: DispatchSourceWrite?
  private var statusReader: DispatchSourceRead?
  var process: DispatchSourceProcess?
  var writes: [WriteTransaction] = []
  private var writeID: UInt64 = 0
  private var collectingPaste = false
  var columns = 80
  var rowCount = 24
  var cellWidthPx = 8
  var cellHeightPx = 16
  private var resizePending = false
  var queuedResizeCount = 0
  /// The size the view last asked for, kept so a resize refused for want of
  /// reflow budget can be asked for again.
  var wantedGrid: (cols: Int, rows: Int, cellWidth: Int, cellHeight: Int)?
  private var resizeRetryDelay = TerminalSession.firstResizeRetryDelay
  private static let firstResizeRetryDelay = 16
  var selectionPending = false
  var linkPending = false
  var configuration = TerminalSessionConfiguration()
  var imageCache: [ImageKey: ImagePixels] = [:]
  var publishScheduled = false
  var lastPublishUptime: UInt64 = 0
  static let publishIntervalNanoseconds: UInt64 = 8_000_000
  var mainDelivery = MainDeliveryState()
  var animationPublishScheduled = false
  var streamStatistics: StreamStatistics?
  let admission = NSLock()
  var admittedBytes = 0
  // A copied String can be 16 MiB. One result may wait for the main actor;
  // further copy requests receive bounded backpressure instead of retaining
  // an unbounded set of immutable completion payloads.
  var outstandingSelectionCopyCompletions = 0
  private var outstandingHistoryPage = false
  var selectionDeliveries: [SelectionDelivery] = []
  var linkDeliveries: [LinkDelivery] = []
  // EOF closes the PTY writer but leaves the retained terminal screen
  // owner-validatable. Only explicit Session.close shuts that read-only
  // interaction surface and cancels already-computed Main callbacks.
  private var accepting = true
  var interactionClosed = false
  let publication = NSLock()
  var latest: TerminalSnapshot?
  var deliveryScheduled = false
  /// The working directory the child last reported, as an OSC 7 location.
  @MainActor package internal(set) var deliveredDirectory: String?
  @MainActor private var deliveredGridSize: (columns: Int, rows: Int)?
  private lazy var historySearch = HistorySearch(session: self)
  /// Identifies this session's clipboard requests, for a host that scopes
  /// a paste event's password to the session.
  package let clipboardSessionID = UUID()
  @MainActor package var onSnapshot: (@MainActor (TerminalSnapshot) -> Void)?
  /// Called synchronously on the session owner queue when a snapshot is
  /// published, allowing the renderer to start encoding without waiting for a
  /// main-thread run-loop hop. Returns `true` when the frame was submitted
  /// directly to the renderer.
  package var onSnapshotImmediate: (@Sendable (TerminalSnapshot) -> Bool)? {
    get { streamTapLock.lock(); defer { streamTapLock.unlock() }; return storedOnSnapshotImmediate }
    set { streamTapLock.lock(); storedOnSnapshotImmediate = newValue; streamTapLock.unlock() }
  }
  /// A line of text about the session's life, for a log or a status bar.
  /// Launch failures also arrive, typed, on `onLaunchFailure`.
  @MainActor public var onStatus: (@MainActor (String) -> Void)?
  /// The same lines, for the view the session is shown in.
  @MainActor package var onViewStatus: (@MainActor (String) -> Void)?
  /// The child's process ID, once it has started.
  @MainActor public internal(set) var processIdentifier: Int32?
  /// The directory the child last reported with OSC 7, when it named one on
  /// this Mac.
  @MainActor public var workingDirectory: URL? {
    guard let location = deliveredDirectory, let url = URL(string: location), url.isFileURL else { return nil }
    return url
  }
  /// Called when `workingDirectory` changes to a different local file URL or nil.
  @MainActor public var onWorkingDirectory: (@MainActor (URL?) -> Void)?
  /// The program rang the bell (BEL). Bells that arrive together are
  /// reported once. The terminal makes no sound of its own.
  @MainActor public var onBell: (@MainActor () -> Void)?
  /// A desktop notification the program asked for (OSC 9, 777 or 99), or
  /// its request to close one. The host decides whether to show it.
  @MainActor public var onNotification: (@MainActor (TerminalNotificationRequest) -> Void)?
  /// Shell-reported OSC 133 command lifecycle markers, delivered on the main actor.
  @MainActor public var onCommandEvent: (@MainActor (TerminalCommandEvent) -> Void)?
  /// Observed numeric OSC events configured with `setObservedOSCCodes(_:)`,
  /// delivered on the main actor. Clipboard codes 52 and 5522 are never emitted.
  @MainActor public var onOSCEvent: (@MainActor (TerminalOSCEvent) -> Void)?
  /// Called on the main actor whenever the committed grid `(columns, rows)` changes.
  @MainActor public var onResize: (@MainActor (Int, Int) -> Void)?
  /// Called on the main actor when a `TerminalTransport` asks for a grid resize
  /// via `TerminalConnection.requestResize(columns:rows:)`.
  @MainActor public var onTransportResizeRequest: (@MainActor (Int, Int) -> Void)?
  /// Read-only tap invoked off the main actor with each raw byte chunk read
  /// from the PTY or transport and its monotonic uptime timestamp in nanoseconds.
  public var onOutput: (@Sendable (Data, UInt64) -> Void)? {
    get { streamTapLock.lock(); defer { streamTapLock.unlock() }; return storedOnOutput }
    set { streamTapLock.lock(); storedOnOutput = newValue; streamTapLock.unlock() }
  }
  /// Opt-in read-only tap invoked off the main actor with raw bytes written to
  /// the PTY or transport and a monotonic uptime timestamp in nanoseconds.
  /// Disabled (`nil`) by default.
  public var onInput: (@Sendable (Data, UInt64) -> Void)? {
    get { streamTapLock.lock(); defer { streamTapLock.unlock() }; return storedOnInput }
    set { streamTapLock.lock(); storedOnInput = newValue; streamTapLock.unlock() }
  }
  /// Configures which numeric OSC codes are delivered to `onOSCEvent`.
  /// Clipboard codes (`52` and `5522`) are always excluded.
  public func setObservedOSCCodes(_ codes: Set<Int>) {
    let filtered = codes.subtracting(TerminalCustomOSC.excludedCodes).filter { $0 >= 0 }
    readBroker.submit { [self] in
      guard observedOSCCodes != filtered else { return }
      observedOSCCodes = filtered
      core?.setObservedOSCCodes(filtered)
    }
  }
  /// The OSC 22 pointer shapes the view shows; a program can set only these.
  package func setPointerShapes(_ shapes: Set<String>) {
    readBroker.submit { [self] in
      pointerShapes = shapes
      core?.pointerShapes = shapes
    }
  }
  /// Whether the host posts notifications, so the terminal accepts and
  /// answers them (OSC 9, 777 and 99). Off by default.
  public func setNotificationsAvailable(_ available: Bool) {
    readBroker.submit { [self] in
      notificationsAvailable = available
      core?.notificationsAvailable = available
    }
  }
  /// Called once when the child could not be started.
  @MainActor public var onLaunchFailure: (@MainActor (SessionLaunchFailure) -> Void)?
  /// Whether a view shows this session. A session serves one view.
  @MainActor private var hasView = false
  /// Claims the session for a view. A second view on the same session would
  /// take the first one's snapshots, so it is a programming error.
  @MainActor package func attachView() {
    precondition(!hasView, "A TerminalSession serves one TerminalCanvasView")
    hasView = true
  }
  /// Gives the session up when its view goes, so a new view can show it:
  /// SwiftUI may make a view again for the same session.
  @MainActor package func detachView() {
    hasView = false
    onSnapshot = nil
    onSnapshotImmediate = nil
    onViewStatus = nil
    onClipboardWrite = nil
    onClipboardRead = nil
  }
  /// Requests a snapshot of the current live screen even when grid size and
  /// output are unchanged, so a newly attached view renders immediately.
  package func requestSnapshot() {
    readBroker.submit { [self] in
      guard !closed, core != nil else { return }
      publish()
    }
  }
  /// Called once, when the child has exited and its last output is parsed.
  @MainActor public var onEnd: (@MainActor (SessionEnd) -> Void)?
  @MainActor package var onClipboardWrite: (@MainActor (ClipboardWriteRequest) -> Void)?
  /// A program asks to read the clipboard (OSC 5522). Without a handler it is refused.
  @MainActor package var onClipboardRead: (@MainActor (ClipboardReadRequest) -> Void)?
  /// A bounded completed-file offer. No dialog or file write is initiated by
  /// the session. With no handler, offers are dismissed.
  @MainActor public var onDownload: (@MainActor (TerminalDownloadRequest) -> Void)?
  private var onClipboardClosed: (@MainActor (UUID) -> Void)?
  /// With `startsAtFirstGrid` the child is started when the pane's first
  /// size arrives, on a terminal of that size. A pane is created before it
  /// is laid out; a shell started at once would draw its first prompt for
  /// 80 columns and be resized a moment later, which leaves a stray `%` line
  /// or a misplaced right prompt behind. When both `initialColumns` and
  /// `initialRows` are provided within `1...4096` (and at most 1,048,576
  /// cells), the session starts immediately at that size.
  public convenience init(launch: LaunchSpec, startsAtFirstGrid: Bool = false,
                          initialColumns: Int? = nil, initialRows: Int? = nil) {
    self.init(launch: launch, transport: nil, startsAtFirstGrid: startsAtFirstGrid,
              initialColumns: initialColumns, initialRows: initialRows)
  }
  package convenience init(recovering launch: LaunchSpec, text: String, startsAtFirstGrid: Bool = false) {
    self.init(launch: launch, transport: nil, startsAtFirstGrid: startsAtFirstGrid, recoverySeed: text)
  }
  /// A session with no local process: `transport` is its far end. The
  /// session reports its end when the transport ends its connection, and
  /// `processIdentifier` stays nil. When both `initialColumns` and
  /// `initialRows` are provided within `1...4096` (and at most 1,048,576
  /// cells), the session starts immediately at that size.
  public convenience init(transport: TerminalTransport, startsAtFirstGrid: Bool = false,
                          initialColumns: Int? = nil, initialRows: Int? = nil) {
    self.init(launch: nil, transport: transport, startsAtFirstGrid: startsAtFirstGrid,
              initialColumns: initialColumns, initialRows: initialRows)
  }
  /// Continues a child that a session in another process gave up with
  /// `detachForHandoff`. `launch` describes how it was started; nothing is
  /// started again.
  package convenience init(adopting handoff: SessionHandoff, launch: LaunchSpec) {
    self.init(launch: launch, transport: nil, startsAtFirstGrid: true, adoption: handoff)
  }
  private init(launch: LaunchSpec?, transport: TerminalTransport?, startsAtFirstGrid: Bool, recoverySeed: String? = nil,
               adoption: SessionHandoff? = nil, initialColumns: Int? = nil, initialRows: Int? = nil) {
    launchSpec = launch
    self.adoption = adoption
    self.recoverySeed = recoverySeed
    self.transport = transport
    awaitsGrid = startsAtFirstGrid
    if let initialColumns, let initialRows,
       (1...4096).contains(initialColumns), (1...4096).contains(initialRows),
       initialColumns <= 1_048_576 / initialRows {
      initialGrid = (initialColumns, initialRows)
      columns = initialColumns
      rowCount = initialRows
    } else {
      initialGrid = nil
    }
    if SessionDiagnostics.collectsStreamStatistics { streamStatistics = StreamStatistics() }
    readBroker = PTYReadBroker(owner: queue, diagnostics: streamStatistics != nil, deliver: { [weak self] bytes in
      guard let self else { return }
      guard !closed else { readBroker.consumed(bytes.count, completedNode: true); return }
      self.emitOutputTap(bytes)
      enqueue(.output(bytes, 0))
    }, ended: { [weak self] error in
      guard let self, !closed else { return }
      if error != 0 && error != EIO { report("PTY read failed: \(String(cString: strerror(error)))") }
      endRead()
      enqueue(.eof)
    })
    readBroker.submit { [self] in start() }
  }
  /// A session released without `close()` ends here: its child is hung up
  /// and, if it stays, killed. Nothing else refers to the session by now, so
  /// its state is touched without its queue.
  deinit {
    readEndpoint?.close()
    if writeSuspended { writer?.resume() }
    writer?.cancel()
    statusReader?.cancel()
    process?.cancel()
    if pid > 0, !reaped { Self.endAbandonedChild(pid, adoptedStart: adoptedStart) }
  }
  /// Calls `handler` once, off the main thread, when no child started by any
  /// session remains.
  public static func whenNoChildrenRemain(_ handler: @escaping @Sendable () -> Void) {
    LiveChildren.whenNoneRemain(handler)
  }
  /// Suspends until no child started by any session remains.
  public static func waitForChildrenToExit() async {
    await withCheckedContinuation { continuation in
      LiveChildren.whenNoneRemain { continuation.resume() }
    }
  }
  /// Hangs up a child whose session is gone, kills it after two seconds if
  /// it is still there, and reaps it. An unused early child was never added
  /// to LiveChildren; only an adopted session contributes to that count.
  static func endAbandonedChild(_ pid: Int32, counted: Bool = true, adoptedStart: UInt64? = nil) {
    // An adopted child that has ended left its number free for another
    // process, which must not be signalled in its place.
    let present: @Sendable () -> Bool = { adoptedStart.map { ProcessIdentity.holds(pid, startedAt: $0) } ?? true }
    guard present() else {
      if counted { LiveChildren.ended() }
      return
    }
    kill(pid, SIGHUP)
    abandonedQueue.async {
      _ = abandoned.withLock { $0.insert(pid) }
      reapAbandonedChild(pid, attempt: 0, counted: counted, adoptedStart: adoptedStart)
    }
    abandonedQueue.asyncAfter(deadline: .now() + .seconds(2)) {
      if abandoned.withLock({ $0.contains(pid) }), present() { kill(pid, SIGKILL) }
    }
  }
  /// On `abandonedQueue`. Asks again every 50 ms until the child can be
  /// reaped: an exit notification can arrive before `waitpid` will answer,
  /// so this polls instead of waiting for one.
  private static func reapAbandonedChild(_ pid: Int32, attempt: Int, counted: Bool, adoptedStart: UInt64?) {
    var status: Int32 = 0
    let result = waitpid(pid, &status, WNOHANG)
    // A child adopted from another process has another parent and cannot be
    // waited for: it is there while its number is still its own.
    let running = adoptedStart.map { ProcessIdentity.holds(pid, startedAt: $0) } ?? (result == 0)
    if running, attempt < 200 {
      abandonedQueue.asyncAfter(deadline: .now() + .milliseconds(50)) {
        reapAbandonedChild(pid, attempt: attempt + 1, counted: counted, adoptedStart: adoptedStart)
      }
      return
    }
    if result != 0, counted { LiveChildren.ended() }
    _ = abandoned.withLock { $0.remove(pid) }
  }
  private static let abandonedQueue = DispatchQueue(label: "no.helgesverre.terminal.abandoned-children")
  /// Children whose sessions are gone, until they are reaped.
  private static let abandoned = OSAllocatedUnfairLock<Set<Int32>>(initialState: [])
  static var now: UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }
  private var writeBytes: Int { writes.reduce(0) { $0 + $1.remaining } }
  func report(_ text: String) {
    DispatchQueue.main.async { [weak self] in
      self?.onStatus?(text)
      self?.onViewStatus?(text)
    }
  }
  func fail(_ failure: SessionLaunchFailure, _ text: String) {
    switch failure {
    case .engineUnavailable, .invalidArguments, .spawn: stopAcceptingInput()
    case .stage, .handshake: break
    }
    report(text)
    DispatchQueue.main.async { [weak self] in self?.onLaunchFailure?(failure) }
  }
  enum Admission {
    case accepted, busy, closed
    var message: String { self == .busy ? "Input busy" : "Input closed" }
  }
  func reserve(_ cost: Int, control: Bool = false) -> Admission {
    admission.lock()
    defer { admission.unlock() }
    let limit = 2 * 1024 * 1024 - (control ? 0 : 65_536)
    guard accepting, !interactionClosed else { return .closed }
    guard cost <= limit, admittedBytes + cost <= limit else { return .busy }
    admittedBytes += cost
    return .accepted
  }
  func reserveInteraction(_ cost: Int, control: Bool = false) -> Admission {
    admission.lock()
    defer { admission.unlock() }
    let limit = 2 * 1024 * 1024 - (control ? 0 : 65_536)
    guard !interactionClosed else { return .closed }
    guard cost <= limit, admittedBytes + cost <= limit else { return .busy }
    admittedBytes += cost
    return .accepted
  }
  func release(_ cost: Int) {
    admission.lock()
    admittedBytes -= cost
    admission.unlock()
  }
  private func stopAcceptingInput() {
    admission.lock(); accepting = false; admission.unlock()
  }
  private func closeInteractions() {
    admission.lock()
    accepting = false
    interactionClosed = true
    admission.unlock()
  }
  private func notifyClipboardClosed() {
    guard !clipboardClosedNotified else { return }
    clipboardClosedNotified = true
    deliverClipboardCloseIfPossible()
  }
  private func deliverClipboardCloseIfPossible() {
    guard clipboardClosedNotified, !clipboardCloseDelivered, let handler = onClipboardClosed else { return }
    clipboardCloseDelivered = true
    let id = clipboardSessionID
    DispatchQueue.main.async { handler(id) }
  }
  private var isInteractionClosed: Bool {
    admission.lock(); defer { admission.unlock() }
    return interactionClosed
  }
  private func advanceEventGeneration() -> UInt64 {
    eventLock.lock()
    requestedEventGeneration &+= 1
    let generation = requestedEventGeneration
    eventLock.unlock()
    return generation
  }
  private func activeGenerationIfCurrent() -> UInt64? {
    eventLock.lock()
    let current = requestedEventGeneration
    eventLock.unlock()
    return activeEventGeneration == current ? activeEventGeneration : nil
  }
  private func isEventGenerationCurrent(_ generation: UInt64) -> Bool {
    eventLock.lock()
    let current = requestedEventGeneration
    eventLock.unlock()
    return current == generation
  }
  private func emitOutputTap(_ bytes: Data) {
    guard !bytes.isEmpty else { return }
    streamTapLock.lock()
    let handler = storedOnOutput
    streamTapLock.unlock()
    guard let handler else { return }
    handler(bytes, DispatchTime.now().uptimeNanoseconds)
  }
  @MainActor private func deliverResize(columns: Int, rows: Int) {
    if let previous = deliveredGridSize, previous.columns == columns && previous.rows == rows {
      return
    }
    deliveredGridSize = (columns, rows)
    onResize?(columns, rows)
  }
  private var acceptingClipboardRequests: Bool {
    admission.lock(); defer { admission.unlock() }
    return accepting && !interactionClosed
  }
  /// Answers programs' font coverage queries (OSC 7771, APC 25a1) with
  /// whether the view's fonts draw a code point. Nil leaves them unanswered.
  package func setGlyphCoverage(_ coverage: (@Sendable (UInt32) -> Bool)?) {
    readBroker.submit { [self] in
      glyphCoverage = coverage
      core?.glyphCoverage = coverage
    }
  }
  private func start() {
    let startColumns = initialGrid?.columns ?? 80
    let startRows = initialGrid?.rows ?? 24
    let emulator = TerminalEmulator(columns: startColumns, rows: startRows)
    columns = startColumns
    rowCount = startRows
    core = emulator
    emulator.notificationsAvailable = notificationsAvailable
    emulator.setObservedOSCCodes(observedOSCCodes)
    emulator.pointerShapes = pointerShapes
    emulator.glyphCoverage = glyphCoverage
    emulator.enableAsynchronousGraphics()
    guard launchSpec?.isValid != false else { return fail(.invalidArguments, "Invalid launch arguments") }
    if let initialGrid {
      return launch(columns: initialGrid.columns, rows: initialGrid.rows, cellWidth: 0, cellHeight: 0)
    }
    guard awaitsGrid else { return launch(columns: 80, rows: 24, cellWidth: 0, cellHeight: 0) }
    awaitingGrid = true
    // A pane that is never laid out still gets its shell.
    queue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
      guard let self else { return }
      self.readBroker.submit { [self] in
        guard self.awaitingGrid, !self.closed else { return }
        self.awaitingGrid = false
        self.launch(columns: 80, rows: 24, cellWidth: 0, cellHeight: 0)
      }
    }
  }
  /// Starts the child on a terminal of the given size and attaches to it.
  private func launch(columns: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
    if let text = recoverySeed, let core {
      // The saved lines belong to this pane's first measured grid. Seeding
      // at the placeholder 80-column size can wrap twice as many physical
      // rows and evict the oldest half before a 160-column pane is resized.
      let value = initialRecoveryConfiguration ?? configuration
      core.setHistoryLimit(value.historyRows)
      core.setGraphemeClusteringDefault(value.graphemeClustering)
      guard core.resize(columns: columns, rows: rows, cellWidth: max(0, cellWidth), cellHeight: max(0, cellHeight)) else {
        return fail(.engineUnavailable, "Unable to prepare restored terminal grid")
      }
      self.columns = columns; rowCount = rows
      cellWidthPx = cellWidth; cellHeightPx = cellHeight
      recoverySeed = nil
      initialRecoveryConfiguration = nil
      core.seedRecovery(text)
      schedulePublish()
    }
    guard let spec = launchSpec else {
      return connect(columns: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
    }
    if let handoff = adoption {
      adoption = nil
      return adopt(handoff, cellWidth: cellWidth, cellHeight: cellHeight)
    }
    let adopted = EarlyChild.adopt(spec)
    let child = adopted ?? spec.spawn(columns: columns, rows: rows)
    guard child.error == 0 else {
      let reason = String(cString: strerror(child.error))
      // Without a launcher the failing step is known here, and no child follows.
      guard child.stage == 0 else {
        stopAcceptingInput()
        return fail(.stage(SessionLaunchFailure.Stage(rawValue: child.stage), errno: child.error),
                    "Launch stage \(child.stage) failed: \(reason)")
      }
      return fail(.spawn(errno: child.error), "Launch failed: \(reason)")
    }
    master = child.master
    pid = child.pid
    let started = child.pid
    DispatchQueue.main.async { [weak self] in self?.processIdentifier = started }
    if adopted == nil, cellWidth > 0 {
      // The pixel size too, before the child looks: the resize that follows
      // then changes nothing and sends it no signal.
      var size = winsize(
        ws_row: UInt16(rows), ws_col: UInt16(columns),
        ws_xpixel: UInt16(clamping: columns * cellWidth), ws_ypixel: UInt16(clamping: rows * cellHeight))
      _ = ioctl(master, TIOCSWINSZ, &size)
    }
    LiveChildren.started()
    attach()
    let fd = child.status
    let status = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    var failure = Data()
    status.setEventHandler { [weak self, weak status] in
      var bytes = [UInt8](repeating: 0, count: 64)
      let count = Darwin.read(fd, &bytes, bytes.count)
      if count > 0 {
        failure.append(contentsOf: bytes.prefix(count))
        if failure.count >= 8 {
          let stage = failure.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
          let error = failure.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: 4, as: Int32.self)
          }
          self?.fail(
            .stage(SessionLaunchFailure.Stage(rawValue: stage), errno: error),
            "Launch stage \(stage) failed: \(String(cString:strerror(error)))")
          status?.cancel()
        }
      } else if count == 0 {
        status?.cancel()
      } else if errno != EAGAIN && errno != EINTR {
        self?.fail(.handshake, "Launch handshake failed")
        status?.cancel()
      }
    }
    status.setCancelHandler { Darwin.close(fd) }
    statusReader = status
    status.resume()
    let p = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
    // Weak: a session its host has let go of is not kept alive by its child.
    p.setEventHandler { [weak self] in self?.reap() }
    process = p
    p.resume()
    reap()
    publish()
    scheduleOwner()
  }
  /// Starts the transport on a terminal of the given size.
  private func connect(columns: Int, rows: Int, cellWidth: Int, cellHeight: Int) {
    guard let transport else { return }
    switch TerminalConnection.socketPair() {
    case .failure(let error):
      fail(.spawn(errno: error.code.rawValue), "Transport failed: \(String(cString: strerror(error.code.rawValue)))")
    case .success(let ends):
      master = ends.session
      // There is no child to wait for: the end of the stream is the end.
      reaped = true
      let line = TerminalConnection(descriptor: ends.transport, transport: transport)
      line.onResizeRequest = { [weak self] columns, rows in
        DispatchQueue.main.async { [weak self] in
          guard let self, !self.isInteractionClosed else { return }
          self.onTransportResizeRequest?(columns, rows)
        }
      }
      connection = line
      attach()
      line.start(columns: columns, rows: rows)
      if cellWidth > 0 {
        line.resize(columns: columns, rows: rows, pixelWidth: columns * cellWidth, pixelHeight: rows * cellHeight)
      }
      publish()
      scheduleOwner()
    }
  }
  /// Reads and writes `master`, a PTY or a transport's socket.
  func attach() {
    startedNanoseconds = DispatchTime.now().uptimeNanoseconds
    let lifetime = PTYDescriptorLifetime(descriptor: master, sources: 2)
    descriptorLifetime = lifetime
    let w = DispatchSource.makeWriteSource(fileDescriptor: master, queue: queue)
    writer = w
    w.setEventHandler { [weak self] in self?.flush() }
    w.setCancelHandler { lifetime.sourceCancelled(1) }
    readEndpoint = PTYReadEndpoint(fd: master, broker: readBroker, lifetime: lifetime,
      eofObserved: { [weak self] in self?.stopAcceptingInput() })
    w.resume()
    w.suspend()
    writeSuspended = true
  }
  /// The child is gone and everything it wrote is on screen.
  private func finish() {
    report("Session finished")
    // WIFEXITED and a zero WEXITSTATUS.
    let failure = connection?.failure
    let clean = exitStatus & 0x7f == 0 && (exitStatus >> 8) & 0xff == 0 && failure == nil
    let seconds = Double(DispatchTime.now().uptimeNanoseconds &- startedNanoseconds) / 1e9
    let end = SessionEnd(
      exitedCleanly: clean, seconds: seconds, ranLoginShell: launchSpec?.isLoginShell == true,
      waitStatus: exitStatus, hadChild: launchSpec != nil, transportError: failure)
    DispatchQueue.main.async { [weak self] in self?.onEnd?(end) }
  }
  func reap() {
    guard !reaped, pid > 0 else { return }
    var status: Int32 = 0
    let result = waitpid(pid, &status, WNOHANG)
    // An adopted child has another parent: it can only be seen to be gone,
    // which it is once its number is no longer its own.
    if result == pid || (result < 0 && adoptedStart.map { !ProcessIdentity.holds(pid, startedAt: $0) } == true) {
      reaped = true
      LiveChildren.ended()
      process?.cancel()
      process = nil
      exitStatus = result == pid ? status : 0
      report("Process exited (status \(status)); draining output")
      if parserEnded { finish() }
    }
  }
  func enqueue(_ event: Event) {
    if case .output = event { streamStatistics?.outputEvents += 1 }
    if case .output(let bytes, let offset) = event {
      precondition(offset == 0)
      ingress.appendOutput(bytes)
    } else { ingress.append(event) }
    streamStatistics?.observeEventQueue(ingress.count)
    let immediateIO: Bool = switch event {
    case .output, .input, .keyInput, .raw, .shortcut: true
    default: false
    }
    if immediateIO && !pumping && !ownerScheduled && !closed && !awaitingGrid && !graphicsTransportWaiting && ingress.count == 1 {
      pump()
    } else {
      scheduleOwner()
    }
  }
  private var pumping = false
  func scheduleOwner() {
    guard !closed, !ownerScheduled, !graphicsTransportWaiting, !ingress.isEmpty else { return }
    ownerScheduled = true
    streamStatistics?.pumpSchedules += 1
    readBroker.submit { [self] in
      ownerScheduled = false
      pump()
    }
  }
  private func pump() {
    // Nothing is processed before the child exists; events wait in order.
    guard !closed, !awaitingGrid, !ingress.isEmpty else { return }
    pumping = true
    defer { pumping = false }
    let started = streamStatistics == nil ? 0 : DispatchTime.now().uptimeNanoseconds
    defer {
      if streamStatistics != nil { streamStatistics!.pumpNanoseconds &+= DispatchTime.now().uptimeNanoseconds - started }
    }
    guard let lease = ingress.leaseHead() else { return }
    let event: Event
    switch lease {
    case .vacant: preconditionFailure("Vacant ingress head")
    case .output(let bytes, let offset): event = .output(bytes, offset)
    case .event(let pending): event = pending
    }
    streamStatistics?.pumpTurns += 1
    var complete = true
    var publishNeeded = true
    switch event {
    case .output(let bytes, let offset):
      guard writeBytes < 3 * 1024 * 1024 else {
        updateReadInterest()
        return
      }
      let feedStarted = streamStatistics == nil ? 0 : DispatchTime.now().uptimeNanoseconds
      let used = bytes.withUnsafeBytes {
        core?.feed($0.bindMemory(to: UInt8.self).baseAddress! + offset, count: bytes.count - offset, now: Self.now) ?? 0
      }
      if streamStatistics != nil {
        streamStatistics!.feedCalls += 1
        streamStatistics!.feedBytes &+= UInt64(used)
        streamStatistics!.feedNanoseconds &+= DispatchTime.now().uptimeNanoseconds - feedStarted
      }
      ingress.consumeOutput(used)
      readBroker.consumed(used, completedNode: false)
      bytesParsed += UInt64(used)
      if used > 0 {
        lastParseNs = DispatchTime.now().uptimeNanoseconds
        recoveryDidChange(at: lastParseNs)
      }
      drainReplies()
      drainClipboardWrites()
      drainDownloads()
      drainCommandEvents()
      drainOSCEvents()
      if (core?.takeBells() ?? 0) > 0 {
        DispatchQueue.main.async { [weak self] in self?.onBell?() }
      }
      if let requests = core?.takeNotificationRequests(), !requests.isEmpty {
        DispatchQueue.main.async { [weak self] in
          guard let handler = self?.onNotification else { return }
          for request in requests { handler(request) }
        }
      }
      if offset + used < bytes.count || core?.hasPendingWork == true {
        // The partially consumed output lease remains at the ingress head.
        complete = false
      }
      if let core {
        graphicsTransportWaiting = core.whenGraphicsReady { [weak self] in
          guard let self else { return }
          self.readBroker.submit { [weak self] in
            guard let self else { return }
            self.graphicsTransportWaiting = false
            self.scheduleOwner()
          }
        }
      }
    case .input(let text, let key, let modifiers, let event, let cost):
      publishNeeded = false
      if writeEnded {
        release(cost)
        report("Input closed before delivery")
        break
      }
      // An admitted event waits for write capacity; it is never silently rejected.
      guard writeBytes + text.utf8.count + 256 <= 3 * 1024 * 1024 else { return }
      collectingPaste = key == 1
      let writesBefore = writeID
      let encoded = core?.input(text, key: key, modifiers: modifiers, event: event)
      if let encoded { enqueueWrite(encoded) }
      let accepted = encoded != nil
      collectingPaste = false
      release(cost)
      if !accepted { report("Input rejected by encoding policy") }
      // `input` returns non-nil when an input request was understood even if no
      // bytes were encoded (disabled focus reporting, a modifier, or an
      // unknown physical key). Only bytes accepted for PTY delivery are a
      // semantic edit that retires the owner-held selection.
      if accepted && writeID != writesBefore && key != 2 && event != 2, let core {
        if clearSelectionForAcceptedInput(core) { publishNeeded = true }
      }
      if accepted && key != 2 && event != 2 && configuration.followTailOnInput, core?.followTail() == true {
        publishNeeded = true
      }
    case .keyInput(let input, let cost):
      publishNeeded = false
      if writeEnded {
        release(cost)
        report("Input closed before delivery")
        break
      }
      guard let wireBytes = input.maximumWireBytes, wireBytes <= 3 * 1024 * 1024 else {
        release(cost)
        report("Key input exceeds write limit")
        break
      }
      guard writeBytes <= 3 * 1024 * 1024 - wireBytes else { return }
      let writesBefore = writeID
      let metadata = TerminalInputEncoder.KeyMetadata(
        shifted: input.shiftedScalar != 0 ? UnicodeScalar(input.shiftedScalar).map(Character.init) : nil,
        baseLayout: input.baseLayoutScalar != 0 ? UnicodeScalar(input.baseLayoutScalar).map(Character.init) : nil,
        associatedText: input.text.isEmpty ? nil : input.text,
        legacyText: input.legacyText.isEmpty ? nil : input.legacyText)
      let encoded = core?.input(input.adapterText, key: input.key, modifiers: input.modifiers, event: input.event, metadata: metadata)
      if let encoded { enqueueWrite(encoded) }
      let accepted = encoded != nil
      release(cost)
      if !accepted { report("Input rejected by encoding policy") }
      if accepted && writeID != writesBefore && input.isKeyAction, let core {
        if clearSelectionForAcceptedInput(core) { publishNeeded = true }
      }
      if accepted && input.isKeyAction && configuration.followTailOnInput, core?.followTail() == true {
        publishNeeded = true
      }
    case .clipboardDecision(let requestID, let allowed, let completion):
      let accepted = acceptingClipboardRequests && (core?.completeClipboardRequest(requestID, allowed: allowed) ?? false)
      drainReplies()
      DispatchQueue.main.async { completion(accepted && allowed) }
    case .downloadDecision(let requestID, let take, let completion):
      let file = core?.resolveDownload(requestID, take: take)
      downloadRequests.removeValue(forKey: requestID)
      DispatchQueue.main.async { [weak self] in
        completion(self?.downloadsAvailable == true ? file?.data : nil)
      }
    case .raw(let bytes, let cost):
      publishNeeded = false
      guard writeBytes + bytes.count <= 3 * 1024 * 1024 else { return }
      writeID += 1
      if !writeEnded { writes.append(WriteTransaction(id: writeID, data: bytes, kind: .ordinary)) }
      release(cost)
    case .shortcut(let bytes, let cost):
      publishNeeded = false
      guard writeBytes + bytes.count <= 3 * 1024 * 1024 else { return }
      writeID += 1
      if !writeEnded { writes.append(WriteTransaction(id: writeID, data: bytes, kind: .ordinary)) }
      if !bytes.isEmpty, let core, clearSelectionForAcceptedInput(core) { publishNeeded = true }
      if configuration.followTailOnInput, core?.followTail() == true { publishNeeded = true }
      release(cost)
    case .resize(let cols, let rows, let cw, let ch, let began):
      if !began && queuedResizeCount > 1 {
        // A later size is already queued. Only the last one is shown, so do
        // not reflow the whole document for one that is about to be replaced.
        queuedResizeCount -= 1
        publishNeeded = false
        break
      }
      if !began && cols == columns && rows == rowCount && cw == cellWidthPx && ch == cellHeightPx {
        precondition(queuedResizeCount > 0)
        queuedResizeCount -= 1
        publishNeeded = false
        break
      }
      guard let core else {
        precondition(queuedResizeCount > 0)
        queuedResizeCount -= 1
        report("Resize rejected: terminal is unavailable")
        break
      }
      let progress = began
        ? core.advanceResize()
        : core.beginResize(TerminalResizeGeometry(columns: cols, rows: rows, cellWidth: cw, cellHeight: ch))
      switch progress {
      case .pending:
        resizePending = true
        ingress.replaceHead(with: .resize(cols, rows, cw, ch, true))
        complete = false
        // A builder step leaves the published terminal untouched. Do not make
        // frame cadence depend on how many bounded steps a reflow needs.
        publishNeeded = false
      case .committed(let geometry):
        resizePending = false
        resizeRetryDelay = Self.firstResizeRetryDelay
        precondition(queuedResizeCount > 0)
        queuedResizeCount -= 1
        let sizeChanged = geometry.columns != columns || geometry.rows != rowCount
        columns = geometry.columns
        rowCount = geometry.rows
        cellWidthPx = geometry.cellWidth
        cellHeightPx = geometry.cellHeight
        var size = winsize(
          ws_row: UInt16(geometry.rows), ws_col: UInt16(geometry.columns),
          ws_xpixel: UInt16(clamping: geometry.columns * geometry.cellWidth),
          ws_ypixel: UInt16(clamping: geometry.rows * geometry.cellHeight))
        if let connection {
          connection.resize(
            columns: geometry.columns, rows: geometry.rows,
            pixelWidth: Int(size.ws_xpixel), pixelHeight: Int(size.ws_ypixel))
        } else {
          if let result = descriptorLifetime?.withLease({ ioctl($0, TIOCSWINSZ, &size) }), result < 0 {
            report("PTY resize failed")
          }
          EarlyChild.noteGrid(size)
        }
        if sizeChanged {
          let newColumns = geometry.columns
          let newRows = geometry.rows
          DispatchQueue.main.async { [weak self] in
            self?.deliverResize(columns: newColumns, rows: newRows)
          }
        }
        // A mode 2048 report follows the new size, which the program can
        // then also read with TIOCGWINSZ.
        drainReplies()
      case .rejected(let reason, _):
        resizePending = false
        precondition(queuedResizeCount > 0)
        queuedResizeCount -= 1
        if reason == .processBudget { retryResizeLater() } else { report("Resize rejected: \(reason)") }
      }
    case .selection(let action, let completion, let cost, let began, let retainsCopyResult):
      guard let core else {
        finishSelection(cost: cost, completion: completion, retainsCopyResult: retainsCopyResult,
                        result: .failure(.cancelled))
        break
      }
      let progress = began
        ? core.advanceSelection()
        : core.beginSelection(action)
      switch progress {
      case .pending:
        selectionPending = true
        ingress.replaceHead(with: .selection(action, completion, cost, true, retainsCopyResult))
        complete = false
        // The snapshot remains the last coherent selection while the bridge
        // captures rows or assembles a copy in bounded owner turns.
        publishNeeded = false
      case .completed(let copiedText):
        finishSelection(cost: cost, completion: completion, retainsCopyResult: retainsCopyResult,
                        result: .success(copiedText))
      case .rejected(let failure):
        finishSelection(cost: cost, completion: completion, retainsCopyResult: retainsCopyResult,
                        result: .failure(failure))
      }
    case .link(let content, let target, let completion, let cost, let began):
      guard let core else {
        finishLink(cost: cost, completion: completion, result: .failure(.cancelled))
        break
      }
      let progress = began
        ? core.advancePresentedContent()
        : core.beginPresentedContent(content)
      switch progress {
      case .pending:
        linkPending = true
        ingress.replaceHead(with: .link(content, target, completion, cost, true))
        complete = false
        // Validation is metadata-only but may span bounded owner turns. The
        // previously coherent snapshot remains the only published view.
        publishNeeded = false
      case .accepted:
        finishLink(cost: cost, completion: completion, result: .success(target))
      case .rejected(let failure):
        finishLink(cost: cost, completion: completion, result: .failure(failure))
      }
    case .configure(let value):
      if value.colors != configuration.colors { core?.setColorScheme(value.colors) }
      if value.identity != configuration.identity { core?.setIdentity(value.identity) }
      drainReplies()
      if value.graphemeClustering != configuration.graphemeClustering {
        core?.setGraphemeClusteringDefault(value.graphemeClustering)
      }
      configuration = value
      core?.setHistoryLimit(value.historyRows)
      // Configuration is semantic FIFO state: a later word gesture observes
      // this profile, while an already captured gesture keeps its own value.
      if let core {
        _ = core.beginSelection(.wordProfile(value.selectionWordProfile))
      }
    case .scroll(let delta): core?.scroll(delta)
    case .accessibilityHistory(let request, let completion):
      publishNeeded = false
      finishHistoryPage(core?.accessibilityHistoryPage(request), completion: completion)
    case .find(let query, let options, let completion): historySearch.start(query, options: options, completion: completion)
    case .commandNavigate(let older): core?.navigateCommand(older: older)
    case .commandHistory(let completion):
      let commands = core?.commands() ?? []
      DispatchQueue.main.async { completion(commands) }
      publishNeeded = false
    case .searchAdvance: historySearch.advance()
    case .searchNavigate(let older, let completion):
      let position = core?.navigateSearch(older: older).map {
        HistorySearchPosition(index: $0.position, total: $0.total, capped: $0.capped)
      }
      DispatchQueue.main.async { completion(position) }
    case .searchClear:
      historySearch.cancel()
      core?.clearSearch()
    case .clearDisplay:
      let action = core?.clearDisplay() ?? 0
      recoveryDidChange(at: DispatchTime.now().uptimeNanoseconds)
      if action != 0 { historySearch.cancel() }
      if action == 2 && !writeEnded {
        writeID += 1
        writes.append(WriteTransaction(id: writeID, data: Data([12]), kind: .ordinary))
      }
    case .reset(let generation):
      for request in downloadRequests.values { request.invalidate() }
      downloadRequests.removeAll()
      historySearch.cancel()
      if resizePending, let core {
        core.cancelResize()
        resizePending = false
      }
      if selectionPending, let core {
        core.cancelSelection()
        selectionPending = false
      }
      if linkPending, let core {
        core.cancelPresentedContent()
        linkPending = false
      }
      core?.hardReset()
      imageCache.removeAll()
      eventLock.lock()
      activeEventGeneration = generation
      eventLock.unlock()
      mainDelivery.reset()
      publish()
      publishNeeded = false
    case .probe(let accepted, let completion):
      let delay = Double(DispatchTime.now().uptimeNanoseconds - accepted) / 1_000_000
      DispatchQueue.main.async { completion(delay) }
    case .recoveryCheckpoint(let force, let completion):
      beginRecoveryCheckpoint(force: force, completion: completion)
      publishNeeded = false
    case .recoveryRead(let maximumBytes, let completion):
      if let core, !recoveryCapturing {
        recoveryCapturing = true
        advanceRecovery(core.recoveryCapture(maximumBytes: maximumBytes)) { text, _, _ in completion(text) }
      } else { DispatchQueue.main.async { completion(nil) } }
      publishNeeded = false
    case .handoff(let completion):
      completeHandoff(completion)
      publishNeeded = false
    case .eof:
      parserEnded = true
      core?.finish()
      if reaped { finish() } else { report("PTY ended; waiting for process exit") }
    case .idle: break
    }
    if complete {
      if case .output = event { readBroker.consumed(0, completedNode: true) }
      ingress.completeHead()
    }
    flush()
    updateReadInterest()
    if publishNeeded { schedulePublish() }
    scheduleOwner()
  }
  private func updateReadInterest() { readEndpoint?.update(writeBytes: writeBytes) }
  private func endRead() {
    readEnded = true
    readEndpoint?.close()
    endWrite()
    master = -1
    reap()
  }
  func endWrite() {
    stopAcceptingInput()
    notifyClipboardClosed()
    writeEnded = true
    if writeSuspended {
      writer?.resume()
      writeSuspended = false
    }
    writer?.cancel()
    writes.removeAll()
  }
  private func enqueueWrite(_ data: Data) {
    guard !data.isEmpty, !writeEnded else { return }
    writeID += 1
    writes.append(
      WriteTransaction(
        id: writeID, data: data,
        kind: collectingPaste
          ? .paste(bracketed: data.starts(with: Data("\u{1b}[200~".utf8))) : .ordinary))
  }
  func drainReplies() {
    guard let data = core?.takeReplies(), !data.isEmpty else { return }
    enqueueWrite(data)
  }
  private func drainClipboardWrites() {
    for read in core?.takeClipboardReads() ?? [] {
      let request = ClipboardReadRequest(sessionID: clipboardSessionID, read: read) { [weak self] reply in
        self?.rawInput(reply)
      }
      DispatchQueue.main.async { [weak self, request] in
        guard let self, self.acceptingClipboardRequests, let handler = self.onClipboardRead else { return }
        handler(request)
      }
    }
    for (requestID, items) in core?.takeClipboardWrites() ?? [] {
      let request = ClipboardWriteRequest(
        sessionID: clipboardSessionID, data: items.plainText, items: items,
        live: { [weak self] in self?.acceptingClipboardRequests == true },
        completion: { [weak self] allowed, completion in
          guard let self else { DispatchQueue.main.async { completion(false) }; return }
          self.readBroker.submit {
            guard !self.closed else { DispatchQueue.main.async { completion(false) }; return }
            self.enqueue(.clipboardDecision(requestID, allowed, completion))
          }
        })
      DispatchQueue.main.async { [weak self, request] in
        guard let self, self.acceptingClipboardRequests else { request.resolve(false) { _ in }; return }
        if let handler = self.onClipboardWrite { handler(request) }
        else { request.resolve(false) { _ in } }
      }
    }
  }
  private var downloadsAvailable: Bool {
    admission.lock(); defer { admission.unlock() }; return !interactionClosed
  }
  private func drainCommandEvents() {
    guard let events = core?.takeCommandEvents(), !events.isEmpty,
          let generation = activeGenerationIfCurrent() else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isEventGenerationCurrent(generation), let handler = self.onCommandEvent else { return }
      for event in events {
        guard self.isEventGenerationCurrent(generation) else { return }
        handler(event)
      }
    }
  }
  private func drainOSCEvents() {
    guard let events = core?.takeOSCEvents(), !events.isEmpty,
          let generation = activeGenerationIfCurrent() else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isEventGenerationCurrent(generation), let handler = self.onOSCEvent else { return }
      for event in events {
        guard self.isEventGenerationCurrent(generation) else { return }
        handler(event)
      }
    }
  }
  private func drainDownloads() {
    guard let core else { return }
    let pending = core.pendingDownloads
    let retained = Set(pending.map(\.id))
    for id in Array(downloadRequests.keys) where !retained.contains(id) {
      downloadRequests.removeValue(forKey: id)?.invalidate()
    }
    for file in pending where downloadRequests[file.id] == nil {
      let request = TerminalDownloadRequest(suggestedFilename: file.suggestedFilename, byteCount: file.byteCount,
        generation: file.generation,
        live: { [weak self] in self?.downloadsAvailable == true },
        resolve: { [weak self] take, completion in
          guard let self else { DispatchQueue.main.async { completion(nil) }; return }
          self.readBroker.submit { [weak self] in
            guard let self, !self.closed else { DispatchQueue.main.async { completion(nil) }; return }
            self.enqueue(.downloadDecision(file.id, take, completion))
          }
        })
      downloadRequests[file.id] = request
      DispatchQueue.main.async { [weak self, request] in
        guard let self, request.isAvailable, let handler = self.onDownload else { request.dismiss(); return }
        handler(request)
      }
    }
  }
  package func setClipboardClosedHandler(_ handler: @escaping @MainActor (UUID) -> Void) {
    readBroker.submit { [weak self] in
      guard let self else { return }
      onClipboardClosed = handler
      deliverClipboardCloseIfPossible()
    }
  }
  func flush() {
    // During a handoff the bytes wait for the copy the next owner gets.
    guard !closed, !writeEnded, handoffDescriptor < 0 else { return }
    var turn = 0
    while !writes.isEmpty && turn < 65_536 {
      if writes[0].remaining == 0 {
        writes.removeFirst()
        continue
      }
      let first = writes[0]
      let count = first.data.withUnsafeBytes {
        buffer in
        descriptorLifetime?.withLease { fd in
          Darwin.write(fd, buffer.baseAddress! + first.offset, min(first.remaining, 65_536 - turn))
        } ?? { errno = EPIPE; return -1 }()
      }
      if count > 0 {
        streamTapLock.lock()
        let inputHandler = storedOnInput
        streamTapLock.unlock()
        if let inputHandler {
          let start = first.offset
          let chunk = first.data.subdata(in: start..<(start + count))
          inputHandler(chunk, DispatchTime.now().uptimeNanoseconds)
        }
        writes[0].offset += count
        turn += count
      } else if count < 0 && errno == EINTR {
        continue
      } else if count < 0 && errno == EAGAIN {
        if writeSuspended {
          writer?.resume()
          writeSuspended = false
        }
        updateReadInterest()
        return
      } else {
        report("PTY write closed")
        endWrite()
        scheduleOwner()
        return
      }
    }
    if writes.isEmpty {
      if !writeSuspended {
        writer?.suspend()
        writeSuspended = true
      }
    } else if writeSuspended {
      writer?.resume()
      writeSuspended = false
    }
    updateReadInterest()
    scheduleOwner()
  }
  package func semanticProbe(_ completion: @escaping @MainActor (Double) -> Void) {
    let time = DispatchTime.now().uptimeNanoseconds
    readBroker.submit { [self] in
      guard !closed else { return }
      enqueue(.probe(time, completion))
    }
  }
  package func statistics(_ completion: @escaping @MainActor ([String: Any]) -> Void) {
    readBroker.submit { [self] in
      let readStats = readBroker.snapshot
      let firstReadNs = readStats.firstReadNs
      let bytesRead = readStats.bytesRead
      let elapsed =
        lastParseNs > firstReadNs && firstReadNs > 0
        ? Double(lastParseNs - firstReadNs) / 1_000_000_000 : 0
      var stats: [String: Any] = [
        "bytes_read": bytesRead, "bytes_parsed": bytesParsed, "queued_output_bytes": queuedOutput,
        "history_bytes": core?.historyBytes() ?? 0, "stream_seconds": elapsed,
        "parsed_mib_per_second": elapsed > 0 ? Double(bytesParsed) / 1_048_576 / elapsed : 0,
        "child_reaped": reaped, "read_ended": readEnded, "parser_ended": parserEnded,
        "child_pid": pid,
      ]
      if let stream = streamStatistics {
        stats["stream_diagnostic"] = [
          "read_callbacks": readStats.readCallbacks, "read_calls": readStats.readCalls,
          "output_events": stream.outputEvents, "pump_schedules": stream.pumpSchedules,
          "pump_turns": stream.pumpTurns, "feed_calls": stream.feedCalls,
          "feed_bytes": stream.feedBytes, "event_queue_high_water": stream.queueHighWater,
          "queued_output_bytes_high_water": readStats.queuedBytesHighWater,
          "read_suspends": readStats.suspends, "read_resumes": readStats.resumes,
          "publish_calls": stream.publishCalls,
          "read_nanoseconds": readStats.readNanoseconds, "feed_nanoseconds": stream.feedNanoseconds,
          "snapshot_nanoseconds": stream.snapshotNanoseconds, "pump_nanoseconds": stream.pumpNanoseconds,
        ] as [String: Any]
      }
      DispatchQueue.main.async { completion(stats) }
    }
  }
  /// Applies updated session configuration (scrollback limit, colors, identity,
  /// scroll-on-input, and grapheme clustering) to the running emulator.
  public func configure(_ value: TerminalSessionConfiguration) {
    readBroker.submit { [self] in
      guard !closed else { return }
      if awaitingGrid && (recoverySeed != nil || adoption != nil) { initialRecoveryConfiguration = value }
      enqueue(.configure(value))
    }
  }
  /// Asks again for the wanted size after a resize was refused because other
  /// panes held the process's reflow budget. That budget frees as their
  /// reflows finish, so the refusal is a wait, not an answer: dropping the
  /// resize would leave this pane at a size its view no longer has.
  private func retryResizeLater() {
    let delay = resizeRetryDelay
    resizeRetryDelay = min(250, delay * 2)
    queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
      // A newer request, if one is queued, already carries the wanted size.
      guard let self else { return }
      self.readBroker.submit { [self] in self.resizeToWanted() }
    }
  }
  /// Resizes the terminal grid and notifies the child process or transport.
  /// Dimensions outside `1...4096` are ignored.
  public func resize(columns: Int, rows: Int, cellWidth: Int = 8, cellHeight: Int = 16) {
    readBroker.submit { [self] in
      guard !closed, columns >= 1, rows >= 1, columns <= 4096, rows <= 4096 else { return }
      wantedGrid = (columns, rows, cellWidth, cellHeight)
      if awaitingGrid {
        awaitingGrid = false
        launch(columns: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
      }
      guard !adoptionSettling else { return }
      if columns != self.columns || rows != rowCount || cellWidth != cellWidthPx
        || cellHeight != cellHeightPx || queuedResizeCount > 0
      {
        queuedResizeCount += 1
        enqueue(.resize(columns, rows, cellWidth, cellHeight, false))
      }
    }
  }
  package func resize(cols: Int, rows: Int, cellWidth: Int = 8, cellHeight: Int = 16) {
    resize(columns: cols, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
  }
  /// Moves the view over the history by lines. A positive amount moves
  /// toward older output, a negative one toward the newest.
  public func scroll(_ amount: Int) {
    readBroker.submit { [self] in
      guard !closed else { return }
      enqueue(.scroll(amount))
    }
  }
  /// Scrolls to a retained shell-reported command boundary. With no newer
  /// retained command, forward navigation returns to live output.
  public func navigateCommand(older: Bool) {
    readBroker.submit { [self] in
      guard !closed else { return }
      enqueue(.commandNavigate(older))
    }
  }
  /// Returns at most 512 command records in terminal output order. A record
  /// may outlive its scrollback row; navigation skips evicted row identities.
  public func commandHistory(_ completion: @escaping @MainActor ([TerminalCommandRecord]) -> Void) {
    readBroker.submit { [self] in
      guard !closed else { DispatchQueue.main.async { completion([]) }; return }
      enqueue(.commandHistory(completion))
    }
  }
  /// Clears the visible screen and scrollback buffer without resetting terminal modes.
  public func clearDisplay() {
    readBroker.submit { [self] in
      guard !closed else { return }
      enqueue(.clearDisplay)
    }
  }
  /// Performs a hard terminal reset (RIS), clearing screens, modes, keyboard
  /// flags, cached images, and pending command, OSC, notification, and download
  /// queues without closing the session or detaching its view.
  public func reset() {
    let generation = advanceEventGeneration()
    readBroker.submit { [self] in
      guard !closed else { return }
      enqueue(.reset(generation))
    }
  }
  /// One bounded history page may wait for Main at a time. Reads are FIFO
  /// terminal operations, and never synchronize Main with the owner queue.
  @discardableResult package func accessibilityHistory(
    _ request: TerminalHistoryPageRequest,
    completion: @escaping @MainActor (TerminalHistoryPage?) -> Void
  ) -> Bool {
    admission.lock()
    guard !interactionClosed, !outstandingHistoryPage else { admission.unlock(); return false }
    outstandingHistoryPage = true
    admission.unlock()
    readBroker.submit { [self] in
      guard !closed else { finishHistoryPage(nil, completion: completion); return }
      enqueue(.accessibilityHistory(request, completion))
    }
    return true
  }
  private func finishHistoryPage(
    _ page: TerminalHistoryPage?, completion: @escaping @MainActor (TerminalHistoryPage?) -> Void
  ) {
    DispatchQueue.main.async { [self] in
      admission.lock()
      outstandingHistoryPage = false
      let cancelled = interactionClosed
      admission.unlock()
      completion(cancelled ? nil : page)
    }
  }
  /// Ends the session, cancels pending callbacks, and signals any local child
  /// process (`SIGHUP`, followed by `SIGKILL` after two seconds if still alive).
  public func close() {
    closeInteractions()
    _ = advanceEventGeneration()
    readBroker.submit { [self] in
      guard !closed else { return }
      notifyClipboardClosed()
      closed = true
      for request in downloadRequests.values { request.invalidate() }
      downloadRequests.removeAll()
      historySearch.cancel()
      // A completed copy can still be awaiting its main-actor callback. Close
      // changes every not-yet-delivered result to cancellation before teardown.
      for delivery in selectionDeliveries { delivery.cancel() }
      for delivery in linkDeliveries { delivery.cancel() }
      if resizePending, let core {
        core.cancelResize()
        resizePending = false
      }
      if selectionPending, let core {
        core.cancelSelection()
        selectionPending = false
      }
      if linkPending, let core {
        core.cancelPresentedContent()
        linkPending = false
      }
      for record in ingress.drain() {
        if case .output(let data, let offset) = record {
          readBroker.consumed(data.count - offset, completedNode: true)
          continue
        }
        guard case .event(let event) = record else { continue }
        switch event {
        case .input(_, _, _, _, let cost), .keyInput(_, let cost), .raw(_, let cost), .shortcut(_, let cost): release(cost)
        case .find(_, _, let completion): DispatchQueue.main.async { completion(.cancelled, nil) }
        case .searchNavigate(_, let completion): DispatchQueue.main.async { completion(nil) }
        case .accessibilityHistory(_, let completion): finishHistoryPage(nil, completion: completion)
        case .commandHistory(let completion): DispatchQueue.main.async { completion([]) }
        case .clipboardDecision(_, _, let completion): DispatchQueue.main.async { completion(false) }
        case .recoveryCheckpoint(_, let completion): DispatchQueue.main.async { completion(nil, 0, nil) }
        case .recoveryRead(_, let completion): DispatchQueue.main.async { completion(nil) }
        case .downloadDecision(_, _, let completion): DispatchQueue.main.async { completion(nil) }
        case .handoff(let completion): DispatchQueue.main.async { completion(nil) }
        case .selection(_, let completion, let cost, _, let retainsCopyResult):
          finishSelection(cost: cost, completion: completion, retainsCopyResult: retainsCopyResult,
                          result: .failure(.cancelled))
        case .link(_, _, let completion, let cost, _):
          finishLink(cost: cost, completion: completion, result: .failure(.cancelled))
        default: break
        }
      }
      queuedResizeCount = 0
      readEndpoint?.close()
      endWrite()
      statusReader?.cancel()
      self.core = nil
      reap()
      if !reaped && pid > 0 {
        kill(pid, SIGHUP)
        queue.asyncAfter(deadline: .now() + .seconds(2)) { [self] in
          reap()
          if !reaped { kill(pid, SIGKILL) }
        }
      }
    }
  }
}
