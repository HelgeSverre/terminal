#if os(WASI)
import TerminalInterop

/// Minimal pure-Swift `Data` shim for WebAssembly (`os(WASI)`).
///
/// Importing `FoundationEssentials` on WASI pulls ~6.6 MB of transitive
/// libraries (`libFoundationEssentials.a`, `libswift_RegexParser.a`,
/// `lib_FoundationCollections.a`, `libswift_StringProcessing.a`,
/// `libswift_Concurrency.a`, `libswiftObservation.a`) into `TerminalWasm.wasm`
/// just for byte buffers and UUIDs. On Darwin/Linux/iOS this file is compiled
/// out completely and standard `Foundation.Data` / `Foundation.UUID` are used.
public struct Data: RandomAccessCollection, MutableCollection, RangeReplaceableCollection,
                    Equatable, Hashable, Sendable, Codable {
  public typealias Element = UInt8
  public typealias Index = Int
  public typealias SubSequence = Data

  private var storage: ArraySlice<UInt8>

  public init() {
    storage = ArraySlice()
  }

  public init(count: Int) {
    storage = ArraySlice(repeating: 0, count: Swift.max(0, count))
  }

  public init(capacity: Int) {
    var array: [UInt8] = []
    array.reserveCapacity(Swift.max(0, capacity))
    storage = ArraySlice(array)
  }

  public init<S: Sequence>(_ elements: S) where S.Element == UInt8 {
    storage = ArraySlice(elements)
  }

  public init(bytes: UnsafeRawPointer, count: Int) {
    guard count > 0 else {
      storage = ArraySlice()
      return
    }
    let ptr = bytes.assumingMemoryBound(to: UInt8.self)
    storage = ArraySlice(UnsafeBufferPointer(start: ptr, count: count))
  }

  private init(slice: ArraySlice<UInt8>) {
    storage = slice
  }

  public var startIndex: Int { storage.startIndex }
  public var endIndex: Int { storage.endIndex }
  public var count: Int { storage.count }
  public var isEmpty: Bool { storage.isEmpty }

  public subscript(position: Int) -> UInt8 {
    get { storage[position] }
    set { storage[position] = newValue }
  }

  public subscript(bounds: Range<Int>) -> Data {
    get { Data(slice: storage[bounds]) }
    set { storage.replaceSubrange(bounds, with: newValue.storage) }
  }

  public mutating func replaceSubrange<C: Collection>(
    _ subrange: Range<Int>, with newElements: C
  ) where C.Element == UInt8 {
    storage.replaceSubrange(subrange, with: newElements)
  }

  public mutating func reserveCapacity(_ minimumCapacity: Int) {
    storage.reserveCapacity(minimumCapacity)
  }

  public mutating func removeAll(keepingCapacity keepCapacity: Bool = false) {
    storage.removeAll(keepingCapacity: keepCapacity)
  }

  public mutating func append(_ newElement: UInt8) {
    storage.append(newElement)
  }

  public mutating func append(_ other: Data) {
    storage.append(contentsOf: other.storage)
  }

  public mutating func append<S: Sequence>(contentsOf newElements: S) where S.Element == UInt8 {
    storage.append(contentsOf: newElements)
  }

  public func subdata(in range: Range<Int>) -> Data {
    Data(storage[range])
  }

  public static func + (lhs: Data, rhs: Data) -> Data {
    var out = Data(capacity: lhs.count + rhs.count)
    out.storage.append(contentsOf: lhs.storage)
    out.storage.append(contentsOf: rhs.storage)
    return out
  }

  public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
    try storage.withUnsafeBytes(body)
  }

  public mutating func withUnsafeMutableBytes<R>(
    _ body: (UnsafeMutableRawBufferPointer) throws -> R
  ) rethrows -> R {
    try storage.withUnsafeMutableBytes(body)
  }

  public static func == (lhs: Data, rhs: Data) -> Bool {
    lhs.storage.count == rhs.storage.count && lhs.storage.elementsEqual(rhs.storage)
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(storage.count)
    storage.withUnsafeBytes { hasher.combine(bytes: $0) }
  }

  // MARK: - Base64

  public struct Base64DecodingOptions: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let ignoreUnknownCharacters = Base64DecodingOptions(rawValue: 1 << 0)
  }

  public init?(base64Encoded string: String, options: Base64DecodingOptions = []) {
    guard let decoded = Self.decodeBase64(Array(string.utf8), ignoreUnknown: options.contains(.ignoreUnknownCharacters)) else {
      return nil
    }
    self.storage = ArraySlice(decoded)
  }

  public init?(base64Encoded data: Data, options: Base64DecodingOptions = []) {
    let decoded = data.withUnsafeBytes { raw -> [UInt8]? in
      let buf = raw.bindMemory(to: UInt8.self)
      return Self.decodeBase64(buf, ignoreUnknown: options.contains(.ignoreUnknownCharacters))
    }
    guard let decoded else { return nil }
    self.storage = ArraySlice(decoded)
  }

  public func base64EncodedString() -> String {
    guard !isEmpty else { return "" }
    let alphabet: [UInt8] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
    let outLen = ((count + 2) / 3) * 4
    var out: [UInt8] = []
    out.reserveCapacity(outLen)
    withUnsafeBytes { raw in
      let src = raw.bindMemory(to: UInt8.self)
      var i = 0
      while i + 3 <= src.count {
        let b0 = src[i], b1 = src[i + 1], b2 = src[i + 2]
        out.append(alphabet[Int(b0 >> 2)])
        out.append(alphabet[Int(((b0 & 0x03) << 4) | (b1 >> 4))])
        out.append(alphabet[Int(((b1 & 0x0F) << 2) | (b2 >> 6))])
        out.append(alphabet[Int(b2 & 0x3F)])
        i += 3
      }
      let rem = src.count - i
      if rem == 1 {
        let b0 = src[i]
        out.append(alphabet[Int(b0 >> 2)])
        out.append(alphabet[Int((b0 & 0x03) << 4)])
        out.append(0x3D)
        out.append(0x3D)
      } else if rem == 2 {
        let b0 = src[i], b1 = src[i + 1]
        out.append(alphabet[Int(b0 >> 2)])
        out.append(alphabet[Int(((b0 & 0x03) << 4) | (b1 >> 4))])
        out.append(alphabet[Int((b1 & 0x0F) << 2)])
        out.append(0x3D)
      }
    }
    return String(decoding: out, as: UTF8.self)
  }

  private static func base64Val(_ b: UInt8) -> UInt8 {
    if b >= 65 && b <= 90 { return b &- 65 }
    if b >= 97 && b <= 122 { return b &- 71 }
    if b >= 48 && b <= 57 { return b &+ 4 }
    if b == 43 { return 62 }
    if b == 47 { return 63 }
    return 0xFF
  }

  private static func decodeBase64<C: Collection>(
    _ bytes: C, ignoreUnknown: Bool
  ) -> [UInt8]? where C.Element == UInt8 {
    if bytes.isEmpty { return [] }
    var out: [UInt8] = []
    out.reserveCapacity((bytes.count / 4) * 3)
    var q0: UInt8 = 0, q1: UInt8 = 0, q2: UInt8 = 0, q3: UInt8 = 0
    var qLen = 0
    var sawPadding = false
    for b in bytes {
      if b == 0x3D { // '='
        if qLen < 2 { return nil }
        sawPadding = true
        if qLen == 2 { q2 = 0xFE; qLen = 3 }
        else if qLen == 3 {
          q3 = 0xFE
          out.append((q0 << 2) | (q1 >> 4))
          if q2 != 0xFE { out.append((q1 << 4) | (q2 >> 2)) }
          qLen = 0
        }
        continue
      }
      let v = base64Val(b)
      if v == 0xFF {
        if ignoreUnknown { continue }
        return nil
      }
      if sawPadding { return nil }
      switch qLen {
      case 0: q0 = v; qLen = 1
      case 1: q1 = v; qLen = 2
      case 2: q2 = v; qLen = 3
      default:
        q3 = v
        out.append((q0 << 2) | (q1 >> 4))
        out.append((q1 << 4) | (q2 >> 2))
        out.append((q2 << 6) | q3)
        qLen = 0
      }
    }
    if qLen != 0 { return nil }
    return out
  }

  // MARK: - Codable

  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let str = try container.decode(String.self)
    guard let decoded = Data(base64Encoded: str) else {
      throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid base64 Data")
    }
    self = decoded
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(base64EncodedString())
  }
}

