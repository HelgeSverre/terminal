import Foundation
import Testing
@testable import dev

@Suite struct RenderStressTests {
  @Test("render stress: a seed gives one stream, and another seed another") func streamsRepeat() {
    for kind in RenderStressStream.Kind.allCases {
      var first = RenderStressStream(seed: 7), again = RenderStressStream(seed: 7), other = RenderStressStream(seed: 8)
      let pieces = first.pieces(kind, count: 60)
      #expect(pieces == again.pieces(kind, count: 60), "\(kind)")
      #expect(pieces != other.pieces(kind, count: 60), "\(kind)")
    }
  }

  @Test("render stress: each workload holds what it names, in whole pieces") func workloadsHoldWhatTheyName() {
    let scaled = "\u{1b}]66;", images = ["\u{1b}_Gf=100", "\u{1b}_Gf=32", "\u{1b}]1337;File=", "\u{1b}Pq"]
    for kind in RenderStressStream.Kind.allCases {
      var stream = RenderStressStream(seed: 1)
      let pieces = stream.pieces(kind, count: 300)
      let text = pieces.joined()
      #expect(text.contains(scaled) == (kind != .text), "\(kind)")
      if kind == .partial {
        for key in [":x=", ":y=", ":c=", ":r="] {
          #expect(text.contains(key), "partial workload must include \(key)")
        }
      }
      for image in images { #expect(text.contains(image) == (kind == .images), "\(kind) \(image.debugDescription)") }
      // The player splits the file at this byte.
      #expect(!text.utf8.contains(0x1E))
      for piece in pieces {
        let opened = piece.components(separatedBy: "\u{1b}]66;").count + piece.components(separatedBy: "\u{1b}_G").count
          + piece.components(separatedBy: "\u{1b}Pq").count - 3
        #expect(piece.components(separatedBy: "\u{1b}\\").count - 1 == opened)
      }
    }
  }

  // Warmup of 1 s and 2 s counted, from the first line at 10 s.
  private let log = """
    W 0 10.0 10.5 0
    D 0 10.5 9.0 5 0 100 0
    W 0 11.5 11.502 0
    D 0 11.503 1.5 8 1 200 3
    G 0 11.504 0.25
    P 0 11.503 11.5 11.52
    P 1 11.600 11.5 0
    X 1 11.7 20 10 10 5
    P 0 13.500 13.4 13.6
    D 0 12.0
    """

  @Test("render stress: the report counts frames after the warmup, per pane") func reportCountsFrames() throws {
    let report = FrameReport(log: log, warmup: 1, seconds: 2)
    #expect(report.surfaces.map(\.number) == [0, 1])
    let first = try #require(report.surfaces.first), second = try #require(report.surfaces.last)
    #expect(first.framesPerSecond == 0.5)
    #expect(abs(first.latency[0] - 20) < 0.001)
    #expect(first.preparation == [1.5] && first.gpu == [0.25])
    #expect(first.loadingGlyphs == 3 && first.outlinedGlyphs == 1 && first.images == 3)
    #expect(second.notDisplayed == 1 && second.wrongSizeDrops == 1)
    #expect(abs(report.blockedPercent - 0.1) < 0.001)
  }

  @Test("render stress: a run macOS did not display is void") func hiddenRunIsVoid() throws {
    #expect(throws: Failure.self) { try FrameReport(log: log, warmup: 1, seconds: 2).requireDisplayed() }
    #expect(throws: Failure.self) { try FrameReport(log: "", warmup: 1, seconds: 2).requireDisplayed() }
    try FrameReport(log: "P 0 1.0 1.0 1.02", warmup: 0, seconds: 2).requireDisplayed()
  }
}
