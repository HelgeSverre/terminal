import Foundation
import Metal
import TerminalHost

/// What a host chooses for a terminal view.
public struct TerminalViewConfiguration: Equatable, Sendable {
  /// The font size, in points.
  public var fontSize: CGFloat
  /// An installed fixed-pitch font family, such as "Menlo" or "Monaco".
  /// Nil, or a family the Mac does not have, gives the bundled Obel Mono.
  /// Icons the family lacks still come from the bundled symbols font.
  public var fontFamily: String?
  /// Whether runs of punctuation are drawn joined when the font has
  /// ligatures for them: `->`, `!=`, `===`. Off unless set. Of the bundled
  /// families, JetBrains Mono and Fira Code have them; choose a `fontFamily`
  /// that supports them.
  public var ligatures: Bool
  /// Nil follows the application's DECSCUSR request; 1–6 choose blinking or
  /// steady block, underline or bar, in DECSCUSR order.
  public var cursorStyle: UInt8?
  /// The space between the view's edge and the text, in points.
  public var contentInset: CGFloat
  /// Whether Option sends Escape before the key instead of composing a character.
  public var optionSendsEscape: Bool
  /// Per-side Option policy. Nil inherits `optionSendsEscape`. If both sides
  /// are held, either side configured to send Escape enables that behavior.
  public var leftOptionSendsEscape: Bool?
  public var rightOptionSendsEscape: Bool?
  public var session: TerminalSessionConfiguration
  public init(fontSize: CGFloat = 14, fontFamily: String? = nil,
              ligatures: Bool = false, cursorStyle: UInt8? = nil, contentInset: CGFloat = 8,
              optionSendsEscape: Bool = false,
              leftOptionSendsEscape: Bool? = nil, rightOptionSendsEscape: Bool? = nil,
              session: TerminalSessionConfiguration = TerminalSessionConfiguration()) {
    self.fontSize = fontSize
    self.fontFamily = fontFamily
    self.ligatures = ligatures
    self.cursorStyle = cursorStyle
    self.contentInset = contentInset
    self.optionSendsEscape = optionSendsEscape
    self.leftOptionSendsEscape = leftOptionSendsEscape
    self.rightOptionSendsEscape = rightOptionSendsEscape
    self.session = session
  }
}

/// Where the view finds what it loads at run time: the fonts (`Fonts/`) and
/// the shaders, compiled (`Terminal.metallib`) or as source (`Terminal.metal`).
private final class TerminalResourceAnchor {}
public enum TerminalResources {
  /// SwiftPM owns the default resource bundle. A manually linked application
  /// uses the bundle containing this module's anchor. The app may set its
  /// explicit bundle before the first font, view or renderer is created.
  public static var bundle: Bundle {
    get { chosenBundle ?? packageBundle }
    set { chosenBundle = newValue }
  }
  nonisolated(unsafe) private static var chosenBundle: Bundle?
  // Read only when no bundle was chosen: `.module` traps in an app that
  // carries the resources itself instead of the package's bundle.
  private static let packageBundle: Bundle = {
    #if SWIFT_PACKAGE
    return .module
    #else
    return Bundle(for: TerminalResourceAnchor.self)
    #endif
  }()

  /// The shaders: the compiled library when the bundle has one, otherwise
  /// the source, compiled now.
  static func shaders(for device: MTLDevice) throws -> MTLLibrary? {
    if let compiled = bundle.url(forResource: "Terminal", withExtension: "metallib") {
      return try device.makeLibrary(URL: compiled)
    }
    // Xcode compiles the package's shader source into the bundle's default
    // library instead of copying it.
    if bundle.url(forResource: "default", withExtension: "metallib") != nil {
      return try device.makeDefaultLibrary(bundle: bundle)
    }
    guard let source = bundle.url(forResource: "Terminal", withExtension: "metal") else { return nil }
    return try device.makeLibrary(source: String(contentsOf: source, encoding: .utf8), options: nil)
  }
}

/// Measurement switches the app turns on from its command line. The view and
/// the renderer never read the host's arguments themselves. Set before the
/// renderer is created.
package enum RenderingDiagnostics {
  /// No budget for glyphs outside the atlas, so that a smoke run exhausts it.
  nonisolated(unsafe) package static var atlasFallbackBudget = false
  /// Draw a window that other windows cover completely, so that a smoke run
  /// launched behind them still renders its frames.
  nonisolated(unsafe) package static var drawsWhenOccluded = false
  /// Where to write the time of the first presented frame, as "frame <ns>".
  nonisolated(unsafe) package static var firstFrameFile: String?
  /// Where to write what every frame cost; see `FrameLog`.
  nonisolated(unsafe) package static var frameLogFile: String?
}
