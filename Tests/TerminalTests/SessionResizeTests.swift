import Foundation
import Testing
@testable import TerminalApp
@testable import TerminalEngine
import TerminalInterop
@testable import TerminalHost
@testable import TerminalUI

/// PTY resize rejection, rapid coalescing, in-band resize reports, resumable
/// reflow commit ordering, and cancellation on close.
@Suite(.serialized) @MainActor final class SessionResizeTests {
  let harness = SessionTestHarness()

  @Test func rejectedResizePreservesFIFO() async throws {
    defer { harness.closeOwned() }
    // A rejected resize must not signal the PTY, and a semantic event queued
    // behind it must still reach the child under the retained old geometry.
    let rejectedResizeDirectory = SessionTestHarness.fixtureDirectory("terminal-resize-rejection")
    let rejectedResizeReceipt = rejectedResizeDirectory.appendingPathComponent("winch.txt")
    defer { try? FileManager.default.removeItem(at: rejectedResizeDirectory) }
    let rejectedResizeScript = #"""
      STDOUT.sync = true
      trap("WINCH") { File.open(ARGV.fetch(0), "a") { |file| file.puts(`stty size`.strip) } }
      system("stty raw -echo")
      print "RESIZE_REJECT_READY"
      input = STDIN.read(1)
      print "RESIZE_REJECT_INPUT=#{input.ord} SIZE=#{`stty size`.strip}"
      """#
    let rejectedResize = harness.own(TerminalSession(launch: SessionTestHarness.rubySpec(rejectedResizeScript, [rejectedResizeReceipt.path])))
    var rejectedResizeRequested = false
    var rejectedResizeDelivered = false
    rejectedResize.onSnapshot = { snapshot in
      let text = snapshot.rows.flatMap { $0.cells }.map { $0.text }.joined()
      if !rejectedResizeRequested && text.contains("RESIZE_REJECT_READY") {
        rejectedResizeRequested = true
        rejectedResize.resize(cols: 4096, rows: 4096)
        #expect(rejectedResize.input("r"), "rejected-resize input was not admitted")
      }
      if text.contains("RESIZE_REJECT_INPUT=114 SIZE=24 80") {
        rejectedResizeDelivered = snapshot.cols == 80 && snapshot.rows.count == 24
      }
    }
    _ = await TestEnvironment.wait { rejectedResizeDelivered }
    let rejectedResizeSignals = ((try? String(contentsOf: rejectedResizeReceipt, encoding: .utf8)) ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(rejectedResizeRequested && rejectedResizeDelivered && rejectedResizeSignals.isEmpty, "rejected resize: requested=\(rejectedResizeRequested), delivered=\(rejectedResizeDelivered), winch=\(rejectedResizeSignals)")
    rejectedResize.close()
    await harness.expectOwnedReaped()
  }

  @Test func rapidResizeReturnsBeforeInput() async throws {
    defer { harness.closeOwned() }
    // A resize back to the currently committed geometry is not a no-op while
    // an earlier resize remains queued: it is the size that is wanted, and
    // the later input must observe it. The earlier size is superseded and may
    // be skipped, so the child sees either no size change or both.
    let rapidResizeDirectory = SessionTestHarness.fixtureDirectory("terminal-rapid-resize")
    let rapidResizeReceipt = rapidResizeDirectory.appendingPathComponent("winch.txt")
    defer { try? FileManager.default.removeItem(at: rapidResizeDirectory) }
    let rapidResizeScript = #"""
      STDOUT.sync = true
      trap("WINCH") { File.open(ARGV.fetch(0), "a") { |file| file.puts(`stty size`.strip) } }
      system("stty raw -echo")
      print "RAPID_RESIZE_READY"
      input = STDIN.read(1)
      print "RAPID_RESIZE_INPUT=#{input.ord} SIZE=#{`stty size`.strip}"
      sleep 0.1
      """#
    let rapidResize = harness.own(TerminalSession(launch: SessionTestHarness.rubySpec(rapidResizeScript, [rapidResizeReceipt.path])))
    var rapidResizeRequested = false
    var rapidResizeDelivered = false
    rapidResize.onSnapshot = { snapshot in
      let text = snapshot.rows.flatMap { $0.cells }.map { $0.text }.joined()
      if !rapidResizeRequested && text.contains("RAPID_RESIZE_READY") {
        rapidResizeRequested = true
        rapidResize.resize(cols: 20, rows: 24)
        rapidResize.resize(cols: 80, rows: 24)
        #expect(rapidResize.input("b"), "rapid-resize input was not admitted")
      }
      if text.contains("RAPID_RESIZE_INPUT=98 SIZE=24 80") {
        rapidResizeDelivered = snapshot.cols == 80 && snapshot.rows.count == 24
      }
    }
    _ = await TestEnvironment.wait { rapidResizeDelivered }
    let rapidResizeSignals = ((try? String(contentsOf: rapidResizeReceipt, encoding: .utf8)) ?? "")
      .split(whereSeparator: \.isNewline).map(String.init)
    #expect(rapidResizeRequested && rapidResizeDelivered && rapidResizeSignals.count <= 2, "rapid resize: requested=\(rapidResizeRequested), delivered=\(rapidResizeDelivered), winch=\(rapidResizeSignals)")
    rapidResize.close()
    await harness.expectOwnedReaped()
  }

  @Test func inBandResizeReportsFollowThePTYSize() async throws {
    defer { harness.closeOwned() }
    // A program that sets mode 2048 gets a report when it sets it and one
    // for each size the PTY takes during a drag: superseded sizes are
    // skipped for the report as for TIOCSWINSZ, and the last is the final size.
    let script = #"""
      STDOUT.sync = true
      system("stty raw -echo")
      print "\e[?2048h"
      print "IN_BAND_READY"
      buffer = +""
      reports = []
      loop do
        c = STDIN.read(1)
        break if c == "q"
        buffer << c
        if buffer =~ /\e\[48;(\d+);(\d+);\d+;\d+t\z/
          reports << "#{$1}x#{$2}"
          buffer = +""
        end
      end
      print "IN_BAND reports=#{reports.join(',')} size=#{`stty size`.strip.sub(' ', 'x')} END"
      sleep 0.1
      """#
    let session = harness.own(TerminalSession(launch: SessionTestHarness.rubySpec(script, [])))
    var requested = false
    var result: String?
    session.onSnapshot = { snapshot in
      let text = snapshot.rows.flatMap { $0.cells }.map { $0.text }.joined()
      if !requested && text.contains("IN_BAND_READY") {
        requested = true
        for columns in [60, 61, 62, 63] { session.resize(cols: columns, rows: 20) }
        #expect(session.input("q"), "input was not admitted")
      }
      if let start = text.range(of: "IN_BAND reports="), let end = text.range(of: " END", range: start.upperBound..<text.endIndex) {
        result = String(text[start.upperBound..<end.lowerBound])
      }
    }
    _ = await TestEnvironment.wait { result != nil }
    let parts = (result ?? "").split(separator: " ")
    let reports = parts.first.map { $0.split(separator: ",").map(String.init) } ?? []
    #expect(reports.first == "24x80", "the report when the mode is set: \(result ?? "none")")
    #expect(reports.last == "20x63" && parts.last == "size=20x63", "the final size: \(result ?? "none")")
    #expect((2...5).contains(reports.count), "one report per size the PTY took: \(result ?? "none")")
    session.close()
    await harness.expectOwnedReaped()
  }

  @Test func committedResizeBeforeLaterInput() async throws {
    defer { harness.closeOwned() }
    // The reflow fixture builds enough wide history to require the bridge's
    // resumable path. Input and probes remain after the resize event until its
    // one coherent commit, where the PTY gets exactly one matching WINCH.
    let committedResizeDirectory = SessionTestHarness.fixtureDirectory("terminal-resize-commit")
    let committedResizeReceipt = committedResizeDirectory.appendingPathComponent("winch.txt")
    defer { try? FileManager.default.removeItem(at: committedResizeDirectory) }
    let committedResizeScript = #"""
      STDOUT.sync = true
      trap("WINCH") { File.open(ARGV.fetch(0), "a") { |file| file.puts(`stty size`.strip) } }
      system("stty raw -echo")
      row = "r" * 140
      50_000.times { |index| print "%05d %s\r\n" % [index, row] }
      print "RESIZE_COMMIT_READY"
      input = STDIN.read(1)
      print "RESIZE_COMMIT_INPUT=#{input.ord} SIZE=#{`stty size`.strip}"
      """#
    let committedResize = harness.own(TerminalSession(launch: SessionTestHarness.rubySpec(committedResizeScript, [committedResizeReceipt.path])))
    var committedResizeRequested = false
    @MainActor final class CommittedResizeProbe {
      var delivered = false
      var ownerProbes = 0
      func schedule(on session: TerminalSession) {
        session.queue.async {
          DispatchQueue.main.async {
            guard !self.delivered else { return }
            self.ownerProbes += 1
            if self.ownerProbes < 2 { self.schedule(on: session) }
          }
        }
      }
    }
    let committedResizeState = CommittedResizeProbe()
    var committedResizeProbe = false
    var committedResizeGeometries = Set<String>()
    committedResize.onSnapshot = { snapshot in
      let text = snapshot.rows.flatMap { $0.cells }.map { $0.text }.joined()
      if !committedResizeRequested && text.contains("RESIZE_COMMIT_READY") {
        committedResizeRequested = true
        committedResize.resize(cols: 20, rows: 24)
        #expect(committedResize.input("c"), "committed-resize input was not admitted")
        committedResize.semanticProbe { _ in committedResizeProbe = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) {
          committedResizeState.schedule(on: committedResize)
        }
      }
      if committedResizeRequested { committedResizeGeometries.insert("\(snapshot.cols)x\(snapshot.rows.count)") }
      if text.contains("RESIZE_COMMIT_INPUT=99 SIZE=24 20") {
        committedResizeState.delivered = snapshot.cols == 20 && snapshot.rows.count == 24
      }
    }
    _ = await TestEnvironment.wait { committedResizeState.delivered && committedResizeProbe }
    let committedResizeSignals = ((try? String(contentsOf: committedResizeReceipt, encoding: .utf8)) ?? "")
      .split(whereSeparator: \.isNewline).map(String.init)
    #expect(committedResizeRequested && committedResizeState.delivered && committedResizeProbe && committedResizeState.ownerProbes >= 2 && committedResizeGeometries.isSubset(of: Set(["80x24", "20x24"])) && committedResizeSignals == ["24 20"], "committed resize: requested=\(committedResizeRequested), delivered=\(committedResizeState.delivered), semantic_probe=\(committedResizeProbe), owner_probes=\(committedResizeState.ownerProbes), geometries=\(committedResizeGeometries), winch=\(committedResizeSignals)")
    committedResize.close()
    await harness.expectOwnedReaped()
  }

  @Test func pendingResizeCloseCancels() async throws {
    defer { harness.closeOwned() }
    // Post A and its close marker from one owner turn. A's admission runs
    // first, then the marker posts Close. The first pump runs after that marker
    // and can only begin the transaction; its continuation is queued behind
    // Close. This proves cancellation after begin and before advance without a
    // timer, extra production API, or a workload-size assumption.
    let cancelledResizeDirectory = SessionTestHarness.fixtureDirectory("terminal-resize-cancel")
    let cancelledResizeReceipt = cancelledResizeDirectory.appendingPathComponent("winch.txt")
    defer { try? FileManager.default.removeItem(at: cancelledResizeDirectory) }
    let cancelledResizeScript = #"""
      STDOUT.sync = true
      trap("WINCH") { File.open(ARGV.fetch(0), "a") { |file| file.puts(`stty size`.strip) } }
      system("stty raw -echo")
      print "RESIZE_CANCEL_READY"
      sleep 30
      """#
    let cancelledResize = harness.own(TerminalSession(launch: SessionTestHarness.rubySpec(cancelledResizeScript, [cancelledResizeReceipt.path])))
    var cancelledResizeRequested = false
    nonisolated(unsafe) var cancelledResizeClosed = false
    var cancelledResizeReaped = false
    nonisolated(unsafe) var cancelledResizeInputRejected = false
    cancelledResize.onStatus = { status in
      if status.hasPrefix("Process exited") { cancelledResizeReaped = true }
    }
    cancelledResize.onSnapshot = { snapshot in
      let text = snapshot.rows.flatMap { $0.cells }.map { $0.text }.joined()
      guard !cancelledResizeRequested, text.contains("RESIZE_CANCEL_READY") else { return }
      cancelledResizeRequested = true
      cancelledResize.queue.async {
        cancelledResize.resize(cols: 20, rows: 24)
        cancelledResize.queue.async {
          cancelledResize.close()
          let inputRejected = !cancelledResize.input("x")
          DispatchQueue.main.async {
            cancelledResizeClosed = true
            cancelledResizeInputRejected = inputRejected
          }
        }
      }
    }
    _ = await TestEnvironment.wait { cancelledResizeReaped }
    let cancelledResizeSignals = ((try? String(contentsOf: cancelledResizeReceipt, encoding: .utf8)) ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(cancelledResizeRequested && cancelledResizeClosed && cancelledResizeReaped && cancelledResizeInputRejected && cancelledResizeSignals.isEmpty, "cancelled resize: requested=\(cancelledResizeRequested), closed=\(cancelledResizeClosed), reaped=\(cancelledResizeReaped), input_rejected=\(cancelledResizeInputRejected), winch=\(cancelledResizeSignals)")
    await harness.expectOwnedReaped()
  }
}
