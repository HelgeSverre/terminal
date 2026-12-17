import CryptoKit
import Foundation

/// Writes Sources/TerminalEngine/Text/TerminalWidthTables.swift from the
/// tables extracted from pinned unicode-width 0.2.3 into tools/unicode. It
/// formats data and implements no Unicode property: the output keeps the
/// crate's scalar decisions, with deliberate exceptions where wcwidth differs.
/// A spacing mark (general category Mc) other than a virama takes a cell
/// where the crate counts a Grapheme_Extend one as zero, and so do SOFT
/// HYPHEN and KHMER INDEPENDENT VOWEL QAA.
///
/// With `--spacing-marks`, it first extracts tools/unicode/spacing-marks-18.0.0.txt
/// from the two Unicode files named, checked against their pinned hashes.
enum UnicodeWidthTables {
  static let command = Command(
    name: "unicode-width", usage: "[--spacing-marks DerivedGeneralCategory.txt IndicSyllabicCategory.txt]",
    summary: "Regenerate the terminal width tables from the pinned Unicode data in tools/unicode.",
    run: run)

  static let tables = "Sources/TerminalEngine/Text/TerminalWidthTables.swift"
  static let spacingMarks = "tools/unicode/spacing-marks-18.0.0.txt"
  static let generalCategoryHash = "d6b151d2d40ee9b1876d26f417980f45ffae47b6055ccf7203cb31f07a030f94"
  static let indicSyllabicCategoryHash = "a2b3aacf6b3e7bad4ca351ef985d9543825e20280ff280c25f646d9bc4ce304c"

  static func run(_ arguments: [String]) throws {
    let root = URL(fileURLWithPath: Repository.root)
    switch arguments.count {
    case 0: break
    case 3 where arguments[0] == "--spacing-marks":
      let marks = try spacingMarks(
        generalCategory: try pinned(arguments[1], generalCategoryHash),
        indicSyllabicCategory: try pinned(arguments[2], indicSyllabicCategoryHash))
      try Data(marks.utf8).write(to: root.appendingPathComponent(spacingMarks))
      print("Extracted \(marks.split(separator: "\n").count) spacing-mark ranges into \(spacingMarks)")
    default: throw Failure.usage(command)
    }
    let (source, summary) = try generate(root: root)
    try Data(source.utf8).write(to: root.appendingPathComponent(tables))
    print(summary)
  }

  /// The scalars of general category Mc that are not viramas, as ordered
  /// `lower;upper` hexadecimal ranges, one a line.
  static func spacingMarks(generalCategory: String, indicSyllabicCategory: String) throws -> String {
    func records(_ text: String, _ value: String) throws -> [ClosedRange<UInt32>] {
      try text.split(separator: "\n").compactMap { line -> ClosedRange<UInt32>? in
        let fields = line.prefix { $0 != "#" }.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        guard fields.count == 2, fields[1] == value else { return nil }
        let bounds = fields[0].components(separatedBy: "..").map { UInt32($0, radix: 16) }
        guard let lower = bounds.first ?? nil, let upper = bounds.last ?? nil, lower <= upper else {
          throw Failure("unreadable Unicode record: \(line)")
        }
        return lower...upper
      }
    }
    let viramas = Set(try records(indicSyllabicCategory, "Virama").joined())
    var ranges: [ClosedRange<UInt32>] = []
    for scalar in try records(generalCategory, "Mc").joined().sorted() where !viramas.contains(scalar) {
      if let last = ranges.last, last.upperBound + 1 == scalar {
        ranges[ranges.count - 1] = last.lowerBound...scalar
      } else {
        ranges.append(scalar...scalar)
      }
    }
    func hex(_ value: UInt32) -> String { String(value, radix: 16) }
    return ranges.map { "\(hex($0.lowerBound));\(hex($0.upperBound))\n" }.joined()
  }

  /// The contents of the file at `path`, when its SHA-256 is `hash`.
  private static func pinned(_ path: String, _ hash: String) throws -> String {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard digest(data) == hash else { throw Failure("\(path) is not the pinned Unicode 18.0.0 file: \(digest(data))") }
    return String(decoding: data, as: UTF8.self)
  }
  private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

