import Testing
@testable import dev

@Suite struct AppBundleTests {
  @Test func aReleaseHoldsBothArchitecturesUnlessACheckAsksForFewer() throws {
    #expect(try AppBundle.architectures(in: [:]) == ["arm64", "x86_64"])
    #expect(try AppBundle.architectures(in: ["TERMINAL_RELEASE_ARCHITECTURES": "arm64"]) == ["arm64"])
    #expect(throws: (any Error).self) { try AppBundle.architectures(in: ["TERMINAL_RELEASE_ARCHITECTURES": "ppc"]) }
    #expect(throws: (any Error).self) { try AppBundle.architectures(in: ["TERMINAL_RELEASE_ARCHITECTURES": ""]) }
  }
}
