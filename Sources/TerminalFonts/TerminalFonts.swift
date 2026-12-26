import CoreText
import Foundation
import TerminalUI

private final class TerminalFontsResourceAnchor {}

/// Non-colliding entry point for the optional `TerminalFonts` pack.
///
/// Use `TerminalFontPack` when a file imports both `TerminalUI` and
/// `TerminalFonts`, because `TerminalUI` also defines a `TerminalFonts` enum.
public enum TerminalFontPack {
  /// The resource bundle carrying the optional bundled font families and
  /// Nerd Font symbols.
  public static let bundle: Bundle = {
    #if SWIFT_PACKAGE
    return .module
    #else
    return Bundle(for: TerminalFontsResourceAnchor.self)
    #endif
  }()

  /// The default font family supplied by `TerminalFonts`.
  public static let defaultFamily = "Obel Mono"

  /// The five monospace families shipped in `TerminalFonts`, default first.
  public static let bundledFamilies = ["Obel Mono", "JetBrains Mono", "Fira Code", "Hack", "IBM Plex Mono"]

  /// Registers the bundled font directory with `TerminalUI` and CoreText so
  /// views resolve `Obel Mono`, featured families, and Nerd Font symbols
  /// without requiring system installation.
  public static func register() {
    TerminalResources.registerFontBundle(bundle)
    guard let root = bundle.resourceURL?.appendingPathComponent("Fonts"),
          let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return }
    let urls = enumerator.compactMap { $0 as? URL }
      .filter { $0.pathExtension.lowercased() == "ttf" }
      .sorted { $0.path < $1.path }
    for url in urls {
      CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }
  }

  /// The fixed-pitch families installed on this Mac, sorted, excluding the
  /// families shipped in `TerminalFonts`.
  public static func installedFamilies() -> [String] {
    let bundled = Set(bundledFamilies.map { $0.lowercased() })
    return TerminalUI.TerminalFonts.installedFamilies().filter { !bundled.contains($0.lowercased()) }
  }
}

/// The resource bundle carrying the optional bundled font families and
/// Nerd Font symbols.
public let bundle: Bundle = TerminalFontPack.bundle

/// The default font family supplied by `TerminalFonts`.
public let defaultFamily = TerminalFontPack.defaultFamily

/// The five monospace families shipped in `TerminalFonts`, default first.
public let bundledFamilies = TerminalFontPack.bundledFamilies

/// Registers the bundled font directory with `TerminalUI` and CoreText so
/// views resolve `Obel Mono`, featured families, and Nerd Font symbols
/// without requiring system installation.
public func register() {
  TerminalFontPack.register()
}

/// The fixed-pitch families installed on this Mac, sorted, excluding the
/// families shipped in `TerminalFonts`.
public func installedFamilies() -> [String] {
  TerminalFontPack.installedFamilies()
}
