import Foundation
import Metal
import os
import TerminalHost

/// What a host chooses for a terminal view.
public struct TerminalViewConfiguration: Equatable, Sendable {
  /// The font size, in points.
  public var fontSize: CGFloat
  /// An installed fixed-pitch font family, such as "Menlo" or "Monaco".
  /// `nil`, or a family not found on the system, uses bundled Obel Mono when
  /// `TerminalFonts` (or a font bundle registered with
  /// `TerminalResources.registerFontBundle(_:)`) is active, and falls back
  /// to system Menlo otherwise. When bundled fonts are registered, Symbols
  /// Nerd Font Mono fills missing icon glyphs.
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
  /// Left Option key policy; `nil` inherits `optionSendsEscape`.
  public var leftOptionSendsEscape: Bool?
  /// Right Option key policy; `nil` inherits `optionSendsEscape`.
  public var rightOptionSendsEscape: Bool?
  /// Session-level configuration (scrollback limit, colors, identity, and grapheme clustering).
  public var session: TerminalSessionConfiguration
  /// Creates a view configuration with defaults matching Helge Terminal.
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
/// Where the view finds what it loads at run time: optional fonts (`Fonts/`)
/// and shaders, compiled (`Terminal.metallib`) or as source (`Terminal.metal`).
public enum TerminalResources {
  // Unchecked Sendable: immutable `Bundle` references guarded exclusively by `storage`.
  private struct Storage: @unchecked Sendable {
    var explicitBundle: Bundle?
    var fontBundle: Bundle?
  }
  private static let storage = OSAllocatedUnfairLock(initialState: Storage())

  /// Optional bundle containing host-supplied resources such as precompiled
  /// shaders (`Terminal.metallib`) or bundled fonts (`Fonts/`). When unset,
  /// reading returns `Bundle.main`, shaders fall back to embedded source under
  /// SwiftPM, and fonts come from the bundle passed to `registerFontBundle(_:)`
  /// or fall back to system Menlo.
  public static var bundle: Bundle {
    get { explicitBundle ?? .main }
    set { storage.withLock { $0.explicitBundle = newValue } }
  }

  /// Registers a bundle containing `Fonts/` for bundled font and Nerd Font
  /// symbol lookup (for example, `TerminalFonts.bundle`).
  public static func registerFontBundle(_ bundle: Bundle) {
    storage.withLock { $0.fontBundle = bundle }
  }

  /// The explicitly configured resource bundle, if the host assigned `bundle`.
  package static var explicitBundle: Bundle? {
    storage.withLock { $0.explicitBundle }
  }

  /// The bundle registered via `registerFontBundle(_:)`, if any.
  package static var fontBundle: Bundle? {
    storage.withLock { $0.fontBundle }
  }

  /// The bundle searched for `Fonts/`: an explicitly registered font bundle
  /// takes precedence, followed by `TerminalResources.bundle` when set.
  package static var activeFontBundle: Bundle? {
    storage.withLock { $0.fontBundle ?? $0.explicitBundle }
  }

  /// Replaces stored bundles for tests covering font-free fallback behavior.
  package static func setBundlesForTesting(fontBundle: Bundle?, explicitBundle: Bundle?) {
    storage.withLock {
      $0.fontBundle = fontBundle
      $0.explicitBundle = explicitBundle
    }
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
  private struct State: Sendable {
    var atlasFallbackBudget = false
    var drawsWhenOccluded = false
    var firstFrameFile: String?
    var frameLogFile: String?
  }
  private static let state = OSAllocatedUnfairLock(initialState: State())

  /// No budget for glyphs outside the atlas, so that a smoke run exhausts it.
  package static var atlasFallbackBudget: Bool {
    get { state.withLock { $0.atlasFallbackBudget } }
    set { state.withLock { $0.atlasFallbackBudget = newValue } }
  }
  /// Draw a window that other windows cover completely, so that a smoke run
  /// launched behind them still renders its frames.
  package static var drawsWhenOccluded: Bool {
    get { state.withLock { $0.drawsWhenOccluded } }
    set { state.withLock { $0.drawsWhenOccluded = newValue } }
  }
  /// Where to write the time of the first presented frame, as "frame <ns>".
  package static var firstFrameFile: String? {
    get { state.withLock { $0.firstFrameFile } }
    set { state.withLock { $0.firstFrameFile = newValue } }
  }
  /// Where to write what every frame cost; see `FrameLog`.
  package static var frameLogFile: String? {
    get { state.withLock { $0.frameLogFile } }
    set { state.withLock { $0.frameLogFile = newValue } }
  }
}
