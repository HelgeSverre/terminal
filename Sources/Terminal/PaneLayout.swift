import Foundation

struct PaneID: Hashable, Codable {
  let rawValue: UUID
  init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
  var string: String { rawValue.uuidString }
}

indirect enum PaneLayout: Equatable, Codable {
  case pane(PaneID)
  case split(vertical: Bool, ratio: Double, first: PaneLayout, second: PaneLayout)

  private enum CodingKeys: String, CodingKey { case pane, split }
  private enum PaneKeys: String, CodingKey { case _0 }
  private enum SplitKeys: String, CodingKey { case vertical, ratio, first, second }
  init(from decoder: Decoder) throws {
    // A depth bound protects the decoder and view-construction stack from
    // malformed recursive input. Window/pane counts retain their normal
    // limits; the store separately bounds the whole file by the copy budget.
    guard decoder.codingPath.count <= 256 else {
      throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Pane tree is too deeply nested"))
    }
    let value = try decoder.container(keyedBy: CodingKeys.self)
    if value.contains(.pane) {
      let pane = try value.nestedContainer(keyedBy: PaneKeys.self, forKey: .pane)
      self = .pane(try pane.decode(PaneID.self, forKey: ._0))
    } else {
      let split = try value.nestedContainer(keyedBy: SplitKeys.self, forKey: .split)
      self = .split(vertical: try split.decode(Bool.self, forKey: .vertical),
        ratio: Self.boundedRatio(try split.decode(Double.self, forKey: .ratio)),
        first: try split.decode(PaneLayout.self, forKey: .first), second: try split.decode(PaneLayout.self, forKey: .second))
    }
  }

  var panes: [PaneID] {
    switch self {
    case .pane(let id): return [id]
    case .split(_, _, let first, let second): return first.panes + second.panes
    }
  }
  static func boundedRatio(_ ratio: Double) -> Double {
    ratio.isFinite ? min(1, max(0, ratio)) : 0.5
  }

  /// The tree after `pane` leaves its place and takes the `edge` half of
  /// `target`. The split `pane` leaves is replaced by its other child; every
  /// other ratio is kept. Nil when the two are the same pane or either is
  /// not in the tree.
  func moving(_ pane: PaneID, to edge: PaneEdge, of target: PaneID) -> PaneLayout? {
    guard pane != target, panes.contains(pane), panes.contains(target),
      let remaining = removing(pane)
    else { return nil }
    return remaining.inserting(pane, at: edge, of: target)
  }
  private func removing(_ pane: PaneID) -> PaneLayout? {
    switch self {
    case .pane(let id): return id == pane ? nil : self
    case .split(let vertical, let ratio, let first, let second):
      guard let first = first.removing(pane) else { return second }
      guard let second = second.removing(pane) else { return first }
      return .split(vertical: vertical, ratio: ratio, first: first, second: second)
    }
  }
  private func inserting(_ pane: PaneID, at edge: PaneEdge, of target: PaneID) -> PaneLayout {
    switch self {
    case .pane(let id):
      guard id == target else { return self }
      return .split(
        vertical: edge.splitsVertically,
        ratio: 0.5,
        first: edge.comesFirst ? .pane(pane) : self,
        second: edge.comesFirst ? self : .pane(pane)
      )
    case .split(let vertical, let ratio, let first, let second):
      return .split(
        vertical: vertical,
        ratio: ratio,
        first: first.inserting(pane, at: edge, of: target),
        second: second.inserting(pane, at: edge, of: target)
      )
    }
  }
}

/// The side of a pane that a moved pane takes.
enum PaneEdge: CaseIterable {
  case left, right, top, bottom

  /// Left and right place the two panes side by side, which is what
  /// `NSSplitView.isVertical` means.
  var splitsVertically: Bool { self == .left || self == .right }
  /// Whether the moved pane is the first child of the new split.
  var comesFirst: Bool { self == .left || self == .top }

  /// The edge of `rect` closest to `point`, measured as a share of the
  /// rect's width and height so that a wide pane does not favour its top
  /// and bottom. `rect` is in a flipped coordinate system: `minY` is the top.
  static func nearest(to point: CGPoint, in rect: CGRect) -> PaneEdge {
    guard rect.width > 0, rect.height > 0 else { return .right }
    let x = (point.x - rect.minX) / rect.width
    let y = (point.y - rect.minY) / rect.height
    let distances: [(PaneEdge, CGFloat)] = [(.left, x), (.right, 1 - x), (.top, y), (.bottom, 1 - y)]
    return distances.min { $0.1 < $1.1 }!.0
  }
  /// The half of a flipped `rect` on this edge.
  func half(of rect: CGRect) -> CGRect {
    switch self {
    case .left: return CGRect(x: rect.minX, y: rect.minY, width: rect.width / 2, height: rect.height)
    case .right: return CGRect(x: rect.midX, y: rect.minY, width: rect.width / 2, height: rect.height)
    case .top: return CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height / 2)
    case .bottom: return CGRect(x: rect.minX, y: rect.midY, width: rect.width, height: rect.height / 2)
    }
  }
}

struct PaneState: Equatable, Codable {
  var id: PaneID
  var directory: String
  var title: String
  var color: String?
  var resume: ResumeRecord? = nil
}

struct WindowLayout: Equatable, Codable {
  var id: UUID
  var frame: CGRect
  var root: PaneLayout
  var activePane: PaneID
  var panes: [PaneState]
  var tabGroup: UUID
  var tabIndex: Int
  var selectedTab: Bool
  var zoomed: Bool
  var fullScreen: Bool

  static func clampedFrame(_ frame: CGRect, to screens: [CGRect]) -> CGRect {
    guard frame.origin.x.isFinite, frame.origin.y.isFinite,
      frame.width.isFinite, frame.height.isFinite, frame.width > 0, frame.height > 0,
      let screen = screens.max(by: { $0.intersection(frame).area < $1.intersection(frame).area })
    else { return screens.first ?? CGRect(x: 0, y: 0, width: 1000, height: 680) }
    let size = CGSize(width: min(frame.width, screen.width), height: min(frame.height, screen.height))
    return CGRect(x: min(max(frame.minX, screen.minX), screen.maxX - size.width),
      y: min(max(frame.minY, screen.minY), screen.maxY - size.height), width: size.width, height: size.height)
  }
}

private extension CGRect { var area: CGFloat { isNull ? 0 : width * height } }

struct SessionLayout: Equatable, Codable {
  var version = 1
  var savedAt = Date()
  var appBuild: String
  var windows: [WindowLayout]
  var keyWindow: UUID?

  var isValid: Bool {
    guard version == 1, !windows.isEmpty, Set(windows.map(\.id)).count == windows.count else { return false }
    let ids = windows.flatMap { $0.root.panes }
    guard Set(ids).count == ids.count else { return false }
    return windows.allSatisfy { window in
      let leaves = window.root.panes
      return leaves.contains(window.activePane) && Set(leaves) == Set(window.panes.map(\.id))
        && leaves.count == window.panes.count
        && window.panes.allSatisfy { $0.directory.utf8.count <= 8192 && !$0.directory.contains("\0") }
    }
  }
}