  /// The width tables' source, and a line saying what was made.
  static func generate(root: URL) throws -> (source: String, summary: String) {
    let data = try Data(contentsOf: root.appendingPathComponent("tools/unicode/terminal-width-18.0.0.json"))
    guard digest(data) == "5659728c03da5ff3d09aedf3ee6f54e797efc903650f7724cf76b2b43d9c7ec3" else {
      throw Failure("width input checksum changed: \(digest(data))")
    }
    let tables = try JSONDecoder().decode(Tables.self, from: data)
    guard tables.unicodeVersion == "18.0.0", tables.unicodeWidthVersion == "0.2.3",
      tables.widthRoot.count == 256, tables.widthMiddle.count == 1024,
      tables.widthLeaves.count == 5280, tables.emojiPresentationLeaves.count == 896,
      tables.nonTransparentZeroWidths.count == 74,
      tables.textPresentationLeaves.count == 10, tables.emojiModifierLeaves.count == 8
    else { throw Failure("incomplete pinned width tables") }
    let marksData = try Data(contentsOf: root.appendingPathComponent(spacingMarks))
    guard digest(marksData) == "62d495225b0ab1e998336088a2b2080495558111d2a807153aed30270b6b88be" else {
      throw Failure("spacing-mark input checksum changed: \(digest(marksData))")
    }
    let marks = String(decoding: marksData, as: UTF8.self).split(separator: "\n").map { line in
      let bounds = line.split(separator: ";").map { Int($0, radix: 16)! }
      return bounds[0]...bounds[1]
    }
    var codes = decode(root: tables.widthRoot, middle: tables.widthMiddle, leaves: tables.widthLeaves)
    let packed = pack(codes)
    guard packed.root == tables.widthRoot, packed.middle == tables.widthMiddle, packed.leaves == tables.widthLeaves
    else { throw Failure("repacking the pinned width table does not reproduce it") }
    var widened = 0
    for scalar in marks.joined() {
      guard codes[scalar] != 3 else { throw Failure("spacing mark U+\(String(scalar, radix: 16)) has a sequence rule") }
      if codes[scalar] == 0 { codes[scalar] = 1; widened += 1 }
    }
    // Two scalars wcwidth gives one cell and the crate does not: SOFT HYPHEN,
    // a visible hyphen in a terminal, and KHMER INDEPENDENT VOWEL QAA, which
    // the crate counts as wide.
    guard codes[0x00AD] == 0, codes[0x17A4] == 2 else { throw Failure("the pinned table changed under the exceptions") }
    codes[0x00AD] = 1
    codes[0x17A4] = 1
    let (rootBytes, middleBytes, leafBytes) = pack(codes)
    let emojiBytes = tables.emojiPresentationLeaves
    let nonTransparent = tables.nonTransparentZeroWidths.map { ($0[0], $0[1]) }
    let textLeaves = tables.textPresentationLeaves.map { $0.map { ($0[0], $0[1]) } }
    let modifierLeaves = tables.emojiModifierLeaves.map { $0.map { ($0[0], $0[1]) } }

    let generated = """
    // Generated by `dev unicode-width` (tools/Dev/UnicodeWidthTables.swift) from unicode-width 0.2.3
    // (Unicode 18.0.0), pinned in tools/unicode/terminal-width-18.0.0.json, with
    // the spacing marks in tools/unicode/spacing-marks-18.0.0.txt, U+00AD and
    // U+17A4 given one cell. Do not edit.
    // Derived data is Copyright 2012-2026 The Rust Project Developers and is
    // licensed Apache-2.0 OR MIT; see Resources/Terminal/THIRD_PARTY_NOTICES.md.
    enum TerminalWidthTables {
      static let unicodeVersion = "18.0.0"
      static let unicodeWidthVersion = "0.2.3"
      static let widthRoot: [UInt8] = [
    \(format(rootBytes))
      ]
      static let widthMiddle: [UInt8] = [
    \(format(middleBytes))
      ]
      static let widthLeaves: [UInt8] = [
    \(format(leafBytes))
      ]
      static let emojiPresentationLeaves: [UInt8] = [
    \(format(emojiBytes))
      ]
      static let nonTransparentZeroWidths: [(UInt32, UInt32)] = [
    \(format(nonTransparent))
      ]
      static let textPresentationLeaves: [[(UInt8, UInt8)]] = [
    \(textLeaves.map { format($0) }.joined(separator: ",\n"))
      ]
      static let emojiModifierLeaves: [[(UInt8, UInt8)]] = [
    \(modifierLeaves.map { format($0) }.joined(separator: ",\n"))
      ]

      static func contains(_ ranges: [(UInt8, UInt8)], _ value: UInt8) -> Bool {
        var low = 0, high = ranges.count
        while low < high {
          let middle = (low + high) / 2
          if ranges[middle].1 < value { low = middle + 1 } else { high = middle }
        }
        return ranges.indices.contains(low) && ranges[low].0 <= value
      }

      static func contains(_ ranges: [(UInt32, UInt32)], _ value: UInt32) -> Bool {
        var low = 0, high = ranges.count
        while low < high {
          let middle = (low + high) / 2
          if ranges[middle].1 < value { low = middle + 1 } else { high = middle }
        }
        return ranges.indices.contains(low) && ranges[low].0 <= value
      }
    }
    """
    let summary = "Generated Unicode 18 terminal width tables: root=\(rootBytes.count), middle=\(middleBytes.count), "
      + "leaves=\(leafBytes.count); \(widened) spacing marks widened"
    return (generated, summary)
  }

