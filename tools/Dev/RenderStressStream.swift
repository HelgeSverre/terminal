import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A repeatable random stream of valid terminal output. The same seed gives
/// the same bytes, so two builds can be compared on one stream.
struct RenderStressStream {
  enum Kind: String, CaseIterable {
    /// Random characters, colors and attributes.
    case text
    /// The same with random blocks of scaled text (OSC 66).
    case scaled
    /// Permutations of partial scaled blocks (OSC 66 x, y, c, r): smooth-scroll
    /// slices, assembled halves, in-place style redraws, adjacent conflicts and edits.
    case partial
    /// The same with Kitty, iTerm2 and Sixel images among the lines.
    case images
  }

  /// SplitMix64.
  struct Random: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ z >> 30) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ z >> 27) &* 0x94D0_49BB_1331_11EB
      return z ^ z >> 31
    }
  }

  private static let ascii = (33..<127).map { String(UnicodeScalar(UInt8($0))) }
  private static let ideographs = (0x4E00..<0x5200).map { String(UnicodeScalar($0)!) }
  private static let emoji = ["😀", "🚀", "🔥", "🌍", "🎉", "🧪", "🦀", "🍌", "👩‍💻", "🇳🇴", "👍🏽"]
  private static let others = "æøåßñéüЖДЯλΩπ→≠≤█▀▄░▒│─┼╬".map(String.init) + ["e\u{301}", "a\u{308}"]
  private static let end = "\u{1b}\\"

  private var random: Random
  init(seed: UInt64) { random = Random(seed: seed) }

  /// The stream in pieces a player may pause between. No piece ends inside
  /// an escape sequence.
  mutating func pieces(_ kind: Kind, count: Int) -> [String] {
    (0..<count).map { _ in
      switch kind {
      case .images where chance(0.2):
        return style() + text(int(0..<30)) + image() + String(repeating: "\r\n", count: int(0..<6))
      case .partial:
        return partialPiece()
      default:
        return lines(scaled: kind != .text)
      }
    }
  }

  private mutating func int(_ range: Range<Int>) -> Int { Int.random(in: range, using: &random) }
  private mutating func chance(_ probability: Double) -> Bool { Double.random(in: 0..<1, using: &random) < probability }

  private mutating func character() -> String {
    let pick = Double.random(in: 0..<1, using: &random)
    let set = pick < 0.88 ? Self.ascii : pick < 0.95 ? Self.others : pick < 0.985 ? Self.ideographs : Self.emoji
    return set.randomElement(using: &random)!
  }
  private mutating func text(_ count: Int, spaces: Bool = true) -> String {
    (0..<count).map { _ in spaces && chance(0.15) ? " " : character() }.joined()
  }

  /// A foreground (3), background (4) or underline (5) color in any palette.
  private mutating func color(_ layer: Int) -> String {
    let pick = Double.random(in: 0..<1, using: &random)
    if pick < 0.5 { return "\(layer)8;2;\(int(0..<256));\(int(0..<256));\(int(0..<256))" }
    if pick < 0.8 || layer == 5 { return "\(layer)8;5;\(int(0..<256))" }
    return String(layer * 10 + (chance(0.5) ? 60 : 0) + int(0..<8))
  }
  private mutating func style() -> String {
    var codes = ["0"]
    // Bold, dim, italic, blinking, reversed, struck through, overlined.
    for code in ["1", "2", "3", "5", "7", "9", "53"] where chance(0.1) { codes.append(code) }
    if chance(0.2) { codes += ["4:\(int(1..<6))", color(5)] }
    if chance(0.85) { codes.append(color(3)) }
    if chance(0.4) { codes.append(color(4)) }
    return "\u{1b}[" + codes.joined(separator: ";") + "m"
  }

  /// Scaled text of any size, width, fraction and alignment.
  private mutating func block() -> (rows: Int, text: String) {
    let scale = [1, 1, 2, 2, 2, 2, 3, 3, 3, 4, 4, 5, 6, 7].randomElement(using: &random)!
    var keys = "s=\(scale):w=\(chance(0.3) ? 0 : int(1..<8))"
    if chance(0.6) {
      let denominator = int(2..<16)
      keys += ":n=\(int(1..<denominator)):d=\(denominator):v=\(int(0..<3)):h=\(int(0..<3))"
    }
    return (scale, "\u{1b}]66;\(keys);\(text(int(1..<9), spaces: false))\(Self.end)")
  }

  /// Partial scaled text (OSC 66 x, y, c, r) across all permutations:
  /// random sub-rectangles, row-by-row smooth-scroll slices, assembled halves,
  /// in-place style redraws, adjacent different characters, and CSI edits.
  private mutating func partialBlock() -> (rows: Int, cols: Int, text: String) {
    let scale = [1, 1, 2, 2, 2, 3, 3, 4, 5, 6, 7].randomElement(using: &random)!
    let width = int(1..<8)
    let blockCols = scale * width
    let px = int(0..<blockCols), py = int(0..<scale)
    let maxC = blockCols - px, maxR = scale - py
    let drawC = int(1..<(maxC + 1)), drawR = int(1..<(maxR + 1))
    var keys = "s=\(scale):w=\(width)"
    if chance(0.45) {
      let denominator = int(2..<16)
      keys += ":n=\(int(1..<denominator)):d=\(denominator):v=\(int(0..<3)):h=\(int(0..<3))"
    }
    if px > 0 || chance(0.2) { keys += ":x=\(px)" }
    if py > 0 || chance(0.2) { keys += ":y=\(py)" }
    if drawC < maxC || chance(0.3) { keys += ":c=\(drawC)" }
    if drawR < maxR || chance(0.3) { keys += ":r=\(drawR)" }
    return (drawR, drawC, "\u{1b}]66;\(keys);\(text(int(1..<6), spaces: false))\(Self.end)")
  }

  private mutating func partialPiece() -> String {
    var out = ""
    switch int(0..<6) {
    case 0:
      // Row-by-row smooth-scroll heading slices entering a clipped region.
      let scale = int(2..<5), width = int(1..<5)
      let label = text(int(1..<5), spaces: false)
      let base = "s=\(scale):w=\(width)"
      let startY = int(0..<scale)
      for y in startY..<scale {
        out += style() + "\u{1b}]66;\(base):y=\(y):r=1;\(label)\(Self.end)"
        if chance(0.5) { out += style() + text(int(1..<12)) }
        out += "\u{1b}[0m\r\n"
      }
    case 1:
      // Assembled horizontal halves (in forward or reverse order) + in-place style redraw.
      let scale = int(2..<4), width = int(1..<4)
      let blockCols = scale * width
      let split = max(1, blockCols / 2)
      let label = text(int(1..<4), spaces: false)
      let row = int(1..<40), col = int(1..<100)
      let base = "s=\(scale):w=\(width)"
      let firstLeft = chance(0.5)
      if firstLeft {
        out += "\u{1b}[\(row);\(col)H" + style() + "\u{1b}]66;\(base):x=0:c=\(split);\(label)\(Self.end)"
        out += "\u{1b}[\(row);\(col + split)H" + style() + "\u{1b}]66;\(base):x=\(split):c=\(blockCols - split);\(label)\(Self.end)"
      } else {
        out += "\u{1b}[\(row);\(col + split)H" + style() + "\u{1b}]66;\(base):x=\(split):c=\(blockCols - split);\(label)\(Self.end)"
        out += "\u{1b}[\(row);\(col)H" + style() + "\u{1b}]66;\(base):x=0:c=\(split);\(label)\(Self.end)"
      }
      // In-place partial redraw of one row/slice with a new style.
      let ry = int(0..<scale), rx = int(0..<blockCols), rc = int(1..<(blockCols - rx + 1))
      out += "\u{1b}[\(row + ry);\(col + rx)H" + style() + "\u{1b}]66;\(base):x=\(rx):y=\(ry):c=\(rc):r=1;\(label)\(Self.end)"
      out += "\u{1b}[0m\r\n"
    case 2:
      // Adjacent different characters with matching metadata + targeted erase/overwrite.
      let scale = int(2..<4), width = int(1..<3)
      let base = "s=\(scale):w=\(width)"
      let a = character(), b = character()
      let row = int(1..<40), col = int(1..<120)
      out += "\u{1b}[\(row);\(col)H" + style() + "\u{1b}]66;\(base):x=0:y=0:c=1:r=1;\(a)\(Self.end)"
      out += style() + "\u{1b}]66;\(base):x=1:y=0:c=1:r=1;\(b)\(Self.end)"
      out += "\u{1b}[\(row + 1);\(col)H" + style() + "\u{1b}]66;\(base):x=0:y=1:c=2:r=1;\(b)\(Self.end)"
      if chance(0.5) { out += "\u{1b}[\(row);\(col + 1)H\u{1b}[X" }
      out += "\u{1b}[0m\r\n"
    case 3:
      // Wide-character single-cell horizontal slicing (CJK & emoji) + ICH/DCH shifts.
      let wide = chance(0.5) ? Self.ideographs.randomElement(using: &random)! : Self.emoji.randomElement(using: &random)!
      out += style() + "\u{1b}]66;w=2:x=\(int(0..<2)):c=1;\(wide)\(Self.end)"
      out += style() + text(int(2..<16))
      if chance(0.4) { out += "\u{1b}[\(int(1..<4))D\u{1b}[\(int(1..<3))" + (chance(0.5) ? "@" : "P") }
      out += "\u{1b}[0m\r\n"
    case 4:
      // Invalid partial keys interleaved with valid partial blocks (must be ignored cleanly).
      let pb = partialBlock()
      out += "\u{1b}]66;x=1;bad\(Self.end)\u{1b}]66;s=2:w=1:x=2;bad\(Self.end)\u{1b}]66;s=2:w=1:y=1:r=2;bad\(Self.end)"
      out += style() + pb.text + style() + text(int(1..<15)) + "\u{1b}[0m"
      out += String(repeating: "\r\n", count: chance(0.75) ? pb.rows : 1)
    default:
      // Dense mixed stream of random partial blocks, ordinary text, and overwrites.
      var cells = int(10..<140), rows = 1
      while cells > 0 {
        let count = min(cells, int(1..<30))
        out += style() + text(count)
        cells -= count
        if chance(0.5) {
          let pb = partialBlock()
          out += style() + pb.text
          cells -= pb.cols
          if chance(0.7) { rows = max(rows, pb.rows) }
        }
      }
      out += "\u{1b}[0m" + String(repeating: "\r\n", count: rows)
    }
    return out
  }

  private mutating func lines(scaled: Bool) -> String {
    var output = "", cells = int(5..<170), rows = 1
    while cells > 0 {
      let count = min(cells, int(1..<50))
      output += style() + text(count)
      cells -= count
      if scaled, chance(0.35) {
        let block = block()
        output += block.text
        cells -= block.rows * 3
        // Otherwise the lines that follow cut through the block.
        if chance(0.75) { rows = max(rows, block.rows) }
      }
    }
    return output + "\u{1b}[0m" + String(repeating: "\r\n", count: rows)
  }

  private struct Picture {
    let width: Int, height: Int
    let rgba: [UInt8]
  }
  private mutating func picture(width: Int, height: Int) -> Picture {
    let a = (0..<6).map { _ in int(1..<9) }, start = (0..<3).map { _ in int(0..<256) }
    var rgba: [UInt8] = []
    rgba.reserveCapacity(width * height * 4)
    for y in 0..<height {
      for x in 0..<width {
        rgba.append(UInt8(truncatingIfNeeded: x * a[0] + y * a[1] + start[0]))
        rgba.append(UInt8(truncatingIfNeeded: (x * a[2] ^ y * a[3]) + start[1]))
        rgba.append(UInt8(truncatingIfNeeded: x * y / (a[4] * 8) + start[2]))
        rgba.append(255)
      }
    }
    return Picture(width: width, height: height, rgba: rgba)
  }
  private static func png(_ picture: Picture) -> Data {
    let output = NSMutableData()
    let provider = CGDataProvider(data: Data(picture.rgba) as CFData)!
    let image = CGImage(
      width: picture.width, height: picture.height, bitsPerComponent: 8, bitsPerPixel: 32,
      bytesPerRow: picture.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
      decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
    return output as Data
  }

  private mutating func image() -> String {
    switch int(0..<4) {
    case 0: return kitty(picture(width: int(16..<420), height: int(16..<300)), png: true)
    case 1: return kitty(picture(width: int(16..<420), height: int(16..<300)), png: false)
    case 2:
      let data = Self.png(picture(width: int(16..<420), height: int(16..<300)))
      return "\u{1b}]1337;File=inline=1;size=\(data.count);width=\(int(2..<50));preserveAspectRatio=\(int(0..<2)):"
        + data.base64EncodedString() + "\u{7}"
    default: return sixel(picture(width: int(16..<160), height: int(12..<120)))
    }
  }

  private mutating func kitty(_ picture: Picture, png: Bool) -> String {
    let layer = [0, 0, 1, -1, -1_500_000_000].randomElement(using: &random)!
    var keys = png ? "f=100" : "f=32,s=\(picture.width),v=\(picture.height)"
    keys += ",a=T,q=2,z=\(layer),C=\(int(0..<2))"
    if chance(0.6) { keys += ",c=\(int(2..<50)),r=\(int(1..<16))" }
    let payload = Array((png ? Self.png(picture) : Data(picture.rgba)).base64EncodedString().utf8)
    var output = ""
    for start in stride(from: 0, to: payload.count, by: 4096) {
      let stop = min(start + 4096, payload.count)
      output += "\u{1b}_G" + (start == 0 ? keys + "," : "") + "m=\(stop < payload.count ? 1 : 0);"
        + String(decoding: payload[start..<stop], as: UTF8.self) + Self.end
    }
    return output
  }

  private mutating func sixel(_ picture: Picture) -> String {
    var output = "\u{1b}Pq\"1;1;\(picture.width);\(picture.height)"
    for color in 0..<8 { output += "#\(color);2;\(int(0..<101));\(int(0..<101));\(int(0..<101))" }
    for top in stride(from: 0, to: picture.height, by: 6) {
      for color in 0..<8 {
        var row = [UInt8](repeating: 63, count: picture.width)
        for bit in 0..<min(6, picture.height - top) {
          for x in 0..<picture.width where Int(picture.rgba[((top + bit) * picture.width + x) * 4]) >> 5 == color {
            row[x] += 1 << UInt8(bit)
          }
        }
        output += "#\(color)" + String(decoding: row, as: UTF8.self) + "$"
      }
      output += "-"
    }
    return output + Self.end
  }
}
