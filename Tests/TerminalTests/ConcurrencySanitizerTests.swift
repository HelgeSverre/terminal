import CoreText
import Foundation
import Metal
import os
import Testing
import TerminalEngine
import func TerminalFonts.register
@testable import TerminalHost
@testable import TerminalUI
#if os(macOS)
import AppKit
#endif

@Suite(.serialized) struct ConcurrencySanitizerTests {
  /// Exercises concurrent transport receive/requestResize/end and session close
  /// from multiple background tasks while stream taps and main-actor callbacks
  /// are attached and actively invoked.
  @Test func concurrentTransportIngressCallbacksAndSessionClose() async throws {
    for iteration in 0..<4 {
      let line = RecordingTransport()
      let session = TerminalSession(transport: line)
      let outputBytes = OSAllocatedUnfairLock(initialState: 0)
      let inputBytes = OSAllocatedUnfairLock(initialState: 0)
      let mainCounters = OSAllocatedUnfairLock(initialState: (commands: 0, osc: 0, resizes: 0, requests: 0))

      await MainActor.run {
        session.setObservedOSCCodes([9999])
        session.onOutput = { data, _ in
          outputBytes.withLock { $0 += data.count }
        }
        session.onInput = { data, _ in
          inputBytes.withLock { $0 += data.count }
        }
        session.onCommandEvent = { _ in
          mainCounters.withLock { $0.commands += 1 }
        }
        session.onOSCEvent = { _ in
          mainCounters.withLock { $0.osc += 1 }
        }
        session.onResize = { _, _ in
          mainCounters.withLock { $0.resizes += 1 }
        }
        session.onTransportResizeRequest = { _, _ in
          mainCounters.withLock { $0.requests += 1 }
        }
      }

      try #require(await TestEnvironment.wait { line.connection != nil })
      let connection = try #require(line.connection)

      await withTaskGroup(of: Void.self) { group in
        // Multiple producers streaming output containing OSC 133 and custom OSC 9999.
        for producer in 0..<4 {
          group.addTask {
            for chunk in 0..<25 {
              let payload = "\u{1b}]133;A\u{07}p\(producer)-\(chunk)\u{1b}]9999;tag-\(producer)-\(chunk)\u{07}\r\n"
              connection.receive(Data(payload.utf8))
              _ = connection.bufferedByteCount
              if chunk.isMultiple(of: 5) {
                connection.requestResize(columns: 80 + ((producer + chunk) % 40), rows: 24 + (chunk % 12))
              }
            }
          }
        }

        // Concurrent input + resize + callback churn from background tasks.
        group.addTask {
          for step in 0..<20 {
            _ = session.send(text: "in\(step)")
            session.resize(columns: 70 + (step % 30), rows: 20 + (step % 15))
            if step.isMultiple(of: 4) {
              session.onOutput = { data, _ in
                outputBytes.withLock { $0 += data.count }
              }
              session.onInput = { data, _ in
                inputBytes.withLock { $0 += data.count }
              }
            }
          }
        }

        // Race connection.end() and session.close() from separate tasks.
        group.addTask {
          try? await Task.sleep(for: .milliseconds(iteration % 2 == 0 ? 5 : 10))
          connection.end()
        }
        group.addTask {
          try? await Task.sleep(for: .milliseconds(iteration % 2 == 0 ? 10 : 5))
          session.close()
        }
      }

      // Ensure final teardown is idempotent and any queued main-actor turns drain.
      session.close()
      try await Task.sleep(for: .milliseconds(20))
      #expect(outputBytes.withLock { $0 } >= 0)
      #expect(inputBytes.withLock { $0 } >= 0)
    }
  }

  /// Exercises concurrent resize, reset, configure, send(text:), and
  /// commandHistory calls against a single live session from multiple tasks.
  @Test func concurrentSessionControlOperationsAndCommandHistory() async throws {
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    defer { session.close() }

    try #require(await TestEnvironment.wait { line.connection != nil })
    let connection = try #require(line.connection)

    let historyCompletions = OSAllocatedUnfairLock(initialState: 0)

    await withTaskGroup(of: Void.self) { group in
      group.addTask {
        for index in 0..<40 {
          let marker = "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}cmd\(index)\u{1b}]133;C\u{07}\r\n\u{1b}]133;D;0\u{07}"
          connection.receive(Data(marker.utf8))
        }
      }

      group.addTask {
        for index in 0..<30 {
          session.resize(columns: 60 + (index % 50), rows: 18 + (index % 20))
        }
      }

      group.addTask {
        for index in 0..<15 {
          var config = TerminalSessionConfiguration(
            historyRows: 1000 + index * 100,
            followTailOnInput: index.isMultiple(of: 2),
            colors: index.isMultiple(of: 2) ? .standard : .light)
          config.graphemeClustering = index.isMultiple(of: 2)
          session.configure(config)
          if index.isMultiple(of: 5) {
            session.reset()
          }
        }
      }

      group.addTask {
        for index in 0..<30 {
          _ = session.send(text: "echo \(index)\r")
          _ = session.send(.enter)
        }
      }

      group.addTask {
        for _ in 0..<25 {
          await withCheckedContinuation { continuation in
            session.commandHistory { _ in
              historyCompletions.withLock { $0 += 1 }
              continuation.resume()
            }
          }
        }
      }
    }

    #expect(historyCompletions.withLock { $0 } == 25)
  }

