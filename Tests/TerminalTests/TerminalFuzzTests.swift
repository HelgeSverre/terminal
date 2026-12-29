import Foundation
import Testing

/// A fixed set of fuzz cases, so every run of the suite covers the same
/// ground. `just fuzz` explores further.
@Suite struct TerminalFuzzTests {
  @Test func aHundredAndFiftyCasesKeepTheEmulatorSound() {
    var failures: [String] = []
    for seed in UInt64(1)...150 {
      let fuzzCase = TerminalFuzzer.makeCase(seed: seed)
      if let failure = TerminalFuzzer.run(fuzzCase) { failures.append("seed \(seed): \(failure)") }
      if failures.count >= 5 { break }
    }
    #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))\nReplay one with: just fuzz replay <seed>")
  }

  @Test func aSeedMakesTheSameCaseEveryTime() {
    let first = TerminalFuzzer.transcript(TerminalFuzzer.makeCase(seed: 77))
    #expect(first == TerminalFuzzer.transcript(TerminalFuzzer.makeCase(seed: 77)))
    #expect(first != TerminalFuzzer.transcript(TerminalFuzzer.makeCase(seed: 78)))
  }

  @Test func grammarCoversNewerProtocolsAndHostCapabilities() {
    var combined = Data()
    for seed in UInt64(1)...150 {
      combined.append(TerminalFuzzer.transcript(TerminalFuzzer.makeCase(seed: seed)))
    }
    let expectedNeedles = [
      "\u{1b}]66;",
      ":y=",
      ":c=",
      ":r=",
      "\u{1b}]5522;",
      "\u{1b}[?5522",
      "\u{1b}]9;",
      "\u{1b}]777;",
      "\u{1b}]99;",
      "\u{1b}]22;",
      "\u{1b}]7771;",
      "\u{1b}_25a1;",
      "\u{1b}[?2048",
      ",f=8,",
      ",f=16,",
      "\u{1b}]1337;MultipartFile=",
      "\u{1b}]1337;FilePart=",
      "\u{1b}]1337;FileEnd",
    ]
    for needle in expectedNeedles {
      #expect(combined.range(of: Data(needle.utf8)) != nil, "missing protocol token \(needle.debugDescription) across seeds 1...150")
    }
    #expect(TerminalFuzzer.hostCapabilitiesEnabled(forSeed: 1))
    #expect(!TerminalFuzzer.hostCapabilitiesEnabled(forSeed: 8))

    // Exercise a deterministic hand-assembled case covering every new protocol
    // under both enabled-host (seed 1) and disabled-host (seed 8) paths.
    let esc = "\u{1b}"
    let b64: (String) -> String = { Data($0.utf8).base64EncodedString() }
    let stream = [
      "\(esc)[?2048h\(esc)[?5522h",
      "\(esc)]66;s=2:w=1:x=0:y=0:c=1:r=1;A\(esc)\\\(esc)]66;s=2:w=1:x=1:y=0:c=1:r=1;A\(esc)\\",
      "\(esc)]5522;type=write\(esc)\\\(esc)]5522;type=wdata:mime=\(b64("text/plain"));\(b64("hi"))\(esc)\\\(esc)]5522;type=wdata\(esc)\\",
      "\(esc)]5522;type=read:pw=\(b64("pw")):name=\(b64("Paste"));\(b64("text/plain"))\(esc)\\",
      "\(esc)]9;done\(esc)\\\(esc)]777;notify;title;body\(esc)\\",
      "\(esc)]99;i=id1:d=0:p=title;hello \(esc)\\\(esc)]99;i=id1:d=1:p=body:e=1:a=report:u=2:o=unfocused;\(b64("world"))\(esc)\\",
      "\(esc)]99;i=probe:p=?;\(esc)\\\(esc)]99;i=id1:p=close;\(esc)\\",
      "\(esc)]22;>pointer,grab,no-such\(esc)\\\(esc)]22;>" + Array(repeating: "crosshair", count: 20).joined(separator: ",") + "\(esc)\\\(esc)]22;?__current__\(esc)\\\(esc)]22;<\(esc)\\",
      "\(esc)]7771;?;65;9472;9999\(esc)\\\(esc)_25a1;s\(esc)\\\(esc)_25a1;q;cp=41\(esc)\\\(esc)_25a1;r;cp=100000;AAAA\(esc)\\\(esc)_25a1;c;cp=100000\(esc)\\",
      "\(esc)_Ga=T,i=1,f=8,s=2,v=1,t=d,q=2;\(Data([1, 2]).base64EncodedString())\(esc)\\",
      "\(esc)_Ga=T,i=2,f=16,s=1,v=1,t=d,q=2;\(Data([1, 255]).base64EncodedString())\(esc)\\",
      "\(esc)]1337;MultipartFile=name=\(b64("f.txt"));inline=0\(esc)\\\(esc)]1337;FilePart=\(b64("hello"))\(esc)\\\(esc)]1337;FileEnd\(esc)\\",
      "\(esc)]1337;MultipartFile=inline=1;width=2;height=1\(esc)\\\(esc)]1337;FilePart=iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4\(esc)\\\(esc)]1337;FilePart=z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==\(esc)\\\(esc)]1337;FileEnd\(esc)\\",
    ].joined()
    for seed in [UInt64(1), UInt64(8)] {
      let fuzzCase = TerminalFuzzer.Case(
        seed: seed,
        columns: 20,
        rows: 6,
        steps: [
          .bytes(Array(stream.utf8)),
          .resize(columns: 12, rows: 4, cellWidth: 9, cellHeight: 18),
          .snapshot(scroll: nil),
        ]
      )
      #expect(TerminalFuzzer.run(fuzzCase) == nil, "seed \(seed) explicit protocol case failed")
    }
  }
}
