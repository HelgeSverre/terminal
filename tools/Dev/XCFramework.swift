import Foundation

/// Builds universal macOS `.xcframework` bundles for the four library targets
/// (`TerminalEngine`, `TerminalHost`, `TerminalUI`, `TerminalFonts`) with
/// precompiled Metal shaders (`Terminal.metallib`) and packages them into
/// `HelgeTerminal-SDK-<version>.xcframework.zip`.
enum XCFramework {
  static let command = Command(
    name: "xcframework",
    usage: "[--output PATH] [--sign IDENTITY]",
    summary: "Build universal macOS .xcframework bundles and archive HelgeTerminal-SDK-<version>.xcframework.zip.",
    run: run)

  /// Parsed CLI configuration for `dev xcframework`.
  struct Configuration: Equatable, Sendable {
    var output: String?
    var signIdentity: String?
  }

  /// Version strings read from `Resources/Terminal/Info.plist`.
  struct BundleVersion: Equatable, Sendable {
    let shortVersion: String
    let buildVersion: String
  }

  /// Resources copied into a framework's `Versions/A/Resources/` directory.
  enum ResourcePayload: Equatable, Sendable {
    case none
    case directory(source: String, destinationName: String)
    case precompiledMetalLibrary
  }

  /// Build specification for one exported library framework.
  struct ModuleSpec: Equatable, Sendable {
    let name: String
    let sourceDirectory: String
    let linkCInteropObjects: Bool
    let linkModules: [String]
    let systemFrameworks: [String]
    let resources: ResourcePayload
  }

  /// Library frameworks in dependency order, matching `AppBundle.libraryModules`.
  static let modules: [ModuleSpec] = [
    ModuleSpec(
      name: "TerminalEngine",
      sourceDirectory: "Sources/TerminalEngine",
      linkCInteropObjects: true,
      linkModules: [],
      systemFrameworks: ["Foundation", "CoreGraphics", "ImageIO"],
      resources: .none),
    ModuleSpec(
      name: "TerminalHost",
      sourceDirectory: "Sources/TerminalHost",
      linkCInteropObjects: false,
      linkModules: ["TerminalEngine"],
      systemFrameworks: ["Foundation"],
      resources: .directory(
        source: "Sources/TerminalHost/Resources/ShellIntegration",
        destinationName: "ShellIntegration")),
    ModuleSpec(
      name: "TerminalUI",
      sourceDirectory: "Sources/TerminalUI",
      linkCInteropObjects: false,
      linkModules: ["TerminalHost", "TerminalEngine"],
      systemFrameworks: [
        "AppKit", "QuartzCore", "Metal", "CoreText", "ImageIO", "SwiftUI", "UniformTypeIdentifiers",
      ],
      resources: .precompiledMetalLibrary),
    ModuleSpec(
      name: "TerminalFonts",
      sourceDirectory: "Sources/TerminalFonts",
      linkCInteropObjects: false,
      linkModules: ["TerminalUI"],
      systemFrameworks: ["CoreText", "Foundation"],
      resources: .directory(
        source: "Sources/TerminalFonts/Resources/Fonts",
        destinationName: "Fonts")),
  ]