  /// Exercises concurrent output streaming, `onRecoveryActivity` /
  /// `recoveryCheckpoint` / `recoveryHistory` operations, and `@MainActor`
  /// callback assignment churn against a live session.
  @Test func concurrentRecoveryActivityCheckpointsHistoryAndMainActorCallbackChurn() async throws {
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    defer { session.close() }

    let counts = OSAllocatedUnfairLock(initialState: (
      activity: 0, metadata: 0, ready: 0, snapshots: 0, checkpoints: 0, histories: 0, nonEmptyCaptures: 0
    ))

    await MainActor.run {
      session.setObservedOSCCodes([9999])
      session.onRecoveryActivity = {
        counts.withLock { $0.activity += 1 }
      }
      session.onRecoveryMetadata = {
        counts.withLock { $0.metadata += 1 }
      }
      session.onRecoveryReady = {
        counts.withLock { $0.ready += 1 }
      }
      session.onSnapshot = { _ in
        counts.withLock { $0.snapshots += 1 }
      }
    }

    try #require(await TestEnvironment.wait { line.connection != nil })
    let connection = try #require(line.connection)

    // Guarantee initial dirty transition and checkpoint capture before concurrent churn.
    connection.receive(Data("\u{1b}]7;file://localhost/tmp/recovery-0\u{07}seed line\r\n".utf8))
    try #require(await TestEnvironment.wait { counts.withLock { $0.activity > 0 && $0.ready > 0 } })

    let seedCheckpoint: String? = await withCheckedContinuation { continuation in
      session.recoveryCheckpoint(force: true) { text, _, _ in
        continuation.resume(returning: text)
      }
    }
    #expect(seedCheckpoint?.contains("seed line") == true)

    await withTaskGroup(of: Void.self) { group in
      // Background output producers triggering recoveryDidChange via both `.output` and `.clearDisplay`.
      for producer in 0..<2 {
        group.addTask {
          for step in 0..<40 {
            let payload = "\u{1b}]7;file://localhost/tmp/recovery-\(producer)-\(step)\u{07}"
              + "\u{1b}]133;A\u{07}rec-\(producer)-\(step)\u{1b}]9999;meta-\(step)\u{07}\u{07}\r\n"
            connection.receive(Data(payload.utf8))
            if step == 20 && producer == 0 {
              session.clearDisplay()
            }
          }
        }
      }

      // Churn `@MainActor`-isolated callback properties (including toggling `onRecoveryActivity` nil/non-nil).
      group.addTask {
        for step in 0..<50 {
          await MainActor.run {
            if step.isMultiple(of: 2) {
              session.onRecoveryActivity = {
                counts.withLock { $0.activity += 1 }
              }
              session.onRecoveryMetadata = {
                counts.withLock { $0.metadata += 1 }
              }
              session.onRecoveryReady = {
                counts.withLock { $0.ready += 1 }
              }
              session.onSnapshot = { _ in
                counts.withLock { $0.snapshots += 1 }
              }
              session.onStatus = { _ in }
              session.onWorkingDirectory = { _ in }
              session.onBell = {}
              session.onCommandEvent = { _ in }
              session.onOSCEvent = { _ in }
              session.onResize = { _, _ in }
              session.onDownload = { $0.dismiss() }
              session.onEnd = { _ in }
            } else {
              session.onRecoveryActivity = nil
              session.onRecoveryMetadata = nil
              session.onBell = nil
              session.onCommandEvent = nil
              session.onOSCEvent = nil
            }
          }
          if step.isMultiple(of: 5) {
            session.resize(columns: 70 + (step % 30), rows: 20 + (step % 10))
          }
        }
      }

      // Concurrent `recoveryCheckpoint` calls (forced and unforced) interleaved with output.
      group.addTask {
        for step in 0..<20 {
          await withCheckedContinuation { continuation in
            session.recoveryCheckpoint(force: step.isMultiple(of: 2)) { text, _, _ in
              counts.withLock {
                $0.checkpoints += 1
                if let text, !text.isEmpty { $0.nonEmptyCaptures += 1 }
              }
              continuation.resume()
            }
          }
        }
      }

      // Concurrent `recoveryHistory` reads interleaved with checkpoints and output.
      group.addTask {
        for _ in 0..<20 {
          await withCheckedContinuation { continuation in
            session.recoveryHistory(maximumBytes: 65_536) { text in
              counts.withLock {
                $0.histories += 1
                if let text, !text.isEmpty { $0.nonEmptyCaptures += 1 }
              }
              continuation.resume()
            }
          }
        }
      }
    }

    // Race final recovery reads against transport end and session close.
    await withTaskGroup(of: Void.self) { group in
      group.addTask {
        await withCheckedContinuation { continuation in
          session.recoveryCheckpoint(force: true) { _, _, _ in
            continuation.resume()
          }
        }
      }
      group.addTask {
        await withCheckedContinuation { continuation in
          session.recoveryHistory(maximumBytes: 65_536) { _ in
            continuation.resume()
          }
        }
      }
      group.addTask {
        connection.end()
        session.close()
      }
    }

    let totals = counts.withLock { $0 }
    #expect(totals.activity > 0)
    #expect(totals.checkpoints == 20)
    #expect(totals.histories == 20)
    #expect(totals.nonEmptyCaptures > 0)
  }

