import Foundation
import os
import Testing
import TerminalHost

/// Verifies public embedding surface re-exported from `TerminalHost` (without
/// importing `TerminalEngine`) alongside session view-detachment prerequisites.
@Suite(.serialized) @MainActor struct HostEmbeddingTests {
  @Test func lightColorSchemeHasReadableLightPalette() {
    let light = TerminalColorScheme.light
    #expect(TerminalColorScheme.lightANSI.count == 16)
    #expect(light.ansi == TerminalColorScheme.lightANSI)
    #expect(luminance(light.background) > 0.8)
    #expect(luminance(light.foreground) < 0.1)
    #expect(luminance(light.selectionBackground) > 0.7)
    #expect(luminance(light.selectionForeground) < 0.1)
    #expect(light.cursor != light.background)
    #expect(light != TerminalColorScheme.standard)
  }

  @Test func sessionConfigurationConformsToEquatable() {
    let defaults = TerminalSessionConfiguration()
    #expect(defaults == TerminalSessionConfiguration())
    var light = defaults
    light.colors = .light
    #expect(light != defaults)
    #expect(light == TerminalSessionConfiguration(colors: .light))
    var noGrapheme = defaults
    noGrapheme.graphemeClustering = false
    #expect(noGrapheme != defaults)
    #expect(TerminalSessionConfiguration(historyRows: 100) != defaults)
  }

  @Test func sessionEndClosesPaneIsPublic() async {
    let session = TerminalSession(launch: TestEnvironment.shell("exit 0"))
    defer { session.close() }
    var end: SessionEnd?
    session.onEnd = { end = $0 }
    #expect(await TestEnvironment.wait { end != nil })
    #expect(end?.closesPane == false)
  }

  @Test func notificationRequestPublicAPIAndDelivery() async {
    var request = TerminalNotificationRequest()
    request.identifier = "emb-1"
    request.title = "Title"
    request.body = "Body"
    request.occasion = .unfocused
    request.urgency = .critical
    request.focusesOnActivation = false
    request.reportsActivation = true
    request.closes = false
    #expect(request.activationReport == Data("\u{1b}]99;i=emb-1;\u{1b}\\".utf8))
    let anonymous = TerminalNotificationRequest()
    #expect(anonymous.activationReport == Data("\u{1b}]99;i=0;\u{1b}\\".utf8))

    let session = TerminalSession(launch: TestEnvironment.shell(#"printf '\033]99;i=emb-live:p=title;Embedded\033\\'; sleep 0.5"#))
    defer { session.close() }
    session.setNotificationsAvailable(true)
    var received: [TerminalNotificationRequest] = []
    session.onNotification = { received.append($0) }
    #expect(await TestEnvironment.wait { !received.isEmpty })
    #expect(received.first?.identifier == "emb-live")
    #expect(received.first?.title == "Embedded")
  }

  @Test func workingDirectoryCallbackFiresOnlyOnURLChange() async {
    let dirA = "file://localhost/tmp/embed-dir-a"
    let dirB = "file://localhost/tmp/embed-dir-b"
    let script = """
      printf '\\033]7;\(dirA)\\007STEP_A1\\n'
      sleep 0.15
      printf '\\033]7;\(dirA)\\007STEP_A2\\n'
      sleep 0.15
      printf '\\033]7;\(dirB)\\007STEP_B\\n'
      sleep 0.5
      """
    let session = TerminalSession(launch: TestEnvironment.shell(script))
    defer { session.close() }
    var directories: [URL?] = []
    var sawStepB = false
    session.onWorkingDirectory = { directories.append($0) }
    session.onSnapshot = { snapshot in
      let text = snapshot.rows.map { $0.cells.map(\.text).joined() }.joined()
      if text.contains("STEP_B") { sawStepB = true }
    }
    #expect(await TestEnvironment.wait { sawStepB && directories.count >= 2 })
    #expect(directories == [URL(string: dirA), URL(string: dirB)])
  }

  @Test func detachViewClearsViewCallbacksOnlyAndRequestSnapshotPublishesWhileIdle() async {
    let session = TerminalSession(launch: TestEnvironment.shell("printf 'IDLE_EMBED_READY'; exec /bin/sleep 30"))
    defer { session.close() }
    var ready = false
    session.onSnapshot = { snapshot in
      let text = snapshot.rows.map { $0.cells.map(\.text).joined() }.joined()
      if text.contains("IDLE_EMBED_READY") { ready = true }
    }
    #expect(await TestEnvironment.wait { ready })

    var replayed = false
    session.onSnapshot = { snapshot in
      let text = snapshot.rows.map { $0.cells.map(\.text).joined() }.joined()
      if text.contains("IDLE_EMBED_READY") { replayed = true }
    }
    session.requestSnapshot()
    #expect(await TestEnvironment.wait { replayed })

    session.attachView()
    session.onSnapshotImmediate = { _ in false }
    session.onViewStatus = { _ in }
    session.onClipboardWrite = { _ in }
    session.onClipboardRead = { _ in }
    session.onWorkingDirectory = { _ in }
    session.onNotification = { _ in }
    session.onBell = {}
    session.onEnd = { _ in }
    session.onDownload = { _ in }
    session.onStatus = { _ in }
    session.onLaunchFailure = { _ in }
    session.detachView()
    #expect(session.onSnapshot == nil)
    #expect(session.onSnapshotImmediate == nil)
    #expect(session.onViewStatus == nil)
    #expect(session.onClipboardWrite == nil)
    #expect(session.onClipboardRead == nil)
    #expect(session.onWorkingDirectory != nil)
    #expect(session.onNotification != nil)
    #expect(session.onBell != nil)
    #expect(session.onEnd != nil)
    #expect(session.onDownload != nil)
    #expect(session.onStatus != nil)
    #expect(session.onLaunchFailure != nil)
  }

  @Test func childrenDrainHooksCompleteAfterExit() async {
    let session = TerminalSession(launch: TestEnvironment.shell("exit 0"))
    defer { session.close() }
    var ended = false
    session.onEnd = { _ in ended = true }
    #expect(await TestEnvironment.wait { ended })
    let callbackRan = OSAllocatedUnfairLock(initialState: false)
    TerminalSession.whenNoChildrenRemain {
      callbackRan.withLock { $0 = true }
    }
    #expect(await TestEnvironment.wait { callbackRan.withLock { $0 } })
    await TerminalSession.waitForChildrenToExit()
  }

  private func luminance(_ rgb: UInt32) -> Double {
    func channel(_ shift: UInt32) -> Double {
      let s = Double((rgb >> shift) & 0xff) / 255.0
      return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
  }
}
