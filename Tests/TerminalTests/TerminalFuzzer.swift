import Foundation
import TerminalInterop
#if !FUZZ_PROGRAM
@testable import TerminalEngine
#endif

/// A fuzzer for the emulator: seeded, so every case can be made again from
/// its seed. Each case is a terminal of a random size and a list of steps:
/// byte streams built from the escape-code grammar (with random damage),
/// resizes and snapshots. After every step the emulator's invariants must
/// hold and a step must finish in bounded work.
///
/// The test suite runs a few thousand cases; `just fuzz` runs it for as long
/// as asked, with sanitizers. Both use this file.
enum TerminalFuzzer {
  struct Random {
    var state: UInt64
    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return z ^ (z >> 31)
    }
    mutating func below(_ n: Int) -> Int { n <= 1 ? 0 : Int(next() % UInt64(n)) }
    mutating func chance(_ percent: Int) -> Bool { below(100) < percent }
    mutating func pick<T>(_ items: [T]) -> T { items[below(items.count)] }
  }

  enum Step {
    case bytes([UInt8])
    case resize(columns: Int, rows: Int, cellWidth: Int, cellHeight: Int)
    case snapshot(scroll: Int?)
    case setHistory(Int)
  }
  struct Case {
    let seed: UInt64
    let columns: Int
    let rows: Int
    let steps: [Step]
    var bytes: Int { steps.reduce(0) { if case .bytes(let b) = $1 { return $0 + b.count }; return $0 } }
  }

  /// Whether a seed enables host-provided capabilities (notifications, pointer
  /// shapes, glyph coverage). Enabled on most seeds so those parsers run in
  /// full, and left off on 1-in-8 seeds so disabled-host early returns and
  /// invariants are fuzzed too.
  static func hostCapabilitiesEnabled(forSeed seed: UInt64) -> Bool {
    (seed & 7) != 0
  }

  // MARK: Generating

  private static let finals: [UInt8] = Array("@ABCDEFGHIJKLMPSTXZ`abcdefghilmnpqrstuxyz{|}~".utf8)
  private static let privateModes = [1, 3, 5, 6, 7, 12, 25, 45, 47, 66, 67, 69, 80, 1000, 1002, 1003, 1004, 1005, 1006,
                                     1015, 1016, 1047, 1048, 1049, 1070, 2004, 2026, 2027, 2031, 2048, 5522, 8452]
  private static let words = ["hello", "ls -la", "❯", "猫", "👩🏽‍💻", "🇳🇴", "e\u{301}", "\u{200D}", "\u{FE0F}", "क्ष",
                              "\u{10EEEE}\u{305}\u{30D}", "\t", "      ", "──┼──", "▀▄█", "\u{0}", "\u{7F}"]
  private static let scaledTokens = ["A", "B", "ab", "界", "猫", "e\u{301}", "🐈", " ", "hi"]
  private static let hostPointerShapes: Set<String> = [
    "default", "text", "vertical-text", "pointer", "crosshair", "grab", "grabbing",
    "not-allowed", "no-drop", "copy", "alias",
    "ew-resize", "e-resize", "w-resize", "ns-resize", "n-resize", "s-resize",
    "zoom-in", "zoom-out", "nw-resize", "ne-resize", "sw-resize", "se-resize",
    "nwse-resize", "nesw-resize",
  ]
  private static let pointerShapeNames = [
    "default", "text", "vertical-text", "pointer", "crosshair", "grab", "grabbing",
    "not-allowed", "no-drop", "copy", "alias",
    "ew-resize", "e-resize", "w-resize", "ns-resize", "n-resize", "s-resize",
    "zoom-in", "zoom-out", "nw-resize", "ne-resize", "sw-resize", "se-resize",
    "nwse-resize", "nesw-resize",
    "no-such", "wait", "progress", "move", "cell", "",
  ]
  private static let mimeTypes = [
    "text/plain", "text/html", "text/uri-list", "image/png",
    "application/octet-stream", "text/x-note", "text/markdown", "application/json",
  ]
  private static let notificationIDs = ["n0", "n1", "n2", "n3", "n4", "build-7", "a.b_c+d", "0", "", "bad id", "bad/id"]
  // Valid 1x1 red RGBA PNG (70 bytes), so inline image and f=100 decode paths run.
  private static let minimalPNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="
  private static let kittyOptionTable: [(key: String, values: [String])] = [
    ("C", ["1", "0"]),
    ("U", ["1", "0"]),
    ("d", ["a", "A", "i", "I", "c", "C", "p", "P", "q", "Q", "x", "X", "y", "Y", "z", "Z", "r", "R", "n", "N", "f", "F"]),
    ("f", ["8", "16", "24", "32", "100", "7"]),
    ("m", ["0", "1"]),
    ("o", ["z", "y"]),
    ("q", ["0", "1", "2"]),
    ("t", ["d", "f", "t", "s"]),
  ]
  private static let hostGlyphCoverage: @Sendable (UInt32) -> Bool = { scalar in
    (0x20...0x7E).contains(scalar) || scalar == 0x2500 || scalar == 0x25A1 || scalar == 0xE0B0
      || ((0x4E00...0x9FFF).contains(scalar) && (scalar & 3) == 0)
  }

  private static func number(_ random: inout Random) -> String {
    switch random.below(10) {
    case 0: return ""
    case 1: return String(random.pick([0, 65535, 65536, 99_999_999, 4_294_967_296]))
    case 2: return String(random.below(10_000))
    default: return String(random.below(300))
    }
  }
  private static func csi(_ random: inout Random) -> String {
    var text = "\u{1b}["
    if random.chance(30) { text += random.pick(["?", ">", "<", "="]) }
    let count = random.chance(5) ? random.below(40) : random.below(5)
    text += (0..<count).map { _ in number(&random) }.joined(separator: random.chance(10) ? ":" : ";")
    if random.chance(10) { text += random.pick([" ", "!", "\"", "$", "'", "*", "#"]) }
    text += String(UnicodeScalar(random.chance(90) ? random.pick(finals) : UInt8(0x40 + random.below(0x3f))))
    return text
  }
  private static func terminator(_ random: inout Random) -> String {
    random.pick(["\u{7}", "\u{1b}\\", "\u{1b}\\", "\u{18}", "", "\u{1b}["])
  }
  private static func cleanOSCTerminator(_ random: inout Random) -> String {
    random.chance(85) ? random.pick(["\u{7}", "\u{1b}\\"]) : terminator(&random)
  }
  private static func cleanAPCTerminator(_ random: inout Random) -> String {
    random.chance(85) ? "\u{1b}\\" : terminator(&random)
  }
  private static func base64(_ random: inout Random, bytes: Int) -> String {
    Data((0..<bytes).map { _ in UInt8(truncatingIfNeeded: random.next()) }).base64EncodedString()
  }
  private static func b64(_ text: String) -> String {
    Data(text.utf8).base64EncodedString()
  }

  private static func osc66(_ random: inout Random) -> String {
    switch random.below(3) {
    case 0:
      // Coherent partial block (x, y, c, r) with optional adjacent continuation or in-place redraw.
      let scale = random.chance(80) ? 1 + random.below(4) : 1 + random.below(7)
      let width = random.chance(80) ? 1 + random.below(4) : 1 + random.below(7)
      let blockWidth = scale * width
      let partX = random.below(blockWidth)
      let partY = random.below(scale)
      let partColumns = random.chance(25) ? 0 : 1 + random.below(blockWidth - partX)
      let partRows = random.chance(25) ? 0 : 1 + random.below(scale - partY)
      var keys = ["s=\(scale)", "w=\(width)"]
      if random.chance(30) {
        let denominator = 1 + random.below(8)
        let numerator = random.below(denominator + 2)
        keys.append("n=\(numerator)")
        keys.append("d=\(denominator)")
        keys.append("v=\(random.below(3))")
        keys.append("h=\(random.below(3))")
      }
      keys.append("x=\(partX)")
      keys.append("y=\(partY)")
      keys.append("c=\(partColumns)")
      keys.append("r=\(partRows)")
      let token = random.pick(scaledTokens)
      var result = "\u{1b}]66;\(keys.joined(separator: ":"));\(token)" + cleanOSCTerminator(&random)
      // Adjacent horizontal/vertical parts or in-place styled redraw exercise merge & erase paths.
      if random.chance(35) {
        let drawnColumns = partColumns == 0 ? blockWidth - partX : partColumns
        let drawnRows = partRows == 0 ? scale - partY : partRows
        let secondToken = random.chance(70) ? token : random.pick(scaledTokens)
        if partX + drawnColumns < blockWidth && random.chance(50) {
          let nextX = partX + drawnColumns
          let nextC = 1 + random.below(blockWidth - nextX)
          result += "\u{1b}]66;s=\(scale):w=\(width):x=\(nextX):y=\(partY):c=\(nextC):r=\(drawnRows);\(secondToken)" + cleanOSCTerminator(&random)
        } else if partY + drawnRows < scale {
          let nextY = partY + drawnRows
          let nextR = 1 + random.below(scale - nextY)
          result += "\r\n\u{1b}]66;s=\(scale):w=\(width):x=\(partX):y=\(nextY):c=\(drawnColumns):r=\(nextR);\(secondToken)" + cleanOSCTerminator(&random)
        } else {
          result += "\u{1b}[1m\u{1b}[\(drawnColumns)D\u{1b}]66;s=\(scale):w=\(width):x=\(partX):y=\(partY):c=\(drawnColumns):r=\(drawnRows);\(secondToken)" + cleanOSCTerminator(&random) + "\u{1b}[m"
        }
      }
      if random.chance(15) { result += "\u{301}" }
      return result
    case 1:
      // Full block: scale, width, fraction, alignment.
      var keys: [String] = []
      if random.chance(70) { keys.append("s=\(1 + random.below(7))") }
      if random.chance(70) { keys.append("w=\(random.below(8))") }
      if random.chance(40) {
        keys.append("n=\(random.below(16))")
        keys.append("d=\(random.below(16))")
        keys.append("v=\(random.below(3))")
        keys.append("h=\(random.below(3))")
      }
      let text = (0..<(1 + random.below(3))).map { _ in random.pick(words) }.joined(separator: random.pick(["", " ", "界", "e\u{301}"]))
      return "\u{1b}]66;\(keys.joined(separator: ":"));\(text)" + cleanOSCTerminator(&random)
    default:
      // Mismatched, boundary, out-of-range, and malformed OSC 66 keys (including y, c, r).
      let allKeys = ["s", "w", "n", "d", "v", "h", "x", "y", "c", "r", "q"]
      let boundaryValues = ["0", "1", "6", "7", "8", "15", "16", "48", "49", "50", "-1", ""]
      let count = random.below(8)
      let fields: [String] = (0..<count).map { _ in
        let key = random.pick(allKeys)
        if random.chance(10) { return key }
        let value: String
        switch random.below(4) {
        case 0: value = String(random.below(9))
        case 1: value = random.pick(boundaryValues)
        case 2: value = number(&random)
        default: value = "bad"
        }
        return "\(key)=\(value)"
      }
      let joined = fields.joined(separator: ":")
      if random.chance(10) { return "\u{1b}]66;\(joined)" + terminator(&random) }
      let text = random.chance(15) ? "" : (0..<random.below(4)).map { _ in random.pick(words) }.joined(separator: random.pick(["", " ", "界", "e\u{301}"]))
      return "\u{1b}]66;\(joined);\(text)" + terminator(&random)
    }
  }

  private static func osc5522Frame(_ body: String, _ random: inout Random) -> String {
    "\u{1b}]5522;\(body)" + cleanOSCTerminator(&random)
  }

  private static func osc5522(_ random: inout Random) -> String {
    switch random.below(6) {
    case 0, 1:
      // Chunked write sequence with optional MIME aliases and optional final terminator.
      let start = random.chance(15) ? "type=write:loc=primary" : random.chance(30) ? "type=write:loc=clipboard" : "type=write"
      var out = osc5522Frame(start, &random)
      let chunks = random.below(5)
      var currentMime = random.pick(mimeTypes)
      var chosenMimes: [String] = []
      for _ in 0..<chunks {
        if random.chance(55) { currentMime = random.pick(mimeTypes) }
        chosenMimes.append(currentMime)
        let encodedMime: String
        switch random.below(10) {
        case 0: encodedMime = "!!invalid!!"
        case 1: encodedMime = Data([0xFF, 0xFE]).base64EncodedString()
        default: encodedMime = b64(currentMime)
        }
        let payload: String
        if random.chance(12) {
          payload = "***bad***"
        } else {
          let byteCount = random.below(180)
          payload = base64(&random, bytes: byteCount)
        }
        out += osc5522Frame("type=wdata:mime=\(encodedMime);\(payload)", &random)
      }
      if random.chance(30) {
        let target = chosenMimes.isEmpty ? random.pick(mimeTypes) : random.pick(chosenMimes)
        let aliasList = (0..<(1 + random.below(3))).map { _ in random.pick(mimeTypes) }.joined(separator: " ")
        let encodedTarget = random.chance(15) ? "!!!" : b64(target)
        let encodedAliases = random.chance(15) ? "!!!" : b64(aliasList)
        out += osc5522Frame("type=walias:mime=\(encodedTarget);\(encodedAliases)", &random)
      }
      if random.chance(85) { out += osc5522Frame("type=wdata", &random) }
      return out
    case 2:
      // Limit/saturation edge cases: >32 distinct MIME types, empty write, or burst >4 writes.
      switch random.below(3) {
      case 0:
        var out = osc5522Frame("type=write", &random)
        let mimeCount = 33 + random.below(4)
        for index in 0..<mimeCount {
          out += osc5522Frame("type=wdata:mime=\(b64("text/x-\(index)"));\(b64("v"))", &random)
        }
        out += osc5522Frame("type=wdata", &random)
        return out
      case 1:
        var out = osc5522Frame("type=write", &random)
        out += osc5522Frame("type=wdata", &random)
        return out
      default:
        var out = ""
        for index in 0..<5 {
          out += osc5522Frame("type=write", &random)
          out += osc5522Frame("type=wdata:mime=\(b64("text/plain"));\(b64("w\(index)"))", &random)
          out += osc5522Frame("type=wdata", &random)
        }
        return out
      }
    case 3, 4:
      // Read requests: MIME listing, typed reads, password+name, loc=primary, malformed, or burst.
      if random.chance(15) {
        var out = ""
        for _ in 0..<5 {
          out += osc5522Frame("type=read;\(b64("text/plain"))", &random)
        }
        return out
      }
      var fields = ["type=read"]
      if random.chance(15) { fields.append("loc=primary") }
      if random.chance(40) {
        let password = random.chance(15) ? "!!!" : b64("s3cret-\(random.below(9))")
        fields.append("pw=\(password)")
      }
      if random.chance(35) {
        let name = random.chance(15) ? "!!!" : b64("Paste event")
        fields.append("name=\(name)")
      }
      let payload: String
      switch random.below(6) {
      case 0: payload = b64(".")
      case 1: payload = b64((0..<(1 + random.below(4))).map { _ in random.pick(mimeTypes) }.joined(separator: " "))
      case 2: payload = b64((0..<35).map { "text/x-\($0)" }.joined(separator: " "))
      case 3: payload = b64("   ")
      case 4: payload = "!!not-base64!!"
      default: payload = ""
      }
      return osc5522Frame("\(fields.joined(separator: ":"));\(payload)", &random)
    default:
      // Orphan, status, and malformed OSC 5522 frames.
      let payload = random.pick([
        "type=wdata",
        "type=wdata:mime=\(b64("text/plain"));\(b64("orphan"))",
        "type=walias:mime=\(b64("text/plain"));\(b64("text/html"))",
        "type=write:status=DONE",
        "type=write:status=EPERM",
        "type=read:status=OK:pw=\(b64("pw"))",
        "type=read:status=DATA:mime=\(b64("text/plain"));\(b64("abc"))",
        "type=read:status=DONE",
        "type=unknown;abc",
        "malformed-no-equals",
        "",
      ])
      return "\u{1b}]5522;\(payload)" + terminator(&random)
    }
  }

  private static func osc99Frame(_ random: inout Random, forcedID: String? = nil, forcedDone: String? = nil, forcedPayloadType: String? = nil) -> String {
    var fields: [String] = []
    if let forcedID {
      fields.append("i=\(forcedID)")
    } else if random.chance(65) {
      let id = random.chance(10) ? String(repeating: "a", count: 70) : random.pick(notificationIDs)
      fields.append("i=\(id)")
    }
    if let forcedDone {
      fields.append("d=\(forcedDone)")
    } else if random.chance(50) {
      fields.append("d=\(random.pick(["0", "1", "2"]))")
    }
    let payloadType = forcedPayloadType ?? (random.chance(70) ? random.pick(["title", "body", "close", "alive", "?", "icon", "buttons", "", "bogus"]) : nil)
    if let payloadType { fields.append("p=\(payloadType)") }
    if random.chance(35) {
      fields.append("a=\(random.pick(["focus", "-focus", "report", "-report", "focus,report", "-focus,report", "unknown"]))")
    }
    if random.chance(35) {
      fields.append("u=\(random.pick(["0", "1", "2", "9", ""]))")
    }
    if random.chance(35) {
      fields.append("o=\(random.pick(["always", "unfocused", "invisible", "bogus"]))")
    }
    let useBase64 = random.chance(30)
    if useBase64 { fields.append("e=1") } else if random.chance(15) { fields.append("e=0") }
    if random.chance(15) { fields.append(random.pick(["malformed", "x=1", "=val", "k="])) }
    let rawText = random.chance(15) ? "a\u{202E}b\u{7F}\u{2066}c" : random.pick(words)
    let body: String
    if useBase64 {
      switch random.below(5) {
      case 0: body = "not-base64!"
      case 1: body = Data([0xFF, 0xFE, 0x80]).base64EncodedString()
      default: body = b64(rawText)
      }
    } else {
      body = rawText
    }
    let meta = fields.joined(separator: ":")
    if random.chance(10) { return "\u{1b}]99;\(meta)" + terminator(&random) }
    return "\u{1b}]99;\(meta);\(body)" + cleanOSCTerminator(&random)
  }

  private static func oscNotification(_ random: inout Random) -> String {
    switch random.below(5) {
    case 0:
      // OSC 9: plain text, ConEmu numeric forms (ignored), bidi/controls, long title.
      let value: String
      switch random.below(6) {
      case 0: value = random.pick(words)
      case 1: value = random.pick(["4;1;50", "4", "12", "0;", ""])
      case 2: value = "4not-conemu"
      case 3: value = "a\u{202E}b\u{7F}c\u{2066}d"
      case 4: value = String(repeating: "n", count: 1200)
      default: value = "Build " + random.pick(words)
      }
      return "\u{1b}]9;\(value)" + cleanOSCTerminator(&random)
    case 1:
      // OSC 777: urxvt notify with title/body, empty title, long text, non-notify.
      let value: String
      switch random.below(6) {
      case 0: value = "notify;\(random.pick(words));\(random.pick(words));extra"
      case 1: value = "notify;;only body"
      case 2: value = "notify;\(random.pick(words))"
      case 3: value = "notify;a\u{202E}b\u{7F}c;d\u{2066}e"
      case 4: value = "notify;\(String(repeating: "t", count: 1200));\(String(repeating: "b", count: 4500))"
      default: value = random.pick(["notify", "notify;;", "preexec;ls", ""])
      }
      return "\u{1b}]777;\(value)" + cleanOSCTerminator(&random)
    case 2:
      // OSC 99 single-shot (including p=?, p=close, p=alive, e=1, malformed keys).
      return osc99Frame(&random)
    case 3:
      // OSC 99 multi-chunk assembly sharing one identifier.
      let id = "n\(random.below(6))"
      var out = osc99Frame(&random, forcedID: id, forcedDone: "0", forcedPayloadType: "title")
      for _ in 0..<random.below(3) {
        out += osc99Frame(&random, forcedID: id, forcedDone: "0", forcedPayloadType: random.pick(["title", "body"]))
      }
      let finalType = random.pick(["body", "title", "alive", "close"])
      out += osc99Frame(&random, forcedID: id, forcedDone: "1", forcedPayloadType: finalType)
      return out
    default:
      // OSC 99 concurrent-assembly overflow (>4 assembling) or notification flood (>8 queued).
      if random.chance(50) {
        var out = (0..<6).map { osc99Frame(&random, forcedID: "a\($0)", forcedDone: "0", forcedPayloadType: "title") }.joined()
        out += (0..<6).map { osc99Frame(&random, forcedID: "a\($0)", forcedDone: "1", forcedPayloadType: "body") }.joined()
        return out
      }
      return (0..<10).map { "\u{1b}]9;flood-\($0)" + cleanOSCTerminator(&random) }.joined()
    }
  }

  private static func osc22(_ random: inout Random) -> String {
    let body: String
    switch random.below(7) {
    case 0:
      body = "22;" + random.pick(pointerShapeNames)
    case 1:
      body = "22;=" + random.pick(pointerShapeNames)
    case 2:
      let list = (0..<(1 + random.below(4))).map { _ in random.pick(pointerShapeNames) }.joined(separator: ",")
      body = "22;>" + list
    case 3:
      let pops = 1 + random.below(4)
      return (0..<pops).map { _ in "\u{1b}]22;<" + cleanOSCTerminator(&random) }.joined()
    case 4:
      let query: String
      switch random.below(4) {
      case 0: query = "__current__"
      case 1: query = "__default__,__grabbed__"
      case 2: query = "pointer,no-such,crosshair,__current__"
      default:
        let pool = pointerShapeNames + ["__current__", "__default__", "__grabbed__"]
        query = (0..<random.below(6)).map { _ in random.pick(pool) }.joined(separator: ",")
      }
      body = "22;?" + query
    case 5:
      body = random.chance(50) ? "22;" : "22;="
    default:
      // Deep push (>16) exercising stack cap eviction, optionally followed by pop/query.
      let count = 17 + random.below(10)
      let list = (0..<count).map { _ in random.pick(pointerShapeNames) }.joined(separator: ",")
      var out = "\u{1b}]22;>" + list + cleanOSCTerminator(&random)
      if random.chance(50) { out += "\u{1b}]22;<" + cleanOSCTerminator(&random) }
      if random.chance(50) { out += "\u{1b}]22;?__current__" + cleanOSCTerminator(&random) }
      return out
    }
    return "\u{1b}]" + body + cleanOSCTerminator(&random)
  }

  private static func osc7771(_ random: inout Random) -> String {
    let body: String
    switch random.below(4) {
    case 0:
      let points = ["65", "9472", "9633", "57520", "19968", "9999", "128512", "0", "1114111"]
      let list = (0..<(1 + random.below(8))).map { _ in random.pick(points) }.joined(separator: ";")
      body = "7771;?;\(list)"
    case 1:
      let edge = ["", "x", "-1", "55296", "57343", "1114112", "4294967295", "99999999999", "65", "9472"]
      let list = (0..<(1 + random.below(8))).map { _ in random.pick(edge) }.joined(separator: ";")
      body = "7771;?;\(list)"
    case 2:
      // Exceeds maximumCoverageQueries (256).
      let count = 260 + random.below(50)
      let list = (0..<count).map { index in index & 1 == 0 ? "65" : "9999" }.joined(separator: ";")
      body = "7771;?;\(list)"
    default:
      body = random.pick(["7771;65", "7771;!;65", "7771;", "7771;?"])
    }
    return "\u{1b}]" + body + cleanOSCTerminator(&random)
  }

  private static func glyphProtocol(_ random: inout Random) -> String {
    let hexPool = ["41", "2500", "25a1", "e0b0", "4e00", "1F600", "7", "0", "10FFFF",
                   "D800", "DFFF", "110000", "FFFFFFFF", "", "xyz", "+41", "123456789"]
    let regPool = ["100000", "1001ab", "1003ff", "fffff", "100400", "e0a0", "41", "zz", ""]
    let replyField: String
    if random.chance(60) {
      replyField = ";reply=\(random.pick(["0", "1", "2", "9"]))"
    } else {
      replyField = ""
    }
    let body: String
    switch random.below(7) {
    case 0:
      body = random.chance(70) ? "s" : "s;extra"
    case 1:
      body = "q;cp=\(random.pick(hexPool))"
    case 2:
      switch random.below(4) {
      case 0: body = "q;grapheme=1F468,200D,1F469"
      case 1: body = "q;grapheme=65,301"
      case 2: body = "q;grapheme=" + Array(repeating: "41", count: 34).joined(separator: ",")
      default: body = "q;grapheme=" + random.pick(["", "41,zz", "D800", "41,", "110000"])
      }
    case 3:
      body = random.pick(["q", "q;nothing", "q;cp=41;cp=42", "q;cp=41;grapheme=41", "q;grapheme=41;grapheme=42"])
    case 4:
      let cp = random.chance(80) ? ";cp=\(random.pick(regPool))" : ""
      let fmt = random.chance(60) ? ";fmt=\(random.pick(["vg", "png", ""]))" : ""
      let byteCount = random.below(24)
      body = "r\(cp)\(fmt)\(replyField);\(base64(&random, bytes: byteCount))"
    case 5:
      let cp = random.chance(70) ? ";cp=\(random.pick(regPool))" : ""
      body = "c\(cp)\(replyField)"
    default:
      if random.chance(50) { return "\u{1b}_" + random.pick(["25a1", "2xxx;foo", "25a1;x;cp=41"]) + cleanAPCTerminator(&random) }
      body = random.pick(["x;cp=41", ""])
    }
    return "\u{1b}_25a1;" + body + cleanAPCTerminator(&random)
  }

  private static func itermFileHeader(_ random: inout Random, inline: Int) -> String {
    let names = ["a.txt", "../../dir/\u{202E}evil\n.txt", "C:\\folder\\a:b.txt", "..", "", "note.png"]
    let sizes = ["auto", "0", "2", "16px", "50%", "99999", "bad"]
    var fields: [String] = []
    if random.chance(70) {
      let name = random.chance(15) ? "!!!" : b64(random.pick(names))
      fields.append("name=\(name)")
    }
    fields.append("inline=\(inline)")
    if random.chance(50) { fields.append("width=\(random.pick(sizes))") }
    if random.chance(50) { fields.append("height=\(random.pick(sizes))") }
    if random.chance(40) { fields.append("preserveAspectRatio=\(random.below(2))") }
    return fields.joined(separator: ";")
  }

  private static func osc1337(_ random: inout Random) -> String {
    switch random.below(4) {
    case 0:
      let inline = random.below(2)
      let header = itermFileHeader(&random, inline: inline)
      let payload: String
      if inline == 1 && random.chance(45) {
        payload = minimalPNG
      } else if random.chance(15) {
        payload = "!!!!"
      } else {
        let byteCount = random.below(300)
        payload = base64(&random, bytes: byteCount)
      }
      return "\u{1b}]1337;File=\(header):\(payload)" + cleanOSCTerminator(&random)
    case 1, 2:
      // Multipart upload: MultipartFile= -> FilePart= ... -> FileEnd.
      let inline = random.below(2)
      let header = itermFileHeader(&random, inline: inline)
      let encoded: String
      if inline == 1 && random.chance(50) {
        encoded = minimalPNG
      } else if random.chance(15) {
        encoded = "!!invalid-base64!!"
      } else {
        let byteCount = random.below(300)
        encoded = base64(&random, bytes: byteCount)
      }
      var out = "\u{1b}]1337;MultipartFile=\(header)" + cleanOSCTerminator(&random)
      let chars = Array(encoded)
      let parts = 1 + random.below(4)
      let stride = max(1, (chars.count + parts - 1) / parts)
      var offset = 0
      while offset < chars.count {
        let end = min(chars.count, offset + stride)
        var slice = String(chars[offset..<end])
        if random.chance(20) { slice = " \n" + slice + "\r" }
        out += "\u{1b}]1337;FilePart=\(slice)" + (random.chance(10) ? "\u{18}" : cleanOSCTerminator(&random))
        offset = end
      }
      if chars.isEmpty {
        out += "\u{1b}]1337;FilePart=" + cleanOSCTerminator(&random)
      }
      if random.chance(85) {
        out += "\u{1b}]1337;FileEnd" + cleanOSCTerminator(&random)
      }
      return out
    default:
      let body: String
      switch random.below(5) {
      case 0:
        let byteCount = random.below(64)
        body = "1337;FilePart=\(base64(&random, bytes: byteCount))"
      case 1: body = "1337;FileEnd"
      case 2: body = "1337;ReportCellSize"
      case 3: body = "1337;Capabilities"
      default: body = "1337;MultipartFile=inline=0"
      }
      return "\u{1b}]" + body + cleanOSCTerminator(&random)
    }
  }

  private static func osc(_ random: inout Random) -> String {
    switch random.below(22) {
    case 0, 1, 2: return osc66(&random)
    case 3, 4: return osc5522(&random)
    case 5, 6: return oscNotification(&random)
    case 7, 8: return osc22(&random)
    case 9: return osc7771(&random)
    case 10, 11: return osc1337(&random)
    case 12: return "\u{1b}]0;" + random.pick(words) + terminator(&random)
    case 13: return "\u{1b}]2;" + String(repeating: "t", count: random.below(10_000)) + terminator(&random)
    case 14: return "\u{1b}]4;\(random.below(300));" + random.pick(["?", "rgb:ff/00/00", "#123456", "rgb:zz"]) + terminator(&random)
    case 15: return "\u{1b}]" + random.pick(["10", "11", "12"]) + ";" + random.pick(["?", "#ffffff", "rgb:1/2/3"]) + terminator(&random)
    case 16:
      let payload: String
      switch random.below(3) {
      case 0: payload = "?"
      case 1:
        let byteCount = random.below(200)
        payload = base64(&random, bytes: byteCount)
      default: payload = "!!"
      }
      return "\u{1b}]52;c;" + payload + terminator(&random)
    case 17: return "\u{1b}]8;id=\(random.below(9));" + random.pick(["https://example.com", "", "file:///tmp"]) + terminator(&random)
    case 18: return "\u{1b}]133;" + random.pick(["A", "B", "C", "D;0", "Z"]) + terminator(&random)
    case 19: return "\u{1b}]7;file://host/" + random.pick(["tmp", "Users/x", ""]) + terminator(&random)
    case 20: return "\u{1b}]104;" + number(&random) + terminator(&random)
    default: return "\u{1b}]" + number(&random) + ";" + random.pick(words) + terminator(&random)
    }
  }

  private static func dcs(_ random: inout Random) -> String {
    if random.chance(70) {
      var picture = "\u{1b}P\(number(&random));\(number(&random))q"
      if random.chance(50) { picture += "\"1;1;\(number(&random));\(number(&random))" }
      for _ in 0..<random.below(60) {
        switch random.below(6) {
        case 0: picture += "#\(random.below(300));\(random.below(3));\(random.below(400));\(random.below(120));\(random.below(120))"
        case 1: picture += "#\(random.below(300))"
        case 2: picture += "!\(number(&random))" + String(UnicodeScalar(UInt8(0x3f + random.below(64))))
        case 3: picture += random.pick(["$", "-", "-"])
        default: picture += String((0..<random.below(20)).map { _ in Character(UnicodeScalar(UInt8(0x3f + random.below(64)))) })
        }
      }
      return picture + terminator(&random)
    }
    return "\u{1b}P" + random.pick(["+q544e", "$qm", "1$r", "=1s"]) + terminator(&random)
  }

  private static func kitty(_ random: inout Random) -> String {
    if random.chance(35) {
      // Structured commands with matching dimensions/byte counts so indexed
      // (f=8, f=16), RGB/RGBA, PNG, frames, compose, animations, and palette
      // updates execute past decode validation.
      let id = 1 + random.below(6)
      switch random.below(4) {
      case 0, 1:
        let action = random.pick(["T", "t", "f"])
        let format = random.pick(["8", "16", "24", "32", "100"])
        if format == "100" && action != "f" {
          return "\u{1b}_Ga=\(action),i=\(id),f=100,t=d,q=\(random.below(3));\(minimalPNG)" + cleanAPCTerminator(&random)
        }
        let rawFormat = format == "100" ? random.pick(["8", "16"]) : format
        let width = 1 + random.below(6), height = 1 + random.below(6)
        let bpp = rawFormat == "8" ? 1 : rawFormat == "16" ? 2 : rawFormat == "24" ? 3 : 4
        var fields = ["a=\(action)", "i=\(id)", "f=\(rawFormat)", "s=\(width)", "v=\(height)", "t=d", "q=\(random.below(3))"]
        if action == "f" {
          fields.append("X=\(random.below(2))")
          if random.chance(50) { fields.append("c=\(random.below(2))") }
          if random.chance(50) { fields.append("r=\(random.below(2))") }
          if random.chance(50) { fields.append("z=\(random.pick([0, 40, 80]))") }
        } else if random.chance(25) {
          fields.append("U=1")
          fields.append("c=\(1 + random.below(3))")
          fields.append("r=\(1 + random.below(3))")
        } else if random.chance(30) {
          fields.append("p=\(1 + random.below(3))")
        }
        return "\u{1b}_G\(fields.joined(separator: ","));\(base64(&random, bytes: width * height * bpp))" + cleanAPCTerminator(&random)
      case 2:
        let fields: String
        switch random.below(4) {
        case 0: fields = "a=a,i=\(id),s=\(1 + random.below(3)),c=1,r=1,z=40,v=\(1 + random.below(3)),q=2"
        case 1: fields = "a=c,i=\(id),r=1,c=\(1 + random.below(2)),C=\(random.below(2)),w=1,h=1,q=2"
        case 2: fields = "a=p,i=\(id),p=\(1 + random.below(3)),q=2"
        default: fields = "a=d,d=\(random.pick(["i", "I", "f", "F", "a", "A"])),i=\(id),r=1,q=2"
        }
        return "\u{1b}_G\(fields)" + cleanAPCTerminator(&random)
      default:
        let queryFormat = random.pick(["8", "16", "24", "32", "100", "7"])
        let feature = random.pick(["t", "T", "f", "a", "c", "d", "p", "q"])
        return "\u{1b}_Ga=q,i=31,e=\(feature),f=\(queryFormat),t=d,U=1,C=1" + cleanAPCTerminator(&random)
      }
    }
    var fields: [String] = []
    fields.append("a=" + random.pick(["t", "T", "p", "d", "q", "f", "a", "c", "x"]))
    for _ in 0..<random.below(8) {
      if random.chance(50) {
        let entry = random.pick(kittyOptionTable)
        fields.append("\(entry.key)=\(random.pick(entry.values))")
      } else {
        let key = random.pick(["i", "I", "p", "s", "v", "x", "y", "w", "h", "c", "r", "X", "Y", "z", "P", "Q", "H", "V", "S", "O", "e"])
        fields.append("\(key)=" + (random.chance(10) ? "-\(random.below(9))" : number(&random)))
      }
    }
    let byteCount = random.below(400)
    return "\u{1b}_G" + fields.joined(separator: ",") + ";" + base64(&random, bytes: byteCount) + cleanAPCTerminator(&random)
  }

  private static func text(_ random: inout Random) -> String {
    switch random.below(5) {
    case 0: return String(repeating: random.pick(words), count: 1 + random.below(30))
    case 1: return String((0..<random.below(200)).map { _ in Character(UnicodeScalar(UInt8(0x20 + random.below(95)))) })
    case 2:
      var text = ""
      for _ in 0..<random.below(40) {
        if let scalar = Unicode.Scalar(UInt32(random.below(0x11_0000))) { text.unicodeScalars.append(scalar) }
      }
      return text
    default: return random.pick(words) + "\r\n"
    }
  }

  private static func chunk(_ random: inout Random) -> [UInt8] {
    var text = ""
    for _ in 0..<(1 + random.below(12)) {
      switch random.below(24) {
      case 0...4: text += Self.text(&random)
      case 5...8: text += csi(&random)
      case 9, 10: text += "\u{1b}[?\(random.pick(privateModes))" + random.pick(["h", "l", "$p"])
      case 11: text += "\u{1b}" + random.pick(["7", "8", "c", "D", "E", "H", "M", "=", ">", "(0", "(B", "#8", "Z", "%G", " F"])
      case 12...15: text += osc(&random)
      case 16: text += dcs(&random)
      case 17, 18: text += kitty(&random)
      case 19: text += glyphProtocol(&random)
      case 20: text += String(UnicodeScalar(UInt8(random.below(32))))
      case 21: text += "\u{1b}[\(random.below(100_000))b"
      case 22: text += "\u{1b}[\(random.below(200));\(random.below(200))r\u{1b}[\(random.below(80));\(random.below(80))s"
      default: text += "\u{1b}[\(random.below(60) + 1);\(random.below(200) + 1)H"
      }
    }
    var bytes = Array(text.utf8)
    // Damage: flip, drop or insert bytes, so the parser meets broken input.
    if random.chance(30) {
      for _ in 0..<(1 + random.below(4)) where !bytes.isEmpty {
        let index = random.below(bytes.count)
        switch random.below(3) {
        case 0: bytes[index] ^= UInt8(1 << random.below(8))
        case 1: bytes.remove(at: index)
        default: bytes.insert(UInt8(truncatingIfNeeded: random.next()), at: index)
        }
      }
    }
    return bytes
  }

  static func makeCase(seed: UInt64) -> Case {
    var random = Random(state: seed)
    let columns = random.chance(10) ? 1 + random.below(3) : 1 + random.below(160)
    let rows = random.chance(10) ? 1 + random.below(3) : 1 + random.below(60)
    var steps: [Step] = []
    for _ in 0..<(1 + random.below(30)) {
      switch random.below(20) {
      case 0: steps.append(.resize(columns: 1 + random.below(200), rows: 1 + random.below(70),
                                   cellWidth: 1 + random.below(30), cellHeight: 1 + random.below(60)))
      case 1: steps.append(.snapshot(scroll: random.chance(50) ? nil : random.below(500)))
      case 2: steps.append(.setHistory(random.pick([0, 1, 10, 1000, 50_000])))
      default: steps.append(.bytes(chunk(&random)))
      }
    }
    steps.append(.snapshot(scroll: nil))
    return Case(seed: seed, columns: columns, rows: rows, steps: steps)
  }

  // MARK: Running

  private final class ClipboardIDCollector {
    var ids: [UInt64] = []
  }

  private static func drainHostQueues(
    core: OpaquePointer,
    emulator: TerminalEmulator,
    pendingClipboardIDs: inout [UInt64],
    random: inout Random
  ) {
    if random.chance(25) {
      let collector = ClipboardIDCollector()
      helge_terminal_take_clipboard_requests(core, Unmanaged.passUnretained(collector).toOpaque()) { context, id, _, _ in
        guard let context else { return }
        Unmanaged<ClipboardIDCollector>.fromOpaque(context).takeUnretainedValue().ids.append(id)
      }
      pendingClipboardIDs.append(contentsOf: collector.ids)
    } else {
      for write in emulator.takeClipboardWrites() {
        pendingClipboardIDs.append(write.id)
      }
    }
    // Leave queues undrained on a minority of steps so cross-step saturation
    // and EBUSY/drop caps are exercised alongside steady-state draining.
    if random.chance(75), !pendingClipboardIDs.isEmpty {
      for id in pendingClipboardIDs {
        if random.chance(25) {
          _ = helge_terminal_complete_clipboard_request(core, id)
        } else {
          _ = emulator.completeClipboardRequest(id, allowed: random.chance(70))
        }
      }
      pendingClipboardIDs.removeAll(keepingCapacity: true)
      helge_terminal_replies(core, nil) { _, _, _ in }
    }
    if random.chance(75) { _ = emulator.takeClipboardReads() }
    if random.chance(75) { _ = emulator.takeNotificationRequests() }
    if random.chance(75) {
      if random.chance(50) {
        for pending in emulator.pendingDownloads {
          _ = emulator.resolveDownload(pending.id, take: random.chance(50))
        }
      } else {
        _ = emulator.takeDownloads()
      }
    }
    if random.chance(75) { _ = emulator.takeCommandEvents() }
  }

  private static func validate(
    core: OpaquePointer,
    emulator: TerminalEmulator,
    hostCapabilitiesEnabled: Bool
  ) -> String? {
    guard helge_terminal_validate(core) else { return "invariants broken" }
    for (name, screen) in [("primary", emulator.primary), ("alternate", emulator.alternate)] {
      guard screen.pointerShapes.count <= TerminalEmulator.maximumPointerShapes else {
        return "\(name) pointer shape stack overflow (\(screen.pointerShapes.count))"
      }
      if !hostCapabilitiesEnabled {
        guard screen.pointerShapes.isEmpty else {
          return "\(name) pointer shape set while host pointer shapes are disabled"
        }
      } else {
        for shape in screen.pointerShapes where !shape.isEmpty {
          guard emulator.pointerShapes.contains(shape) else {
            return "\(name) pointer shape \(shape.debugDescription) not in host set"
          }
        }
      }
      for (rowIndex, row) in screen.rows.enumerated() {
        guard row.firstScaledColumn(in: 0..<row.count) != nil else { continue }
        for column in 0..<row.count {
          guard let scale = row.scale(at: column) else { continue }
          guard (1...7).contains(scale.scale),
                scale.columns >= scale.scale, scale.columns <= 49, scale.columns.isMultiple(of: scale.scale),
                (0..<scale.columns).contains(scale.column),
                (0..<scale.scale).contains(scale.row) else {
            return "\(name) row \(rowIndex) col \(column): invalid TextScale (\(scale.raw))"
          }
          guard let run = row.scaledRun(at: column),
                run.count <= scale.columns,
                scale.column >= column - run.lowerBound,
                scale.column + (run.upperBound - column) <= scale.columns else {
            return "\(name) row \(rowIndex) col \(column): invalid scaled run"
          }
        }
      }
    }
    if !hostCapabilitiesEnabled {
      guard emulator.notificationRequests.isEmpty else {
        return "notification queued while notificationsAvailable is false"
      }
    }
    guard emulator.notificationRequests.count <= TerminalEmulator.maximumNotificationRequests else {
      return "notification queue overflow (\(emulator.notificationRequests.count))"
    }
    guard emulator.clipboardReads.count <= TerminalEmulator.maximumPendingClipboardRequests else {
      return "clipboard read queue overflow (\(emulator.clipboardReads.count))"
    }
    guard emulator.pendingClipboardRequests.count <= TerminalEmulator.maximumPendingClipboardRequests else {
      return "pending clipboard writes overflow (\(emulator.pendingClipboardRequests.count))"
    }
    guard emulator.clipboardRequests.count <= TerminalEmulator.maximumPendingClipboardRequests else {
      return "clipboard write queue overflow (\(emulator.clipboardRequests.count))"
    }
    guard emulator.downloads.pending.count <= TerminalDownloads.maximumPending else {
      return "downloads queue overflow (\(emulator.downloads.pending.count))"
    }
    guard emulator.downloads.byteCount <= TerminalDownloads.maximumBytes else {
      return "downloads byte budget overflow (\(emulator.downloads.byteCount))"
    }
    guard emulator.pendingCommandEvents.count <= TerminalEmulator.maximumCommandEvents else {
      return "command events overflow (\(emulator.pendingCommandEvents.count))"
    }
    let accounted = emulator.graphics.images.values.reduce(0) { $0 + $1.totalBytes }
    guard emulator.graphics.bytes == accounted,
          emulator.graphics.bytes >= 0,
          emulator.graphics.bytes <= KittyGraphicsStore.maximumStorageBytes else {
      return "graphics byte accounting mismatch (bytes=\(emulator.graphics.bytes), actual=\(accounted))"
    }
    return nil
  }

  /// Runs a case; returns what went wrong, or nil.
  static func run(_ fuzzCase: Case) -> String? {
    guard let core = helge_terminal_create(UInt32(fuzzCase.columns), UInt32(fuzzCase.rows)) else {
      return "terminal of \(fuzzCase.columns)x\(fuzzCase.rows) could not be made"
    }
    defer { helge_terminal_destroy(core) }
    let emulator = Unmanaged<TerminalEmulator>.fromOpaque(UnsafeMutableRawPointer(core)).takeUnretainedValue()
    let capabilitiesEnabled = hostCapabilitiesEnabled(forSeed: fuzzCase.seed)
    if capabilitiesEnabled {
      emulator.notificationsAvailable = true
      emulator.pointerShapes = hostPointerShapes
      emulator.glyphCoverage = hostGlyphCoverage
    }
    var random = Random(state: fuzzCase.seed ^ 0xA5A5_A5A5)
    var now: UInt64 = 1_000
    var pendingClipboardIDs: [UInt64] = []
    let started = DispatchTime.now().uptimeNanoseconds
    for (index, step) in fuzzCase.steps.enumerated() {
      switch step {
      case .bytes(let bytes):
        var offset = 0, turns = 0
        while offset < bytes.count || helge_terminal_has_work(core) {
          turns += 1
          guard turns < 1_000_000 else { return "step \(index): no progress feeding" }
          let repeating = helge_terminal_has_work(core)
          let piece = min(bytes.count - offset, random.chance(30) ? 1 + random.below(8) : bytes.count)
          let used = bytes.withUnsafeBufferPointer {
            helge_terminal_feed(core, $0.baseAddress.map { $0 + offset }, piece, now)
          }
          offset += used
          now += UInt64(random.below(30))
          // The host drains replies between turns; a full reply buffer stops input.
          helge_terminal_replies(core, nil) { _, _, _ in }
          // A turn that only advanced a repeat consumes nothing and is progress.
          if used == 0 && !repeating && piece > 0 {
            return "step \(index): feed consumed nothing at \(offset) of \(bytes.count), next "
              + bytes[offset..<min(bytes.count, offset + 24)].map { String(format: "%02x", $0) }.joined(separator: " ")
          }
        }
        helge_terminal_replies(core, nil) { _, _, _ in }
        if let problem = validate(core: core, emulator: emulator, hostCapabilitiesEnabled: capabilitiesEnabled) {
          return "step \(index): \(problem)"
        }
        drainHostQueues(core: core, emulator: emulator, pendingClipboardIDs: &pendingClipboardIDs, random: &random)
      case .resize(let columns, let rows, let width, let height):
        _ = helge_terminal_resize_pixels(core, UInt32(columns), UInt32(rows), UInt32(width), UInt32(height))
        helge_terminal_replies(core, nil) { _, _, _ in }
      case .snapshot(let scroll):
        now += 200
        let result = swiftTerminalSnapshot(core, scroll: scroll, now: now)
        if result.snapshot == nil, let error = result.error { return "step \(index): snapshot failed: \(error)" }
      case .setHistory(let rows):
        helge_terminal_set_history_limit(core, UInt32(rows))
      }
      if let problem = validate(core: core, emulator: emulator, hostCapabilitiesEnabled: capabilitiesEnabled) {
        return "step \(index): \(problem)"
      }
      if DispatchTime.now().uptimeNanoseconds - started > 10_000_000_000 { return "step \(index): over 10 seconds" }
    }
    helge_terminal_finish(core)
    if let problem = validate(core: core, emulator: emulator, hostCapabilitiesEnabled: capabilitiesEnabled) {
      return "finish: \(problem)"
    }
    guard emulator.primary.pointerShapes.isEmpty, emulator.alternate.pointerShapes.isEmpty,
          emulator.multipartImage == nil else {
      return "finish: residual pointer shapes or multipart upload state"
    }
    return nil
  }

  /// The bytes of a case, for keeping a failure: one file a reader can
  /// replay through any terminal.
  static func transcript(_ fuzzCase: Case) -> Data {
    var data = Data()
    for step in fuzzCase.steps { if case .bytes(let bytes) = step { data.append(contentsOf: bytes) } }
    return data
  }
}