  /// Exercises concurrent `TerminalResources` bundle reads/writes alongside
  /// `TerminalFont.core(...)` lookups across multiple background threads.
  @Test func concurrentResourceBundleReadsAndFontLookups() async {
    let previousFont = TerminalResources.fontBundle
    let previousExplicit = TerminalResources.explicitBundle
    defer {
      TerminalResources.setBundlesForTesting(fontBundle: previousFont, explicitBundle: previousExplicit)
    }

    register()
    let registeredFontBundle = TerminalResources.fontBundle

    let families: [String?] = [nil, "Obel Mono", "JetBrains Mono", "Fira Code", "Hack", "Menlo", "NonexistentFontFamily"]

    await withTaskGroup(of: Int.self) { group in
      for worker in 0..<6 {
        group.addTask {
          var resolvedCount = 0
          for step in 0..<40 {
            _ = TerminalResources.bundle
            _ = TerminalResources.fontBundle
            _ = TerminalResources.activeFontBundle
            if worker == 0, step.isMultiple(of: 10), let registeredFontBundle {
              TerminalResources.registerFontBundle(registeredFontBundle)
            }
            let family = families[(worker + step) % families.count]
            let font = TerminalFont.core(
              size: CGFloat(11 + (step % 8)),
              bold: step.isMultiple(of: 2),
              italic: step.isMultiple(of: 3),
              family: family)
            let name = CTFontCopyFamilyName(font) as String
            if !name.isEmpty { resolvedCount += 1 }
          }
          return resolvedCount
        }
      }

      var totalResolved = 0
      for await count in group {
        totalResolved += count
      }
      #expect(totalResolved == 6 * 40)
    }
  }
}

#if os(macOS)
/// Shared-heap Metal concurrency check, deferred to the paravirtual GPU probe
/// gate alongside the other offscreen Metal suites.
@Suite(.serialized) struct ConcurrencySnapshotMetalTests {
  /// Exercises offscreen `TerminalCanvasView.takeSnapshotImage()` concurrently
  /// while a transport streams output, resizes the session, and finally
  /// detaches the view.
  @Test @MainActor func offscreenSnapshotsWhileStreamingAndResizing() async throws {
    _ = NSApplication.shared
    try #require(MTLCreateSystemDefaultDevice() != nil, "requires a Metal device")

    let rendering = try TerminalRendering()
    let line = RecordingTransport()
    let session = TerminalSession(transport: line)
    let view = TerminalCanvasView(
      frame: NSRect(x: 0, y: 0, width: 360, height: 180),
      session: session,
      rendering: rendering,
      clipboard: nil)
    defer {
      view.detach()
      session.close()
    }

    try #require(await TestEnvironment.wait { line.connection != nil })
    let connection = try #require(line.connection)
    connection.receive(Data("Initial snapshot content\r\n".utf8))
    try #require(await TestEnvironment.wait { view.visibleText.contains("Initial snapshot content") })

    let streamingTask = Task.detached {
      for step in 0..<60 {
        let lineText = "\u{1b}[38;5;\((step % 200) + 16)mLine \(step) streaming output\u{1b}[0m\r\n"
        connection.receive(Data(lineText.utf8))
        if step.isMultiple(of: 12) {
          session.resize(columns: 40 + (step % 40), rows: 10 + (step % 15))
        }
        try? await Task.sleep(for: .milliseconds(2))
      }
    }

    var capturedImages = 0
    for _ in 0..<8 {
      if let image = await view.takeSnapshotImage() {
        #expect(image.width > 0)
        #expect(image.height > 0)
        capturedImages += 1
      }
    }

    await streamingTask.value
    #expect(capturedImages > 0)

    // Race detach against a final burst of output to exercise onSnapshotImmediate synchronization.
    let burstTask = Task.detached {
      for step in 0..<20 {
        connection.receive(Data("burst \(step)\r\n".utf8))
      }
    }
    view.detach()
    await burstTask.value
  }
}
#endif