/// Minimal RFC 4122 v4 `UUID` shim for WebAssembly (`os(WASI)`).
public struct UUID: Equatable, Hashable, Sendable, Codable {
  private var hi: UInt64
  private var lo: UInt64

  public init() {
    var pair: (UInt64, UInt64) = (0, 0)
    withUnsafeMutableBytes(of: &pair) { buf in
      helge_terminal_wasi_random_bytes(buf.baseAddress, buf.count)
    }
    // Set version 4 and RFC 4122 variant bits.
    hi = (pair.0 & 0xFFFF_FFFF_FFFF_0FFF) | 0x0000_0000_0000_4000
    lo = (pair.1 & 0x3FFF_FFFF_FFFF_FFFF) | 0x8000_0000_0000_0000
  }

  public var uuidString: String {
    let hex: [UInt8] = Array("0123456789ABCDEF".utf8)
    var out: [UInt8] = []
    out.reserveCapacity(36)
    func emit(_ value: UInt64, nibbles: Int) {
      for i in stride(from: nibbles - 1, through: 0, by: -1) {
        out.append(hex[Int((value >> (i * 4)) & 0xF)])
      }
    }
    emit(hi >> 32, nibbles: 8); out.append(0x2D)
    emit(hi >> 16, nibbles: 4); out.append(0x2D)
    emit(hi, nibbles: 4); out.append(0x2D)
    emit(lo >> 48, nibbles: 4); out.append(0x2D)
    emit(lo, nibbles: 12)
    return String(decoding: out, as: UTF8.self)
  }
}

public extension String {
  enum Encoding: Sendable {
    case utf8
  }

  init?(data: Data, encoding: Encoding) {
    switch encoding {
    case .utf8:
      guard let s = data.withUnsafeBytes({ raw in
        String(validating: raw.bindMemory(to: UInt8.self), as: UTF8.self)
      }) else { return nil }
      self = s
    }
  }

  init?<S: Sequence>(bytes: S, encoding: Encoding) where S.Element == UInt8 {
    switch encoding {
    case .utf8:
      let arr = Array(bytes)
      guard let s = String(validating: arr, as: UTF8.self) else { return nil }
      self = s
    }
  }
}
#endif