  static func run(_ arguments: [String]) throws {
    let configuration = try parseOptions(arguments)
    let started = Clock.now
    let version = try readBundleVersion()
    let outputPath = resolveOutputPath(configuration.output, version: version.shortVersion)
    let architectures = try AppBundle.architectures(in: ProcessInfo.processInfo.environment)

    let stage = Repository.path("target/native/xcframework")
    let slicesRoot = stage + "/slices"
    let frameworksRoot = stage + "/frameworks"
    let sdkFolderName = "HelgeTerminal-SDK-\(version.shortVersion)"
    let packageRoot = stage + "/" + sdkFolderName

    let fm = FileManager.default
    try? fm.removeItem(atPath: stage)
    for directory in [slicesRoot, frameworksRoot, packageRoot] {
      try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    let sdkPath = try Console.quietly(["xcrun", "--sdk", "macosx", "--show-sdk-path"])
      .trimmingCharacters(in: .whitespacesAndNewlines)

    let compiledSlices = try Console.step(
      "Compile libraries (\(architectures.joined(separator: ", ")))"
    ) {
      try compileSlices(architectures: architectures, into: slicesRoot, version: version, sdkPath: sdkPath)
    }

    let metallibPath = stage + "/Terminal.metallib"
    try Console.step("Compile Metal shaders") {
      try compileMetalLibrary(into: metallibPath, scratch: stage)
    }

    try Console.step("Assemble, sign, and package .xcframeworks") {
      for module in modules {
        let frameworkPath = frameworksRoot + "/\(module.name).framework"
        try assembleFramework(
          module: module,
          architectures: architectures,
          compiledSlices: compiledSlices,
          metallibPath: metallibPath,
          version: version,
          into: frameworkPath)

        let xcframeworkPath = packageRoot + "/\(module.name).xcframework"
        try Console.quietly([
          "xcrun", "xcodebuild", "-create-xcframework",
          "-framework", frameworkPath,
          "-output", xcframeworkPath,
        ])
        for embeddedFramework in try embeddedFrameworkPaths(in: xcframeworkPath, moduleName: module.name) {
          try codesignFramework(at: embeddedFramework, identity: configuration.signIdentity)
        }
        if let identity = configuration.signIdentity, identity != "-" {
          try Console.quietly(["/usr/bin/codesign", "--force", "--timestamp", "--sign", identity, xcframeworkPath])
          try Console.quietly(["/usr/bin/codesign", "--verify", "--strict", xcframeworkPath])
        }
      }
    }

    let digest = try Console.step("Archive SDK ZIP") {
      let parentDirectory = (outputPath as NSString).deletingLastPathComponent
      try fm.createDirectory(atPath: parentDirectory, withIntermediateDirectories: true)
      try? fm.removeItem(atPath: outputPath)
      try Console.quietly([
        "/usr/bin/ditto", "-c", "-k", "--norsrc", "--keepParent", packageRoot, outputPath,
      ])
      return try sha256(ofFile: outputPath)
    }

    let seconds = Double(Clock.now - started) / 1_000_000_000
    Console.done(String(format: "%@  %.1f s", outputPath, seconds))
    print("SHA-256: \(digest)")
  }

  /// Parses `--output PATH` and `--sign IDENTITY` options.
  static func parseOptions(_ arguments: [String]) throws -> Configuration {
    let options = try Options(arguments, flags: [], values: ["--output", "--sign"], command: command)
    guard options.positionals.isEmpty else { throw Failure.usage(command) }
    if let output = options.values["--output"], output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      throw Failure("--output path must not be empty")
    }
    if let sign = options.values["--sign"], sign.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      throw Failure("--sign identity must not be empty")
    }
    return Configuration(output: options.values["--output"], signIdentity: options.values["--sign"])
  }

  /// Reads `CFBundleShortVersionString` and `CFBundleVersion` from `Resources/Terminal/Info.plist`.
  static func readBundleVersion(root: String = Repository.root) throws -> BundleVersion {
    let plistPath = root + "/Resources/Terminal/Info.plist"
    guard let data = FileManager.default.contents(atPath: plistPath),
          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
      throw Failure("cannot read \(plistPath)")
    }
    guard let shortVersion = plist["CFBundleShortVersionString"] as? String,
          isVersion(shortVersion) else {
      throw Failure("CFBundleShortVersionString must be X.Y.Z")
    }
    let buildVersion = (plist["CFBundleVersion"] as? String)
      .flatMap { $0.isEmpty ? nil : $0 } ?? "1"
    return BundleVersion(shortVersion: shortVersion, buildVersion: buildVersion)
  }

  /// Default archive path under `dist/release/`.
  static func defaultOutputPath(version: String, root: String = Repository.root) -> String {
    root + "/dist/release/" + ReleasePublisher.sdkArchiveName(version: version)
  }

  /// Resolves an optional `--output` path, falling back to `defaultOutputPath(version:root:)`.
  static func resolveOutputPath(
    _ configured: String?,
    version: String,
    root: String = Repository.root,
    currentDirectory: String = FileManager.default.currentDirectoryPath
  ) -> String {
    guard let configured else { return defaultOutputPath(version: version, root: root) }
    return absolutePath(configured, relativeTo: currentDirectory)
  }

  /// Strips the internal `import TerminalInterop` line from an emitted public
  /// `.swiftinterface` and rejects any remaining reference to `TerminalInterop`.
  static func sanitizeSwiftInterface(_ text: String, moduleName: String) throws -> String {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    let filtered = lines.filter { $0.trimmingCharacters(in: .whitespaces) != "import TerminalInterop" }
    let sanitized = filtered.joined(separator: "\n")
    guard !sanitized.contains("TerminalInterop") else {
      throw Failure("public interface for \(moduleName) references internal module TerminalInterop")
    }
    return sanitized
  }

  /// Builds the `codesign` invocation for a `.framework` bundle.
  static func codesignArguments(path: String, identity: String?) -> [String] {
    if let identity, identity != "-" {
      return ["/usr/bin/codesign", "--force", "--options", "runtime", "--timestamp", "--sign", identity, path]
    }
    return ["/usr/bin/codesign", "--force", "--sign", "-", path]
  }

  /// Renders the XML `Info.plist` for one macOS `.framework` bundle.
  static func frameworkInfoPlist(
    moduleName: String,
    version: BundleVersion,
    minimumSystem: String = AppBundle.minimumSystem
  ) throws -> Data {
    let dictionary: [String: Any] = [
      "CFBundleDevelopmentRegion": "en",
      "CFBundleExecutable": moduleName,
      "CFBundleIdentifier": "no.helgesverre.terminal.\(moduleName)",
      "CFBundleInfoDictionaryVersion": "6.0",
      "CFBundleName": moduleName,
      "CFBundlePackageType": "FMWK",
      "CFBundleShortVersionString": version.shortVersion,
      "CFBundleVersion": version.buildVersion,
      "CFBundleSupportedPlatforms": ["MacOSX"],
      "LSMinimumSystemVersion": minimumSystem,
    ]
    return try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
  }

  private static func compileSlices(
    architectures: [String],
    into root: String,
    version: BundleVersion,
    sdkPath: String
  ) throws -> [String: String] {
    final class Results: @unchecked Sendable {
      let lock = NSLock()
      var byArchitecture: [String: Result<String, any Error>] = [:]
    }
    let collected = Results()
    if architectures.count == 1, let architecture = architectures.first {
      let directory = try compileSlice(
        for: architecture, into: root + "/" + architecture, version: version, sdkPath: sdkPath)
      return [architecture: directory]
    }
    DispatchQueue.concurrentPerform(iterations: architectures.count) { index in
      let architecture = architectures[index]
      let result = Result {
        try compileSlice(for: architecture, into: root + "/" + architecture, version: version, sdkPath: sdkPath)
      }
      collected.lock.lock()
      collected.byArchitecture[architecture] = result
      collected.lock.unlock()
    }
    var compiled: [String: String] = [:]
    for architecture in architectures {
      compiled[architecture] = try collected.byArchitecture[architecture]!.get()
    }
    return compiled
  }

  private static func compileSlice(
    for architecture: String,
    into directory: String,
    version: BundleVersion,
    sdkPath: String
  ) throws -> String {
    let fm = FileManager.default
    let publicModules = directory + "/public-modules"
    try fm.createDirectory(atPath: publicModules, withIntermediateDirectories: true)

    let warnings = [
      "-Wall", "-Wextra", "-Werror",
      "-arch", architecture,
      "-mmacosx-version-min=" + AppBundle.minimumSystem,
    ]
    let interop = Repository.path("Sources/TerminalInterop")
    let interopInclude = interop + "/include"
    var interopObjects: [String] = []
    for source in try fm.contentsOfDirectory(atPath: interop).filter({ $0.hasSuffix(".c") }).sorted() {
      let object = directory + "/" + (source as NSString).deletingPathExtension + ".o"
      try Console.quietly(["xcrun", "clang"] + warnings + ["-I", interopInclude, "-c", interop + "/" + source, "-o", object])
      interopObjects.append(object)
    }

    let targetTriple = "\(architecture)-apple-macosx\(AppBundle.minimumSystem)"
    let baseCompile = [
      "xcrun", "swiftc",
      "-swift-version", "6",
      "-O", "-whole-module-optimization",
      "-enforce-exclusivity=unchecked",
      "-enable-library-evolution",
      "-target", targetTriple,
      "-package-name", "terminal",
      "-I", interopInclude,
      "-I", directory,
    ]

    for module in modules {
      let dylibPath = directory + "/" + module.name
      let installName = "@rpath/\(module.name).framework/Versions/A/\(module.name)"
      let sources = try swiftSources(in: module.sourceDirectory)
      var command = baseCompile + [
        "-parse-as-library",
        "-module-name", module.name,
        "-emit-module",
        "-emit-module-path", directory + "/\(module.name).swiftmodule",
        "-emit-module-interface-path", directory + "/\(module.name).swiftinterface",
        "-emit-library",
        "-Xlinker", "-install_name", "-Xlinker", installName,
        "-Xlinker", "-compatibility_version", "-Xlinker", "1",
        "-Xlinker", "-current_version", "-Xlinker", version.buildVersion,
        "-o", dylibPath,
      ]
      command += sources
      if module.linkCInteropObjects {
        command += interopObjects
      }
      command += module.linkModules.map { directory + "/" + $0 }
      for framework in module.systemFrameworks {
        command += ["-framework", framework]
      }
      try Console.quietly(command)
    }

    // Strip the internal C-interop import from each public `.swiftinterface`
    // and compile each sanitized interface into a temporary `.swiftmodule`
    // without `-I Sources/TerminalInterop/include`. This proves at build time
    // that the shipped `.swiftinterface` files compile standalone with zero
    // dependency on `TerminalInterop`.
    for module in modules {
      let rawInterfacePath = directory + "/\(module.name).swiftinterface"
      guard let rawData = fm.contents(atPath: rawInterfacePath),
            let rawText = String(data: rawData, encoding: .utf8) else {
        throw Failure("cannot read \(rawInterfacePath)")
      }
      let sanitized = try sanitizeSwiftInterface(rawText, moduleName: module.name)
      let publicInterfacePath = publicModules + "/\(module.name).swiftinterface"
      try Data(sanitized.utf8).write(to: URL(fileURLWithPath: publicInterfacePath))

      let publicModulePath = publicModules + "/\(module.name).swiftmodule"
      try Console.quietly([
        "xcrun", "swiftc", "-frontend", "-compile-module-from-interface",
        "-sdk", sdkPath,
        "-target", targetTriple,
        "-module-name", module.name,
        "-I", publicModules,
        publicInterfacePath,
        "-o", publicModulePath,
      ])
    }

    return directory
  }

  private static func compileMetalLibrary(into destination: String, scratch: String) throws {
    let intermediate = scratch + "/Terminal.air"
    try Console.quietly([
      "xcrun", "-sdk", "macosx", "metal",
      "-mmacosx-version-min=" + AppBundle.minimumSystem,
      "-c", Repository.path("Sources/TerminalUI/Resources/Terminal.metal"),
      "-o", intermediate,
    ])
    try Console.quietly(["xcrun", "-sdk", "macosx", "metallib", intermediate, "-o", destination])
  }

  private static func assembleFramework(
    module: ModuleSpec,
    architectures: [String],
    compiledSlices: [String: String],
    metallibPath: String,
    version: BundleVersion,
    into frameworkPath: String
  ) throws {
    let fm = FileManager.default
    let versionA = frameworkPath + "/Versions/A"
    let modulesDirectory = versionA + "/Modules/\(module.name).swiftmodule"
    let resourcesDirectory = versionA + "/Resources"
    for directory in [modulesDirectory, resourcesDirectory] {
      try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    let binaryInputs = architectures.map { compiledSlices[$0]! + "/" + module.name }
    try Console.quietly(["/usr/bin/lipo", "-create"] + binaryInputs + ["-output", versionA + "/" + module.name])

    for architecture in architectures {
      let sliceDirectory = compiledSlices[architecture]!
      let publicModules = sliceDirectory + "/public-modules"
      let prefix = "\(architecture)-apple-macos"
      try copyItem(
        from: publicModules + "/\(module.name).swiftinterface",
        to: modulesDirectory + "/\(prefix).swiftinterface")
      try copyItem(
        from: sliceDirectory + "/\(module.name).swiftdoc",
        to: modulesDirectory + "/\(prefix).swiftdoc")
    }

    let plistData = try frameworkInfoPlist(moduleName: module.name, version: version)
    try plistData.write(to: URL(fileURLWithPath: resourcesDirectory + "/Info.plist"))

    switch module.resources {
    case .none:
      break
    case .directory(let source, let destinationName):
      try Console.quietly(["/usr/bin/ditto", Repository.path(source), resourcesDirectory + "/" + destinationName])
    case .precompiledMetalLibrary:
      try copyItem(from: metallibPath, to: resourcesDirectory + "/Terminal.metallib")
    }

    // Standard macOS versioned framework symbolic links.
    try fm.createSymbolicLink(atPath: frameworkPath + "/Versions/Current", withDestinationPath: "A")
    try fm.createSymbolicLink(atPath: frameworkPath + "/\(module.name)", withDestinationPath: "Versions/Current/\(module.name)")
    try fm.createSymbolicLink(atPath: frameworkPath + "/Modules", withDestinationPath: "Versions/Current/Modules")
    try fm.createSymbolicLink(atPath: frameworkPath + "/Resources", withDestinationPath: "Versions/Current/Resources")
  }

  private static func codesignFramework(at frameworkPath: String, identity: String?) throws {
    try Console.quietly(codesignArguments(path: frameworkPath, identity: identity))
    try Console.quietly(["/usr/bin/codesign", "--verify", "--strict", "--deep", frameworkPath])
  }

  /// Finds every `<moduleName>.framework` slice inside a created `.xcframework`.
  static func embeddedFrameworkPaths(in xcframeworkPath: String, moduleName: String) throws -> [String] {
    let fm = FileManager.default
    let entries = try fm.contentsOfDirectory(atPath: xcframeworkPath).sorted()
    let frameworks = entries.compactMap { entry -> String? in
      let candidate = xcframeworkPath + "/" + entry + "/\(moduleName).framework"
      return isDirectory(candidate) ? candidate : nil
    }
    guard !frameworks.isEmpty else {
      throw Failure("no \(moduleName).framework found inside \(xcframeworkPath)")
    }
    return frameworks
  }

  private static func swiftSources(in directory: String) throws -> [String] {
    let root = Repository.path(directory)
    guard let found = FileManager.default.enumerator(atPath: root) else {
      throw Failure("cannot list \(root)")
    }
    return found.compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }.sorted().map { root + "/" + $0 }
  }

  private static func copyItem(from source: String, to destination: String) throws {
    try? FileManager.default.removeItem(atPath: destination)
    do {
      try FileManager.default.copyItem(atPath: source, toPath: destination)
    } catch {
      throw Failure("cannot copy \(source) to \(destination): \(error.localizedDescription)")
    }
  }

  private static func isVersion(_ text: String) -> Bool {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count == 3 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }
  }
}
