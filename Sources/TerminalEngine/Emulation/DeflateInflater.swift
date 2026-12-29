#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Bounded pure-Swift RFC 1951 raw DEFLATE inflater used on targets without
/// Apple's `Compression` framework (such as WebAssembly/WASI).
enum DeflateInflater {
  enum Error: Swift.Error { case invalid, limitExceeded }

  private struct BitReader {
    let base: UnsafePointer<UInt8>
    let count: Int
    var byteIndex = 0
    var bitBuffer: UInt32 = 0
    var bitCount = 0

    mutating func readBits(_ n: Int) throws -> Int {
      while bitCount < n {
        guard byteIndex < count else { throw Error.invalid }
        bitBuffer |= UInt32(base[byteIndex]) << bitCount
        byteIndex += 1
        bitCount += 8
      }
      let mask: UInt32 = (1 << n) - 1
      let result = Int(bitBuffer & mask)
      bitBuffer >>= n
      bitCount -= n
      return result
    }

    mutating func alignToByte() {
      bitBuffer = 0
      bitCount = 0
    }

    mutating func readUInt16LE() throws -> Int {
      guard byteIndex + 2 <= count else { throw Error.invalid }
      let value = Int(base[byteIndex]) | (Int(base[byteIndex + 1]) << 8)
      byteIndex += 2
      return value
    }
  }

  private struct HuffmanTree {
    var counts: [Int]
    var symbols: [Int]

    init(lengths: [Int], count symbolCount: Int) throws {
      var counts = [Int](repeating: 0, count: 16)
      for i in 0..<symbolCount {
        let len = lengths[i]
        guard len >= 0 && len <= 15 else { throw Error.invalid }
        counts[len] += 1
      }
      if counts[0] == symbolCount {
        self.counts = counts
        self.symbols = []
        return
      }
      var left = 1
      for len in 1...15 {
        left <<= 1
        left -= counts[len]
        if left < 0 { throw Error.invalid }
      }
      var offsets = [Int](repeating: 0, count: 16)
      for len in 1..<15 {
        offsets[len + 1] = offsets[len] + counts[len]
      }
      var symbols = [Int](repeating: 0, count: symbolCount)
      for sym in 0..<symbolCount {
        let len = lengths[sym]
        if len != 0 {
          symbols[offsets[len]] = sym
          offsets[len] += 1
        }
      }
      self.counts = counts
      self.symbols = symbols
    }

    func decode(from reader: inout BitReader) throws -> Int {
      var code = 0
      var first = 0
      var index = 0
      for len in 1...15 {
        code |= try reader.readBits(1)
        let count = counts[len]
        if code - count < first {
          return symbols[index + (code - first)]
        }
        index += count
        first += count
        first <<= 1
        code <<= 1
      }
      throw Error.invalid
    }
  }

  private static let lengthBase: [Int] = [
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
    35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
  ]
  private static let lengthExtra: [Int] = [
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
    3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
  ]
  private static let distanceBase: [Int] = [
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
    257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
  ]
  private static let distanceExtra: [Int] = [
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
    7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
  ]
  private static let codeLengthOrder: [Int] = [
    16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
  ]

  private static let fixedLitLenTree: HuffmanTree = {
    var lengths = [Int](repeating: 0, count: 288)
    for i in 0...143 { lengths[i] = 8 }
    for i in 144...255 { lengths[i] = 9 }
    for i in 256...279 { lengths[i] = 7 }
    for i in 280...287 { lengths[i] = 8 }
    return try! HuffmanTree(lengths: lengths, count: 288)
  }()

  private static let fixedDistTree: HuffmanTree = {
    let lengths = [Int](repeating: 5, count: 32)
    return try! HuffmanTree(lengths: lengths, count: 32)
  }()

