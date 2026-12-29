#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(Compression)
import Compression
#endif

extension KittyGraphicsStore {
  static func decodeCanonicalBase64(_ encoded: Data) throws -> Data {
    let count = encoded.count
    if count == 0 { return Data() }
    let remainder = count & 3
    if remainder == 1 { throw KittyGraphicsError.invalid }
    return try encoded.withUnsafeBytes { src in
      guard let base = src.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return Data() }
      var dataLength = count
      if remainder == 0, base[count &- 1] == 0x3d {
        dataLength &-= 1
        if base[count &- 2] == 0x3d { dataLength &-= 1 }
      }
      let fullQuads = dataLength >> 2
      let tail = dataLength & 3
      let outputCount = fullQuads &* 3 &+ (tail > 0 ? tail &- 1 : 0)
      var output = Data(count: outputCount)
      let valid: Bool = output.withUnsafeMutableBytes { dst in
        guard let out = dst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
        return Self.base64Table.withUnsafeBufferPointer { table in
          guard let lut = table.baseAddress else { return false }
          var srcIndex = 0
          var dstIndex = 0
          let quadLimit = fullQuads &* 4
          var invalidMask: UInt8 = 0
          while srcIndex < quadLimit {
            let v0 = lut[Int(base[srcIndex])]
            let v1 = lut[Int(base[srcIndex &+ 1])]
            let v2 = lut[Int(base[srcIndex &+ 2])]
            let v3 = lut[Int(base[srcIndex &+ 3])]
            invalidMask |= v0 | v1 | v2 | v3
            out[dstIndex] = (v0 &<< 2) | (v1 &>> 4)
            out[dstIndex &+ 1] = (v1 &<< 4) | (v2 &>> 2)
            out[dstIndex &+ 2] = (v2 &<< 6) | v3
            srcIndex &+= 4
            dstIndex &+= 3
          }
          if invalidMask & 0xc0 != 0 { return false }
          if tail == 2 {
            let v0 = lut[Int(base[srcIndex])]
            let v1 = lut[Int(base[srcIndex &+ 1])]
            if ((v0 | v1) & 0xc0) != 0 || (v1 & 0x0f) != 0 { return false }
            out[dstIndex] = (v0 &<< 2) | (v1 &>> 4)
          } else if tail == 3 {
            let v0 = lut[Int(base[srcIndex])]
            let v1 = lut[Int(base[srcIndex &+ 1])]
            let v2 = lut[Int(base[srcIndex &+ 2])]
            if ((v0 | v1 | v2) & 0xc0) != 0 || (v2 & 0x03) != 0 { return false }
            out[dstIndex] = (v0 &<< 2) | (v1 &>> 4)
            out[dstIndex &+ 1] = (v1 &<< 4) | (v2 &>> 2)
          }
          return true
        }
      }
      guard valid else { throw KittyGraphicsError.invalid }
      return output
    }
  }


  func decode(_ values: [Character: String], bytes: Data) throws -> (width: Int, height: Int, rgba: Data, indexed: Data?, indexedAlpha: Bool) {
    let format = try number(values, "f", default: 32)
    if format == 100 {
      let payload = values["o"] == "z" ? try Self.inflate(bytes, limit: Self.maximumImageBytes) : bytes
      let decoded = try png(payload)
      return (decoded.width, decoded.height, decoded.rgba, nil, false)
    }
    let width = try number(values, "s", default: 0), height = try number(values, "v", default: 0)
    let expected = width * height * (format == 8 ? 1 : format == 16 ? 2 : format == 24 ? 3 : 4)
    guard expected > 0, expected <= Self.maximumImageBytes else { throw KittyGraphicsError.tooLarge }
    let payload = values["o"] == "z" ? try Self.inflate(bytes, limit: expected) : bytes
    guard expected == payload.count else { throw KittyGraphicsError.invalid }
    if format == 8 || format == 16 {
      let alpha = format == 16
      return (width, height, indexedRGBA(payload, alpha: alpha), payload, alpha)
    }
    if format == 32 { return (width, height, payload, nil, false) }
    var rgba = Data(capacity: width * height * 4)
    for pixel in payload.withUnsafeBytes({ Array($0.bindMemory(to: UInt8.self)) }).chunks(ofCount: 3) { rgba.append(contentsOf: [pixel[0], pixel[1], pixel[2], 255]) }
    return (width, height, rgba, nil, false)
  }
  // The declared dimensions bound output before allocating. `compression` only
  // returns success when one complete zlib stream fits that fixed buffer, so a
  // decompression bomb cannot grow memory beyond the image protocol limit.
  private static func inflate(_ input: Data, limit: Int) throws -> Data {
    guard !input.isEmpty, limit > 0, limit <= Self.maximumImageBytes else { throw KittyGraphicsError.invalid }
    // Compression.framework's ZLIB decoder consumes a raw DEFLATE stream on
    // current macOS. Kitty supplies RFC1950 (zlib) framing,
    // so validate and strip the two-byte header/four-byte Adler trailer first.
    guard input.count >= 6 else { throw KittyGraphicsError.invalid }
    let (headerValid, checksum) = input.withUnsafeBytes { raw -> (Bool, UInt32) in
      let bytes = raw.bindMemory(to: UInt8.self)
      let b0 = bytes[0], b1 = bytes[1]
      let valid = b0 & 0x0f == 8 && b0 >> 4 <= 7 && b1 & 0x20 == 0
        && ((UInt16(b0) << 8) | UInt16(b1)) % 31 == 0
      let n = bytes.count
      let trailer = (UInt32(bytes[n - 4]) << 24) | (UInt32(bytes[n - 3]) << 16)
        | (UInt32(bytes[n - 2]) << 8) | UInt32(bytes[n - 1])
      return (valid, trailer)
    }
    guard headerValid else { throw KittyGraphicsError.invalid }
    let sourceCount = input.count - 6
    guard sourceCount > 0 else { throw KittyGraphicsError.invalid }
    #if canImport(Compression)
    // Reserve one sentinel byte so the decoder can prove stream completion
    // even when the legal payload exactly fills its declared image extent.
    var output = Data(count: limit + 1)
    let count = output.withUnsafeMutableBytes { destination in
      input.withUnsafeBytes { compressed in
        compression_decode_buffer(
          destination.bindMemory(to: UInt8.self).baseAddress!, limit + 1,
          compressed.bindMemory(to: UInt8.self).baseAddress!.advanced(by: 2), sourceCount,
          nil, COMPRESSION_ZLIB)
      }
    }
    guard count > 0, count <= limit else { throw KittyGraphicsError.invalid }
    output.removeSubrange(count..<output.count)
    #else
    let output: Data
    do {
      output = try input.withUnsafeBytes { compressed in
        try DeflateInflater.inflateRaw(
          compressed.bindMemory(to: UInt8.self).baseAddress!.advanced(by: 2),
          count: sourceCount,
          limit: limit)
      }
    } catch {
      throw KittyGraphicsError.invalid
    }
    guard !output.isEmpty else { throw KittyGraphicsError.invalid }
    #endif
    let computed = output.withUnsafeBytes { raw -> UInt32 in
      let bytes = raw.bindMemory(to: UInt8.self)
      var a: UInt32 = 1, b: UInt32 = 0
      var index = 0
      let total = bytes.count
      while index < total {
        let end = min(index + 5000, total)
        while index < end {
          a &+= UInt32(bytes[index])
          b &+= a
          index += 1
        }
        a %= 65_521
        b %= 65_521
      }
      return (b << 16) | a
    }
    guard computed == checksum else { throw KittyGraphicsError.invalid }
    return output
  }

  static func decodePortablePNG(_ input: Data) -> (width: Int, height: Int, rgba: Data)? {
    fastDecodePNG(input)
  }

  private static func fastDecodePNG(_ input: Data) -> (width: Int, height: Int, rgba: Data)? {
    let count = input.count
    guard count >= 33 else { return nil }

    var width = 0
    var height = 0
    var colorType: UInt8 = 0
    var idatRanges: [Range<Int>] = []
    var totalIDATBytes = 0

    let parsed = input.withUnsafeBytes { raw -> Bool in
      let bytes = raw.bindMemory(to: UInt8.self)
      guard bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47,
            bytes[4] == 0x0D, bytes[5] == 0x0A, bytes[6] == 0x1A, bytes[7] == 0x0A else {
        return false
      }
      var offset = 8
      var seenIHDR = false
      var seenIDAT = false
      var finishedIDAT = false
      var seenIEND = false

      while offset < count {
        guard count - offset >= 12 else { return false }
        let lengthU32 = (UInt32(bytes[offset]) << 24)
          | (UInt32(bytes[offset + 1]) << 16)
          | (UInt32(bytes[offset + 2]) << 8)
          | UInt32(bytes[offset + 3])
        guard lengthU32 <= 0x7FFF_FFFF else { return false }
        let length = Int(lengthU32)
        guard length <= count - offset - 12 else { return false }

        let typeOffset = offset + 4
        let dataStart = offset + 8
        let dataEnd = dataStart + length
        let chunkEnd = dataEnd + 4

        var crc = UInt32.max
        for i in typeOffset..<dataEnd {
          crc = Self.pngCRCTable[Int((crc ^ UInt32(bytes[i])) & 0xFF)] ^ (crc >> 8)
        }
        let expectedCRC = (UInt32(bytes[dataEnd]) << 24)
          | (UInt32(bytes[dataEnd + 1]) << 16)
          | (UInt32(bytes[dataEnd + 2]) << 8)
          | UInt32(bytes[dataEnd + 3])
        guard (crc ^ UInt32.max) == expectedCRC else { return false }

        let chunkType = (UInt32(bytes[typeOffset]) << 24)
          | (UInt32(bytes[typeOffset + 1]) << 16)
          | (UInt32(bytes[typeOffset + 2]) << 8)
          | UInt32(bytes[typeOffset + 3])

        if !seenIHDR {
          guard chunkType == 0x4948_4452, length == 13 else { return false } // IHDR
          let w = (UInt32(bytes[dataStart]) << 24)
            | (UInt32(bytes[dataStart + 1]) << 16)
            | (UInt32(bytes[dataStart + 2]) << 8)
            | UInt32(bytes[dataStart + 3])
          let h = (UInt32(bytes[dataStart + 4]) << 24)
            | (UInt32(bytes[dataStart + 5]) << 16)
            | (UInt32(bytes[dataStart + 6]) << 8)
            | UInt32(bytes[dataStart + 7])
          guard w > 0, h > 0,
                w <= UInt32(Self.maximumImageDimension),
                h <= UInt32(Self.maximumImageDimension) else { return false }
          let iw = Int(w), ih = Int(h)
          guard iw * ih * 4 <= Self.maximumImageBytes else { return false }
          let bitDepth = bytes[dataStart + 8]
          let cType = bytes[dataStart + 9]
          let compression = bytes[dataStart + 10]
          let filter = bytes[dataStart + 11]
          let interlace = bytes[dataStart + 12]
          guard bitDepth == 8, cType == 2 || cType == 6,
                compression == 0, filter == 0, interlace == 0 else { return false }
          width = iw
          height = ih
          colorType = cType
          seenIHDR = true
        } else {
          switch chunkType {
          case 0x4944_4154: // IDAT
            guard !finishedIDAT else { return false }
            seenIDAT = true
            if length > 0 {
              idatRanges.append(dataStart..<dataEnd)
              totalIDATBytes += length
            }
          case 0x4945_4E44: // IEND
            guard length == 0, chunkEnd == count else { return false }
            seenIEND = true
          case 0x7452_4E53, // tRNS
               0x6943_4350, // iCCP
               0x6741_4D41, // gAMA
               0x6348_524D, // cHRM
               0x504C_5445, // PLTE
               0x4948_4452: // duplicate IHDR
            return false
          default:
            // Any unknown critical chunk (bit 5 of first byte is 0) falls back.
            guard (chunkType & 0x2000_0000) != 0 else { return false }
            if seenIDAT { finishedIDAT = true }
          }
        }
        offset = chunkEnd
      }
      return seenIHDR && seenIEND && !idatRanges.isEmpty
    }
    guard parsed else { return nil }

    let compressed: Data
    if idatRanges.count == 1 {
      let range = idatRanges[0]
      let base = input.startIndex
      compressed = input[(base + range.lowerBound)..<(base + range.upperBound)]
    } else {
      var combined = Data(capacity: totalIDATBytes)
      let base = input.startIndex
      for range in idatRanges {
        combined.append(input[(base + range.lowerBound)..<(base + range.upperBound)])
      }
      compressed = combined
    }

    let bpp = colorType == 6 ? 4 : 3
    let rowBytes = width * bpp
    let stride = 1 + rowBytes
    let expected = height * stride
    guard expected <= Self.maximumImageBytes,
          let inflated = try? inflate(compressed, limit: expected),
          inflated.count == expected else { return nil }

    @inline(__always)
    func paeth(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt8 {
      let ia = Int(a), ib = Int(b), ic = Int(c)
      let p = ia + ib - ic
      let pa = abs(p - ia)
      let pb = abs(p - ib)
      let pc = abs(p - ic)
      if pa <= pb && pa <= pc { return a }
      if pb <= pc { return b }
      return c
    }

    @inline(__always)
    func unfilterScanline(
      filterType: UInt8,
      raw: UnsafePointer<UInt8>,
      prev: UnsafePointer<UInt8>?,
      curr: UnsafeMutablePointer<UInt8>,
      rowBytes: Int,
      bpp: Int
    ) -> Bool {
      switch filterType {
      case 0:
        curr.update(from: raw, count: rowBytes)
      case 1:
        for x in 0..<bpp { curr[x] = raw[x] }
        for x in bpp..<rowBytes { curr[x] = raw[x] &+ curr[x - bpp] }
      case 2:
        if let prev {
          for x in 0..<rowBytes { curr[x] = raw[x] &+ prev[x] }
        } else {
          curr.update(from: raw, count: rowBytes)
        }
      case 3:
        if let prev {
          for x in 0..<bpp { curr[x] = raw[x] &+ (prev[x] >> 1) }
          for x in bpp..<rowBytes { curr[x] = raw[x] &+ UInt8((Int(curr[x - bpp]) + Int(prev[x])) >> 1) }
        } else {
          for x in 0..<bpp { curr[x] = raw[x] }
          for x in bpp..<rowBytes { curr[x] = raw[x] &+ (curr[x - bpp] >> 1) }
        }
      case 4:
        if let prev {
          for x in 0..<bpp { curr[x] = raw[x] &+ prev[x] }
          for x in bpp..<rowBytes { curr[x] = raw[x] &+ paeth(curr[x - bpp], prev[x], prev[x - bpp]) }
        } else {
          for x in 0..<bpp { curr[x] = raw[x] }
          for x in bpp..<rowBytes { curr[x] = raw[x] &+ curr[x - bpp] }
        }
      default:
        return false
      }
      return true
    }

    var rgba = Data(count: width * height * 4)
    let ok = rgba.withUnsafeMutableBytes { dstRaw -> Bool in
      inflated.withUnsafeBytes { srcRaw -> Bool in
        guard let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress,
              let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return false }
        if colorType == 6 {
          for y in 0..<height {
            let srcRow = srcBase.advanced(by: y * stride)
            let currRow = dstBase.advanced(by: y * rowBytes)
            let prevRow: UnsafePointer<UInt8>? = y > 0 ? UnsafePointer(dstBase.advanced(by: (y - 1) * rowBytes)) : nil
            guard unfilterScanline(
              filterType: srcRow[0],
              raw: srcRow.advanced(by: 1),
              prev: prevRow,
              curr: currRow,
              rowBytes: rowBytes,
              bpp: 4
            ) else { return false }
          }
          return true
        } else {
          var scratch = [UInt8](repeating: 0, count: rowBytes * 2)
          return scratch.withUnsafeMutableBufferPointer { scratchBuf -> Bool in
            guard let scratchBase = scratchBuf.baseAddress else { return false }
            let dstStride = width * 4
            for y in 0..<height {
              let srcRow = srcBase.advanced(by: y * stride)
              let currOffset = (y & 1) * rowBytes
              let prevOffset = ((y + 1) & 1) * rowBytes
              let currRow = scratchBase.advanced(by: currOffset)
              let prevRow: UnsafePointer<UInt8>? = y > 0 ? UnsafePointer(scratchBase.advanced(by: prevOffset)) : nil
              guard unfilterScanline(
                filterType: srcRow[0],
                raw: srcRow.advanced(by: 1),
                prev: prevRow,
                curr: currRow,
                rowBytes: rowBytes,
                bpp: 3
              ) else { return false }
              let dstRow = dstBase.advanced(by: y * dstStride)
              var s = 0
              var d = 0
              for _ in 0..<width {
                dstRow[d] = currRow[s]
                dstRow[d + 1] = currRow[s + 1]
                dstRow[d + 2] = currRow[s + 2]
                dstRow[d + 3] = 255
                s += 3
                d += 4
              }
            }
            return true
          }
        }
      }
    }
    guard ok else { return nil }
    return (width, height, rgba)
  }

  private func png(_ bytes: Data) throws -> (width: Int, height: Int, rgba: Data) {
    if let fast = Self.fastDecodePNG(bytes) { return fast }
    #if canImport(CoreGraphics) && canImport(ImageIO)
    guard bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]), bytes.count >= 33 else { throw KittyGraphicsError.invalid }
    // ImageIO erases RGB behind a tRNS color key. Remove only that chunk from
    // its input, then apply the original key/palette alpha to decoded samples.
    var decodedInput = Data(bytes.prefix(8))
    var transparency: [UInt8]?
    var offset = 8
    while offset < bytes.count {
      guard bytes.count - offset >= 12 else { throw KittyGraphicsError.invalid }
      let size = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
      guard size <= bytes.count - offset - 12 else { throw KittyGraphicsError.invalid }
      let end = offset + size + 12
      var crc = UInt32.max
      for byte in bytes[(offset + 4)..<(end - 4)] { crc = Self.pngCRCTable[Int((crc ^ UInt32(byte)) & 255)] ^ (crc >> 8) }
      let expectedCRC = bytes[(end - 4)..<end].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
      guard crc ^ UInt32.max == expectedCRC else { throw KittyGraphicsError.invalid }
      let kind = bytes[(offset + 4)..<(offset + 8)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
      if kind == 0x74524e53 { // tRNS
        guard transparency == nil else { throw KittyGraphicsError.invalid }
        transparency = Array(bytes[(offset + 8)..<(end - 4)])
      } else if ![0x69434350, 0x74455874, 0x7a545874, 0x69545874].contains(kind) {
        // Match the oracle's ignored iCCP/text metadata. In particular, never
        // ask ImageIO to inflate a profile or compressed text outside the
        // bounded pixel decoding operation.
        decodedInput.append(bytes[offset..<end])
      }
      offset = end
    }
    guard let source = CGImageSourceCreateWithData(decodedInput as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
          let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
          let height = properties[kCGImagePropertyPixelHeight as String] as? Int else { throw KittyGraphicsError.invalid }
    guard width > 0, height > 0, width <= Self.maximumImageDimension, height <= Self.maximumImageDimension,
          width * height * 4 <= Self.maximumImageBytes else { throw KittyGraphicsError.tooLarge }
    guard let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
          let color = image.colorSpace, let provider = image.dataProvider?.data else { throw KittyGraphicsError.invalid }
    // Copy decoded samples. CGContext rendering premultiplies alpha and
    // color-converts, destroying the protocol's exact RGBA values.
    let pixels = provider as Data
    let bits = image.bitsPerComponent
    guard [1, 2, 4, 8, 16].contains(bits), image.bytesPerRow * height <= pixels.count else { throw KittyGraphicsError.invalid }
    let components = image.bitsPerPixel / bits
    let table = color.colorTable ?? []
    func rawSample(_ row: Int, _ column: Int, _ component: Int) -> Int {
      let bit = (column * components + component) * bits
      let offset = row * image.bytesPerRow + bit / 8
      if bits == 16 {
        let little = image.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue == CGBitmapInfo.byteOrder16Little.rawValue
        return Int(pixels[offset + (little ? 1 : 0)]) << 8 | Int(pixels[offset + (little ? 0 : 1)])
      }
      if bits == 8 { return Int(pixels[offset]) }
      let mask = (1 << bits) - 1
      return (Int(pixels[offset]) >> (8 - bits - bit % 8)) & mask
    }
    func sample(_ row: Int, _ column: Int, _ component: Int) -> UInt8 {
      let value = rawSample(row, column, component)
      if bits == 16 { return UInt8(value >> 8) }
      return bits == 8 || color.model == .indexed ? UInt8(value) : UInt8(value * 255 / ((1 << bits) - 1))
    }
    var rgba = Data(capacity: width * height * 4)
    for row in 0..<height { for column in 0..<width {
      let alphaFirst = image.alphaInfo == .first || image.alphaInfo == .noneSkipFirst
      let start = alphaFirst ? 1 : 0
      var alpha: UInt8 = image.alphaInfo == .first ? sample(row, column, 0)
        : image.alphaInfo == .last ? sample(row, column, components - 1) : 255
      if let transparency {
        switch bytes[25] {
        case 0:
          guard transparency.count == 2 else { throw KittyGraphicsError.invalid }
          let key = Int(transparency[0]) << 8 | Int(transparency[1])
          if rawSample(row, column, start) == key { alpha = 0 }
        case 2:
          guard transparency.count == 6 else { throw KittyGraphicsError.invalid }
          if (0..<3).allSatisfy({ rawSample(row, column, start + $0) == Int(transparency[$0 * 2]) << 8 | Int(transparency[$0 * 2 + 1]) }) { alpha = 0 }
        case 3:
          let index = rawSample(row, column, 0)
          alpha = index < transparency.count ? transparency[index] : 255
        default: throw KittyGraphicsError.invalid
        }
      }
      switch color.model {
      case .rgb:
        guard components >= start + 3 else { throw KittyGraphicsError.invalid }
        rgba.append(contentsOf: [sample(row, column, start), sample(row, column, start + 1), sample(row, column, start + 2), alpha])
      case .monochrome:
        let gray = sample(row, column, start); rgba.append(contentsOf: [gray, gray, gray, alpha])
      case .indexed:
        let stride = color.baseColorSpace?.numberOfComponents ?? 3
        let index = Int(sample(row, column, 0)) * stride
        guard index + stride <= table.count, stride == 1 || stride == 3 else { throw KittyGraphicsError.invalid }
        rgba.append(contentsOf: stride == 1 ? [table[index], table[index], table[index], alpha] : [table[index], table[index + 1], table[index + 2], alpha])
      default: throw KittyGraphicsError.invalid
      }
    }}
    return (width, height, rgba)
    #else
    throw KittyGraphicsError.invalid
    #endif
  }
}

private extension Array {
  func chunks(ofCount size: Int) -> [[Element]] {
    stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min(count, $0 + size)]) }
  }
}
