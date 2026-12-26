import CoreGraphics
import Foundation
import TerminalEngine

/// Bridges tail-following snapshot publications from the session owner queue
/// directly to `TerminalRendering`, avoiding a main-thread run-loop hop when
/// view geometry and styling have not changed.
/// Unchecked Sendable: mutable `dispatch`, `template`, `lastSubmission`, and
/// `nextVersion` are guarded exclusively by `lock`.
package final class FastRenderBridge: @unchecked Sendable {
  package struct GeometryStyle: Equatable {
    package let width: Int
    package let height: Int
    package let inset: Int
    package let cellWidth: Int
    package let cellHeight: Int
    package let fontSize: CGFloat
    package let focused: Bool
    package let colors: TerminalColorScheme
    package let fontFamily: String?
    package let ligatures: Bool
    package let backingScale: Int
    package let cursorStyle: Int?

    package init(
      width: Int, height: Int, inset: Int, cellWidth: Int, cellHeight: Int,
      fontSize: CGFloat, focused: Bool, colors: TerminalColorScheme,
      fontFamily: String?, ligatures: Bool, backingScale: Int, cursorStyle: Int?
    ) {
      self.width = width
      self.height = height
      self.inset = inset
      self.cellWidth = cellWidth
      self.cellHeight = cellHeight
      self.fontSize = fontSize
      self.focused = focused
      self.colors = colors
      self.fontFamily = fontFamily
      self.ligatures = ligatures
      self.backingScale = backingScale
      self.cursorStyle = cursorStyle
    }
  }

  private struct Template {
    let style: GeometryStyle
    var cursorVisible: Bool
    var textVisible: Bool
    var geometryEpoch: UInt64
    var alternate: Bool
    var viewportClampRevision: UInt64
    var selectionRevision: UInt64
    var cursorRow: Int
    var cursorCol: Int
    let version: UInt64
  }

  private struct Submission {
    let revision: UInt64
    let templateVersion: UInt64
    let cursorVisible: Bool
    let textVisible: Bool
    let cursorShape: Int
  }

  private let lock = NSLock()
  private var dispatch: ((RenderRequest) -> Void)?
  private var template: Template?
  private var lastSubmission: Submission?
  private var nextVersion: UInt64 = 1

  package init() {}

  func attach(rendering: TerminalRendering, surface: TerminalRendering.SurfaceLease) {
    attach { [weak rendering] request in
      rendering?.request(surface, latest: request)
    }
  }

  package func attach(dispatch: @escaping (RenderRequest) -> Void) {
    lock.lock()
    self.dispatch = dispatch
    lock.unlock()
  }

  package func detach() {
    lock.lock()
    dispatch = nil
    template = nil
    lastSubmission = nil
    lock.unlock()
  }

  package func clearTemplate() {
    lock.lock()
    template = nil
    lastSubmission = nil
    lock.unlock()
  }

  /// Updates the cached main-thread template and returns `false` when the
  /// snapshot was already submitted with matching geometry, style, and blink
  /// state on the fast path.
  package func updateAndShouldSubmit(
    style: GeometryStyle, snapshot: TerminalSnapshot, cursorVisible: Bool, textVisible: Bool, cursorShape: Int
  ) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    let sameStyle = template?.style == style
    let version: UInt64
    if sameStyle, let existing = template {
      version = existing.version
    } else {
      version = nextVersion
      nextVersion &+= 1
    }
    let alreadySubmitted = sameStyle
      && lastSubmission?.revision == snapshot.revision
      && lastSubmission?.templateVersion == version
      && lastSubmission?.cursorVisible == cursorVisible
      && lastSubmission?.textVisible == textVisible
      && lastSubmission?.cursorShape == cursorShape
    template = Template(
      style: style, cursorVisible: cursorVisible, textVisible: textVisible,
      geometryEpoch: snapshot.geometry_epoch, alternate: snapshot.alternate,
      viewportClampRevision: snapshot.viewport_clamp_revision,
      selectionRevision: snapshot.selection.revision,
      cursorRow: snapshot.cursor.row, cursorCol: snapshot.cursor.col,
      version: version)
    lastSubmission = nil
    return !alreadySubmitted
  }

  /// Attempts to submit `snapshot` directly from the session owner queue.
  /// Returns `true` if a `RenderRequest` was dispatched.
  @discardableResult
  package func submitImmediate(_ snapshot: TerminalSnapshot) -> Bool {
    lock.lock()
    guard let dispatch, let template,
      snapshot.following_tail, snapshot.presentationOverscan == nil,
      snapshot.geometry_epoch == template.geometryEpoch,
      snapshot.alternate == template.alternate,
      snapshot.viewport_clamp_revision == template.viewportClampRevision,
      snapshot.selection.revision == template.selectionRevision
    else {
      lock.unlock()
      return false
    }
    let style = template.style
    let shape = style.cursorStyle ?? snapshot.cursor.shape
    let cursorMoved = snapshot.cursor.row != template.cursorRow || snapshot.cursor.col != template.cursorCol
    let cursorVisible = cursorMoved ? (snapshot.cursor.visible && style.focused) : template.cursorVisible
    let textVisible = template.textVisible
    lastSubmission = Submission(
      revision: snapshot.revision, templateVersion: template.version,
      cursorVisible: cursorVisible, textVisible: textVisible, cursorShape: shape)
    lock.unlock()
    dispatch(
      RenderRequest(
        snapshot: snapshot, width: style.width, height: style.height,
        inset: style.inset, cellWidth: style.cellWidth, cellHeight: style.cellHeight,
        fontSize: style.fontSize, focused: style.focused, linkUnderline: [],
        colors: style.colors, fontFamily: style.fontFamily, ligatures: style.ligatures,
        backingScale: style.backingScale, cursorVisible: cursorVisible,
        textVisible: textVisible, cursorShape: shape,
        scrollOffsetPixels: 0, viewportRows: snapshot.rows.count,
        viewportOverscanPixels: 0, preedit: nil))
    return true
  }
}
