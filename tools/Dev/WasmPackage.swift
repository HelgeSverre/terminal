import CryptoKit
import Foundation

/// Assembles a publish-ready `@helgesverre/terminal-wasm` npm package,
/// standalone release tarball, pre-compressed `.br`/`.gz` sidecars, and
/// `SHA256SUMS` / `manifest.json` metadata.
enum WasmPackage {
  static let command = Command(
    name: "wasm-package",
    usage: "[--output DIR] [--version X.Y.Z] [--no-build] [--no-pack] [--sdk NAME]",
    summary: "Assemble and verify the distributable @helgesverre/terminal-wasm npm package and release archive.",
    run: run)

  static func run(_ arguments: [String]) throws {
    let options = try Options(
      arguments,
      flags: ["--no-build", "--no-pack"],
      values: ["--output", "--version", "--sdk"],
      command: command)
    guard options.positionals.isEmpty else { throw Failure.usage(command) }

    let root = Repository.root
    let sdk = options.values["--sdk"] ?? WasmDemo.defaultSDK
    let version = try options.values["--version"] ?? readAppVersion(root: root)
    let outputDir = absolutePath(options.values["--output"] ?? "dist/wasm-package")

    if !options.flags.contains("--no-build") {
      try WasmDemo.run(["--check", "--sdk", sdk])
    }

    let wasmPath = WasmDemo.artifactPath(root: root)
    guard FileManager.default.fileExists(atPath: wasmPath) else {
      throw Failure("missing \(wasmPath) — run `just wasm-build` first")
    }

    let fm = FileManager.default
    let pkgSourceDir = root + "/Packages/terminal-wasm"
    let stagedPkgDir = outputDir + "/package"
    let stagedDistDir = stagedPkgDir + "/dist"

    try? fm.removeItem(atPath: stagedPkgDir)
    try fm.createDirectory(atPath: stagedDistDir, withIntermediateDirectories: true)

    // 1. Stamp version into package.json
    let rawPkgJSON = try Data(contentsOf: URL(fileURLWithPath: pkgSourceDir + "/package.json"))
    guard var pkgObj = try JSONSerialization.jsonObject(with: rawPkgJSON) as? [String: Any] else {
      throw Failure("invalid Packages/terminal-wasm/package.json")
    }
    pkgObj["version"] = version
    let stampedJSON = try JSONSerialization.data(withJSONObject: pkgObj, options: [.prettyPrinted, .sortedKeys])
    try stampedJSON.write(to: URL(fileURLWithPath: stagedPkgDir + "/package.json"))

    // 2. Copy docs, license, JS/TS modules, and optimized Wasm artifact
    try fm.copyItem(atPath: pkgSourceDir + "/README.md", toPath: stagedPkgDir + "/README.md")
    try fm.copyItem(atPath: root + "/LICENSE", toPath: stagedPkgDir + "/LICENSE")
    for file in ["index.js", "index.d.ts", "canvas.js", "canvas.d.ts"] {
      try fm.copyItem(atPath: pkgSourceDir + "/src/" + file, toPath: stagedDistDir + "/" + file)
    }
    try fm.copyItem(atPath: wasmPath, toPath: stagedDistDir + "/TerminalWasm.wasm")

    // 3. Verify the assembled package using its own ESM smoke test
    let smokeScript = pkgSourceDir + "/test/smoke.mjs"
    print("Running packaged ESM smoke test...")
    let smoke = try runCommand(["/usr/bin/env", "node", smokeScript, stagedPkgDir], errors: .separate)
    if !smoke.output.isEmpty { print(smoke.output, terminator: "") }
    if !smoke.error.isEmpty { fputs(smoke.error, stderr) }
    guard smoke.succeeded else { throw Failure("packaged ESM smoke test failed") }

    // 4. Create standalone release archive (for GitHub Releases)
    let archiveName = "HelgeTerminal-Wasm-\(version).tar.gz"
    let archivePath = outputDir + "/" + archiveName
    try? fm.removeItem(atPath: archivePath)
    let tarResult = try runCommand(
      ["/usr/bin/tar", "-czf", archivePath, "-C", stagedPkgDir, "dist", "README.md", "LICENSE", "package.json"],
      errors: .separate)
    guard tarResult.succeeded else { throw Failure("tar failed: \(tarResult.error)") }

    // 5. Generate Brotli Q11 & Gzip L9 sidecars + SRI hashes via Node
    let sidecarScript = #"""
const fs = require("fs"), zlib = require("zlib"), crypto = require("crypto");
const [wasmPath, outDir] = process.argv.slice(1);
const raw = fs.readFileSync(wasmPath);
const gz = zlib.gzipSync(raw, { level: 9 });
const br = zlib.brotliCompressSync(raw, { params: { [zlib.constants.BROTLI_PARAM_QUALITY]: 11 } });
fs.writeFileSync(outDir + "/TerminalWasm.wasm.gz", gz);
fs.writeFileSync(outDir + "/TerminalWasm.wasm.br", br);
const sha256 = (buf) => crypto.createHash("sha256").update(buf).digest("hex");
const sri384 = (buf) => "sha384-" + crypto.createHash("sha384").update(buf).digest("base64");
console.log(JSON.stringify({
  rawBytes: raw.length,
  gzipBytes: gz.length,
  brotliBytes: br.length,
  wasmSha256: sha256(raw),
  wasmSri384: sri384(raw),
}));
"""#
    let sidecarRes = try runCommand(
      ["/usr/bin/env", "node", "-e", sidecarScript, stagedDistDir + "/TerminalWasm.wasm", outputDir],
      errors: .separate)
    guard sidecarRes.succeeded,
          let sidecarData = sidecarRes.output.data(using: .utf8),
          let stats = try? JSONSerialization.jsonObject(with: sidecarData) as? [String: Any] else {
      throw Failure("failed to generate compressed sidecars:\n\(sidecarRes.error)")
    }

    // 6. Optional `npm pack` tarball
    var npmTarballName: String? = nil
    if !options.flags.contains("--no-pack") {
      let packRes = try runCommand(
        ["/usr/bin/env", "npm", "pack", "--pack-destination", outputDir],
        directory: stagedPkgDir,
        errors: .separate)
      guard packRes.succeeded else { throw Failure("npm pack failed:\n\(packRes.error)") }
      npmTarballName = packRes.output
        .split(whereSeparator: \.isNewline)
        .last
        .map(String.init)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // 7. Write SHA256SUMS + manifest.json
    var filesToHash = [
      archiveName,
      "TerminalWasm.wasm.br",
      "TerminalWasm.wasm.gz",
    ]
    if let tgz = npmTarballName, !tgz.isEmpty {
      filesToHash.append(tgz)
    }
    var sums: [String] = []
    for name in filesToHash {
      let data = try Data(contentsOf: URL(fileURLWithPath: outputDir + "/" + name))
      let hex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
      sums.append("\(hex)  \(name)")
    }
    try (sums.joined(separator: "\n") + "\n")
      .write(toFile: outputDir + "/SHA256SUMS", atomically: true, encoding: .utf8)

    let commit = (try? runCommand(["/usr/bin/git", "rev-parse", "--short", "HEAD"], directory: root)
      .output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? "unknown"
    var manifest: [String: Any] = [
      "package": "@helgesverre/terminal-wasm",
      "version": version,
      "commit": commit,
      "archive": archiveName,
      "wasm": stats,
      "cdn": [
        "jsdelivr": "https://cdn.jsdelivr.net/npm/@helgesverre/terminal-wasm@\(version)/dist/index.js",
        "esmsh": "https://esm.sh/@helgesverre/terminal-wasm@\(version)",
      ],
    ]
    if let tgz = npmTarballName { manifest["npmTarball"] = tgz }
    let manifestBytes = try JSONSerialization.data(
      withJSONObject: manifest,
      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    try manifestBytes.write(to: URL(fileURLWithPath: outputDir + "/manifest.json"))

    let rawMB = Double(stats["rawBytes"] as? Int ?? 0) / 1_048_576.0
    let brMB = Double(stats["brotliBytes"] as? Int ?? 0) / 1_048_576.0
    let gzMB = Double(stats["gzipBytes"] as? Int ?? 0) / 1_048_576.0
    print(String(format: "Packaged @helgesverre/terminal-wasm@%@ -> %@", version, outputDir))
    print(String(format: "  TerminalWasm.wasm: %.2f MB raw / %.2f MB gzip / %.2f MB brotli (Q11)", rawMB, gzMB, brMB))
    if let tgz = npmTarballName {
      print("  npm tarball: \(outputDir)/\(tgz)")
    }
    print("  GitHub archive: \(archivePath)")
  }

  private static func readAppVersion(root: String) throws -> String {
    let plistPath = root + "/Resources/Terminal/Info.plist"
    let data = try Data(contentsOf: URL(fileURLWithPath: plistPath))
    guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let version = plist["CFBundleShortVersionString"] as? String,
          !version.isEmpty else {
      throw Failure("could not read CFBundleShortVersionString from \(plistPath)")
    }
    return version
  }
}