  /// The two-bit width code of every scalar below U+200000. The table has 256
  /// root entries of 64 middle entries, each naming a leaf of 32 bytes that
  /// holds four codes a byte.
  private static func decode(root: [UInt8], middle: [UInt8], leaves: [UInt8]) -> [UInt8] {
    (0..<(256 << 13)).map { scalar in
      let leaf = Int(middle[Int(root[scalar >> 13]) * 64 + (scalar >> 7 & 0x3F)])
      return leaves[leaf * 32 + (scalar >> 2 & 0x1F)] >> UInt8(2 * (scalar & 3)) & 3
    }
  }

  /// Packs codes back into the three levels, sharing identical leaves and
  /// middle blocks in order of first use, as unicode-width's generator does.
  private static func pack(_ codes: [UInt8]) -> (root: [UInt8], middle: [UInt8], leaves: [UInt8]) {
    var root: [UInt8] = [], middle: [UInt8] = [], leaves: [UInt8] = []
    var leafIndex: [[UInt8]: Int] = [:], blockIndex: [[UInt8]: Int] = [:]
    for block in 0..<256 {
      var entries: [UInt8] = []
      for entry in 0..<64 {
        var leaf = [UInt8](repeating: 0, count: 32)
        let base = block << 13 | entry << 7
        for offset in 0..<128 { leaf[offset >> 2] |= codes[base + offset] << UInt8(2 * (offset & 3)) }
        let index = leafIndex[leaf] ?? leaves.count / 32
        if index == leaves.count / 32 { leafIndex[leaf] = index; leaves += leaf }
        entries.append(UInt8(index))
      }
      let index = blockIndex[entries] ?? middle.count / 64
      if index == middle.count / 64 { blockIndex[entries] = index; middle += entries }
      root.append(UInt8(index))
    }
    return (root, middle, leaves)
  }

  private struct Tables: Decodable {
    let unicodeVersion: String
    let unicodeWidthVersion: String
    let widthRoot: [UInt8]
    let widthMiddle: [UInt8]
    let widthLeaves: [UInt8]
    let emojiPresentationLeaves: [UInt8]
    let nonTransparentZeroWidths: [[UInt32]]
    let textPresentationLeaves: [[[UInt8]]]
    let emojiModifierLeaves: [[[UInt8]]]
  }

  private static func format(_ values: [UInt8]) -> String {
    stride(from: 0, to: values.count, by: 16).map { offset in "        " + values[offset..<min(offset + 16, values.count)].map { String(format: "0x%02X", $0) }.joined(separator: ", ") + "," }.joined(separator: "\n")
  }
  private static func format(_ values: [(UInt32, UInt32)]) -> String {
    values.map { "        (0x\(String($0.0, radix: 16)), 0x\(String($0.1, radix: 16)))," }.joined(separator: "\n")
  }
  private static func format(_ values: [(UInt8, UInt8)]) -> String {
    "        [" + values.map { "(0x\(String($0.0, radix: 16)), 0x\(String($0.1, radix: 16)))" }.joined(separator: ", ") + "]"
  }
}