  /// Inflates one complete RFC 1951 raw DEFLATE stream, failing if output exceeds `limit` bytes.
  static func inflateRaw(_ base: UnsafePointer<UInt8>, count: Int, limit: Int) throws -> Data {
    guard count > 0, limit > 0 else { throw Error.invalid }
    var reader = BitReader(base: base, count: count)
    var output: [UInt8] = []
    output.reserveCapacity(min(limit, max(256, count * 4)))

    var isFinal = false
    while !isFinal {
      isFinal = try reader.readBits(1) == 1
      let blockType = try reader.readBits(2)
      switch blockType {
      case 0:
        reader.alignToByte()
        let len = try reader.readUInt16LE()
        let nlen = try reader.readUInt16LE()
        guard (len ^ nlen) == 0xFFFF else { throw Error.invalid }
        guard reader.byteIndex + len <= reader.count else { throw Error.invalid }
        guard len <= limit - output.count else { throw Error.limitExceeded }
        let start = reader.byteIndex
        output.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: start), count: len))
        reader.byteIndex += len

      case 1:
        try decodeBlock(
          from: &reader, litLen: fixedLitLenTree, dist: fixedDistTree,
          output: &output, limit: limit)

      case 2:
        let hlit = try reader.readBits(5) + 257
        let hdist = try reader.readBits(5) + 1
        let hclen = try reader.readBits(4) + 4
        guard hlit <= 286, hdist <= 30 else { throw Error.invalid }
        var codeLengths = [Int](repeating: 0, count: 19)
        for i in 0..<hclen {
          codeLengths[codeLengthOrder[i]] = try reader.readBits(3)
        }
        let codeTree = try HuffmanTree(lengths: codeLengths, count: 19)
        let totalCodes = hlit + hdist
        var lengths = [Int](repeating: 0, count: totalCodes)
        var i = 0
        while i < totalCodes {
          let sym = try codeTree.decode(from: &reader)
          if sym < 16 {
            lengths[i] = sym
            i += 1
          } else {
            let repeatVal: Int
            let repeatCount: Int
            if sym == 16 {
              guard i > 0 else { throw Error.invalid }
              repeatVal = lengths[i - 1]
              repeatCount = 3 + (try reader.readBits(2))
            } else if sym == 17 {
              repeatVal = 0
              repeatCount = 3 + (try reader.readBits(3))
            } else if sym == 18 {
              repeatVal = 0
              repeatCount = 11 + (try reader.readBits(7))
            } else {
              throw Error.invalid
            }
            guard i + repeatCount <= totalCodes else { throw Error.invalid }
            for _ in 0..<repeatCount {
              lengths[i] = repeatVal
              i += 1
            }
          }
        }
        guard lengths[256] != 0 else { throw Error.invalid }
        let litLenTree = try HuffmanTree(lengths: Array(lengths[0..<hlit]), count: hlit)
        let distTree = try HuffmanTree(lengths: Array(lengths[hlit..<totalCodes]), count: hdist)
        try decodeBlock(
          from: &reader, litLen: litLenTree, dist: distTree,
          output: &output, limit: limit)

      default:
        throw Error.invalid
      }
    }
    return Data(output)
  }

  private static func decodeBlock(
    from reader: inout BitReader,
    litLen: HuffmanTree,
    dist: HuffmanTree,
    output: inout [UInt8],
    limit: Int
  ) throws {
    while true {
      let sym = try litLen.decode(from: &reader)
      if sym < 256 {
        guard output.count < limit else { throw Error.limitExceeded }
        output.append(UInt8(sym))
      } else if sym == 256 {
        return
      } else {
        let lenIndex = sym - 257
        guard lenIndex >= 0 && lenIndex < lengthBase.count else { throw Error.invalid }
        let length = lengthBase[lenIndex] + (lengthExtra[lenIndex] > 0 ? try reader.readBits(lengthExtra[lenIndex]) : 0)
        let distSym = try dist.decode(from: &reader)
        guard distSym >= 0 && distSym < distanceBase.count else { throw Error.invalid }
        let distance = distanceBase[distSym] + (distanceExtra[distSym] > 0 ? try reader.readBits(distanceExtra[distSym]) : 0)
        guard distance <= output.count else { throw Error.invalid }
        guard length <= limit - output.count else { throw Error.limitExceeded }
        let srcStart = output.count - distance
        for offset in 0..<length {
          output.append(output[srcStart + offset])
        }
      }
    }
  }
}
