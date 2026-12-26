import Foundation

/// Exercises the dependency graph from a host, including a local path outside
/// SwiftPM's checkouts directory. A URL/revision can qualify a pushed commit.
enum EmbeddingCheck {
  static let command = Command(name: "embedding-check", usage: "[--url URL --revision REV]",
    summary: "Build Swift 6 consumer hosts and verify Sparkle stays out of exported products.", run: run)

  static let exportedProducts = ["TerminalEngine", "TerminalHost", "TerminalUI", "TerminalFonts", "TerminalLauncher"]

  static func run(_ arguments: [String]) throws {
    let options = try Options(arguments, flags: [], values: ["--url", "--revision"], command: command)
    guard options.positionals.isEmpty,
      (options.values["--url"] == nil) == (options.values["--revision"] == nil) else { throw Failure.usage(command) }
    let environment: [String: String?] = [
      "TERMINAL_EMBEDDING_URL": options.values["--url"],
      "TERMINAL_EMBEDDING_REVISION": options.values["--revision"],
    ]
    let manifest = try Console.quietly(["swift", "package", "--package-path", Repository.root, "dump-package"], adding: environment)
    guard let json = try JSONSerialization.jsonObject(with: Data(manifest.utf8)) as? [String: Any],
      let products = json["products"] as? [[String: Any]],
      let targets = json["targets"] as? [[String: Any]] else {
      throw Failure("could not parse package manifest from dump-package")
    }
    let targetsByName = Dictionary(uniqueKeysWithValues: targets.compactMap { target in
      (target["name"] as? String).map { ($0, target) }
    })
    for productName in exportedProducts {
      guard let product = products.first(where: { ($0["name"] as? String) == productName }),
            let roots = product["targets"] as? [String] else {
        throw Failure("missing exported product \(productName) in manifest")
      }
      var visited = Set<String>()
      var stack = roots
      while let name = stack.popLast() {
        guard visited.insert(name).inserted else { continue }
        if name.lowercased().contains("sparkle") {
          throw Failure("exported product \(productName) depends on \(name)")
        }
        guard let target = targetsByName[name] else { continue }
        for dependency in target["dependencies"] as? [[String: Any]] ?? [] {
          for kind in ["byName", "target", "product"] {
            if let values = dependency[kind] as? [Any] {
              let strings = values.compactMap { $0 as? String }
              if let match = strings.first(where: { $0.lowercased().contains("sparkle") }) {
                throw Failure("exported product \(productName) target \(name) depends on \(match)")
              }
              if kind != "product", let depName = strings.first {
                stack.append(depName)
              }
            }
          }
        }
      }
    }
    let examples = Repository.path("Examples/Embedding")
    let envWithLegacyFlags = environment.merging(
      ["TERMINAL_DEVELOPMENT": "1", "TERMINAL_TEST_HOOKS": "1"]
    ) { $1 }
    try Console.quietly(["swift", "build", "--package-path", examples, "--jobs", "3"], adding: environment)
    let graph = try Console.quietly(
      ["swift", "package", "--package-path", examples, "show-dependencies", "--format", "json"],
      adding: environment)
    guard !graph.lowercased().contains("sparkle") else { throw Failure("consumer unexpectedly resolved Sparkle") }
    let graphWithLegacyFlags = try Console.quietly(
      ["swift", "package", "--package-path", examples, "show-dependencies", "--format", "json"],
      adding: envWithLegacyFlags)
    guard !graphWithLegacyFlags.lowercased().contains("sparkle") else {
      throw Failure("consumer unexpectedly resolved Sparkle with legacy env vars set")
    }
    Console.done("consumer graph and Swift 6 example hosts passed")
  }
}
