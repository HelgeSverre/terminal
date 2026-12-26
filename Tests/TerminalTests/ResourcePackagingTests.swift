import AppKit
import CoreText
import Foundation
import Metal
import Testing
import TerminalFonts
import let TerminalFonts.bundle
import let TerminalFonts.bundledFamilies
import func TerminalFonts.register
@testable import TerminalHost
@testable import TerminalUI

@Suite(.serialized) @MainActor struct ResourcePackagingTests {
  private func family(_ font: CTFont) -> String { CTFontCopyFamilyName(font) as String }

  @Test func shaderLoadsFromEmbeddedCodeWithoutExplicitBundle() throws {
    let device = try #require(MTLCreateSystemDefaultDevice(), "requires a Metal device")
    let previousFont = TerminalResources.fontBundle
    let previousExplicit = TerminalResources.explicitBundle
    defer {
      TerminalResources.setBundlesForTesting(fontBundle: previousFont, explicitBundle: previousExplicit)
    }

    TerminalResources.setBundlesForTesting(fontBundle: nil, explicitBundle: nil)
    let compiled = try TerminalResources.shaders(for: device)
    let library = try #require(compiled)
    #expect(library.makeFunction(name: "terminal_vertex") != nil)
    #expect(library.makeFunction(name: "terminal_fragment") != nil)
    #expect(library.makeFunction(name: "terminal_solid_fragment") != nil)
    #expect(library.makeFunction(name: "terminal_image_fragment") != nil)

    // An explicit bundle that lacks shaders still falls back to embedded source.
    let emptyRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("empty-resource-bundle-\(UUID().uuidString).bundle")
    try FileManager.default.createDirectory(at: emptyRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: emptyRoot) }
    let emptyBundle = try #require(Bundle(url: emptyRoot))
    TerminalResources.setBundlesForTesting(fontBundle: nil, explicitBundle: emptyBundle)
    let fallbackCompiled = try TerminalResources.shaders(for: device)
    let fallbackLibrary = try #require(fallbackCompiled)
    #expect(fallbackLibrary.makeFunction(name: "terminal_vertex") != nil)
  }

  @Test func shellIntegrationMaterializesAllNineEmbeddedScripts() throws {
    let root = try #require(TerminalShellIntegration.directory)
    let sourceRoot = TestEnvironment.repository
      .appendingPathComponent("Sources/TerminalHost/Resources/ShellIntegration")
    let expectedFiles = [
      "zsh/.zshenv",
      "zsh/.zprofile",
      "zsh/.zshrc",
      "zsh/hooks.zsh",
      "zsh/restore.zsh",
      "zsh/save.zsh",
      "bash/rc.bash",
      "bash/hooks.bash",
      "fish/hooks.fish",
    ]
    let rootPermissions = try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int
    #expect(rootPermissions == 0o700)
    for relative in expectedFiles {
      let materialized = root.appendingPathComponent(relative)
      let source = sourceRoot.appendingPathComponent(relative)
      #expect(FileManager.default.isReadableFile(atPath: materialized.path), "\(relative)")
      #expect(try Data(contentsOf: materialized) == Data(contentsOf: source), "\(relative)")
      let permissions = try FileManager.default.attributesOfItem(atPath: materialized.path)[.posixPermissions] as? Int
      #expect(permissions == 0o644, "\(relative)")
    }
    // Calling directory again returns the same deterministic path.
    #expect(TerminalShellIntegration.directory == root)
  }

  @Test func fontsFallBackToMenloWithTraitsUntilRegistered() {
    let previousFont = TerminalResources.fontBundle
    let previousExplicit = TerminalResources.explicitBundle
    defer {
      TerminalResources.setBundlesForTesting(fontBundle: previousFont, explicitBundle: previousExplicit)
    }

    TerminalResources.setBundlesForTesting(fontBundle: nil, explicitBundle: nil)
    #expect(TerminalUI.TerminalFonts.defaultFamily == "Menlo")
    #expect(TerminalUI.TerminalFonts.bundledFamilies.isEmpty)

    let regular = TerminalFont.core(size: 14)
    #expect(family(regular) == "Menlo")
    let bold = TerminalFont.core(size: 14, bold: true)
    #expect(family(bold) == "Menlo")
    #expect(CTFontGetSymbolicTraits(bold).contains(.traitBold))
    let italic = TerminalFont.core(size: 14, italic: true)
    #expect(family(italic) == "Menlo")
    #expect(CTFontGetSymbolicTraits(italic).contains(.traitItalic))
    let boldItalic = TerminalFont.core(size: 14, bold: true, italic: true)
    #expect(family(boldItalic) == "Menlo")
    #expect(CTFontGetSymbolicTraits(boldItalic).contains([.traitBold, .traitItalic]))
    #expect(family(TerminalFont.core(size: 14, family: "Obel Mono")) == "Menlo")

    // Registering TerminalFonts after initial fallback lookup activates bundled fonts.
    register()
    #expect(TerminalUI.TerminalFonts.defaultFamily == "Obel Mono")
    #expect(TerminalUI.TerminalFonts.bundledFamilies == [
      "Obel Mono", "JetBrains Mono", "Fira Code", "Hack", "IBM Plex Mono",
    ])
    #expect(family(TerminalFont.core(size: 14)) == "Obel Mono")
    #expect(family(TerminalFont.core(size: 14, family: "JetBrains Mono")) == "JetBrains Mono")
  }

  @Test func terminalFontPackAvoidsShadowingWithTerminalUI() {
    let previousFont = TerminalResources.fontBundle
    let previousExplicit = TerminalResources.explicitBundle
    defer {
      TerminalResources.setBundlesForTesting(fontBundle: previousFont, explicitBundle: previousExplicit)
    }

    TerminalResources.setBundlesForTesting(fontBundle: nil, explicitBundle: nil)
    #expect(TerminalFontPack.bundle == bundle)
    #expect(TerminalFontPack.defaultFamily == "Obel Mono")
    #expect(TerminalFontPack.bundledFamilies == bundledFamilies)

    TerminalFontPack.register()
    #expect(TerminalUI.TerminalFonts.defaultFamily == "Obel Mono")
    #expect(TerminalUI.TerminalFonts.bundledFamilies == TerminalFontPack.bundledFamilies)
    #expect(family(TerminalFont.core(size: 14)) == "Obel Mono")
  }
}
