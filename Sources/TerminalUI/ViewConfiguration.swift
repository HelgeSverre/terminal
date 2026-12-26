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

/// Where the view finds what it loads at run time: optional fonts (`Fonts/`)
/// and shaders, compiled (`Terminal.metallib`) or as source (`Terminal.metal`).
private final class TerminalResourceAnchor {}
public enum TerminalResources {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var explicitBundleStorage: Bundle?
  nonisolated(unsafe) private static var fontBundleStorage: Bundle?

  /// Optional bundle containing host-supplied resources such as precompiled
  /// shaders (`Terminal.metallib`) or bundled fonts (`Fonts/`). When unset,
  /// reading returns `Bundle.main`, shaders fall back to embedded source under
  /// SwiftPM, and fonts come from the bundle passed to `registerFontBundle(_:)`
  /// or fall back to system Menlo.
  public static var bundle: Bundle {
    get { explicitBundle ?? .main }
    set {
      lock.lock()
      explicitBundleStorage = newValue
      lock.unlock()
    }
  }

  /// Registers a bundle containing `Fonts/` for bundled font and Nerd Font
  /// symbol lookup (for example, `TerminalFonts.bundle`).
  public static func registerFontBundle(_ bundle: Bundle) {
    lock.lock()
    fontBundleStorage = bundle
    lock.unlock()
  }

  /// The explicitly configured resource bundle, if the host assigned `bundle`.
  package static var explicitBundle: Bundle? {
    lock.lock()
    defer { lock.unlock() }
    return explicitBundleStorage
  }

  /// The bundle registered via `registerFontBundle(_:)`, if any.
  package static var fontBundle: Bundle? {
    lock.lock()
    defer { lock.unlock() }
    return fontBundleStorage
  }

  /// The bundle searched for `Fonts/`: an explicitly registered font bundle
  /// takes precedence, followed by `TerminalResources.bundle` when set.
  package static var activeFontBundle: Bundle? {
    lock.lock()
    defer { lock.unlock() }
    return fontBundleStorage ?? explicitBundleStorage
  }

  /// Replaces stored bundles for tests covering font-free fallback behavior.
  package static func setBundlesForTesting(fontBundle: Bundle?, explicitBundle: Bundle?) {
    lock.lock()
    fontBundleStorage = fontBundle
    explicitBundleStorage = explicitBundle
    lock.unlock()
  }

  /// The shaders: the compiled library when the host bundle has one, otherwise
  /// the source from that bundle or the embedded shader source under SwiftPM.
  static func shaders(for device: MTLDevice) throws -> MTLLibrary? {
    #if SWIFT_PACKAGE
    let hostBundle = explicitBundle
    #else
    let hostBundle: Bundle? = explicitBundle ?? Bundle(for: TerminalResourceAnchor.self)
    #endif
    if let hostBundle {
      if let compiled = hostBundle.url(forResource: "Terminal", withExtension: "metallib") {
        return try device.makeLibrary(URL: compiled)
      }
      // Xcode compiles a package's shader source into the bundle's default
      // library instead of copying it.
      if hostBundle.url(forResource: "default", withExtension: "metallib") != nil {
        return try device.makeDefaultLibrary(bundle: hostBundle)
      }
      if let source = hostBundle.url(forResource: "Terminal", withExtension: "metal") {
        return try device.makeLibrary(source: String(contentsOf: source, encoding: .utf8), options: nil)
      }
    }
    #if SWIFT_PACKAGE
    let source = String(decoding: PackageResources.Terminal_metal, as: UTF8.self)
    return try device.makeLibrary(source: source, options: nil)
    #else
    return nil
    #endif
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
