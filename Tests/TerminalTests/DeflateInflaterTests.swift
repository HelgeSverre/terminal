import Compression
import Foundation
import Testing
@testable import TerminalEngine

@Suite struct DeflateInflaterTests {
  private func compressRawDeflate(_ input: Data) throws -> Data {
    var out = Data(count: max(64, input.count * 2))
    let written = out.withUnsafeMutableBytes { dst in
      input.withUnsafeBytes { src in
        compression_encode_buffer(
          dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
          src.bindMemory(to: UInt8.self).baseAddress!, src.count,
          nil, COMPRESSION_ZLIB)
      }
    }
    try #require(written > 0)
    return out.prefix(written)
  }

  private func inflate(_ rawDeflate: Data, limit: Int) throws -> Data {
    try rawDeflate.withUnsafeBytes { raw in
      try DeflateInflater.inflateRaw(raw.bindMemory(to: UInt8.self).baseAddress!, count: raw.count, limit: limit)
    }
  }

  @Test func roundTripsDynamicAndFixedHuffmanStreams() throws {
    let samples: [Data] = [
      Data("Hello, WebAssembly DEFLATE!".utf8),
      Data(repeating: 0xAB, count: 4096),
      Data((0..<16_384).map { UInt8(($0 * 37 ^ ($0 >> 3)) & 0xFF) }),
      Data((0..<8192).map { i in UInt8((i % 17) + 65) }),
    ]
    for sample in samples {
      let compressed = try compressRawDeflate(sample)
      let decoded = try inflate(compressed, limit: sample.count)
      #expect(decoded == sample)
    }
  }

  @Test func decodesStoredBlocks() throws {
    let payload = Data("Stored block payload!".utf8)
    let len = UInt16(payload.count)
    let nlen = ~len
    var stream = Data([
      0x01, // BFINAL=1, BTYPE=00 (stored)
      UInt8(len & 0xFF), UInt8(len >> 8),
      UInt8(nlen & 0xFF), UInt8(nlen >> 8),
    ])
    stream.append(payload)
    let decoded = try inflate(stream, limit: payload.count)
    #expect(decoded == payload)
  }

  @Test func rejectsOutputExceedingLimitAndMalformedStreams() throws {
    let sample = Data(repeating: 0x42, count: 512)
    let compressed = try compressRawDeflate(sample)
    #expect(throws: DeflateInflater.Error.self) {
      _ = try inflate(compressed, limit: 128)
    }
    #expect(throws: DeflateInflater.Error.self) {
      _ = try inflate(Data([0xFF, 0xFF, 0xFF]), limit: 64)
    }
  }
}
