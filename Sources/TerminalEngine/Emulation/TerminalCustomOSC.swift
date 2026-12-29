#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// A numeric OSC escape observed by the host. Output is untrusted terminal
/// data; payloads are sanitized and bounded before delivery.
public struct TerminalOSCEvent: Equatable, Sendable {
  /// Maximum UTF-8 byte length retained for an observed OSC payload, preventing
  /// oversized sequences from exhausting host memory.
  public static let maximumPayloadBytes = 8192

  /// The non-negative numeric OSC parameter code (excluding clipboard codes 52 and 5522).
  public let code: Int
  /// The sanitized payload following the OSC code, bounded to `maximumPayloadBytes`.
  public let payload: String

  /// Creates an observed OSC event value.
  public init(code: Int, payload: String) {
    self.code = code
    self.payload = payload
  }
}

/// Bounded observer state for host-selected numeric OSC codes.
package struct TerminalCustomOSC {
  /// Clipboard protocols stay exclusively under the host's explicit clipboard
  /// gating and can never be captured through custom OSC observation.
  package static let excludedCodes: Set<Int> = [52, 5522]
  /// Maximum UTF-8 byte length retained per observed event payload.
  package static let maximumPayloadBytes = TerminalOSCEvent.maximumPayloadBytes
  /// Maximum observed events retained while waiting for the host; newer events
  /// drop the oldest so a slow consumer or flood cannot grow without bound.
  package static let maximumQueuedEvents = 256

  private var observedCodes: Set<Int> = []
  private var queuedEvents: [TerminalOSCEvent] = []

  package mutating func setObservedCodes(_ codes: Set<Int>) {
    observedCodes = codes.subtracting(Self.excludedCodes).filter { $0 >= 0 }
  }

  package func isObserved(_ code: Int) -> Bool {
    !Self.excludedCodes.contains(code) && observedCodes.contains(code)
  }

  package mutating func record(code: Int, payload: String) {
    guard isObserved(code) else { return }
    let sanitized = TerminalEmulator.sanitizedText(payload, limit: Self.maximumPayloadBytes)
    if queuedEvents.count >= Self.maximumQueuedEvents {
      queuedEvents.removeFirst(queuedEvents.count - Self.maximumQueuedEvents + 1)
    }
    queuedEvents.append(TerminalOSCEvent(code: code, payload: sanitized))
  }

  package mutating func takeEvents() -> [TerminalOSCEvent] {
    defer { queuedEvents.removeAll(keepingCapacity: queuedEvents.capacity <= Self.maximumQueuedEvents) }
    return queuedEvents
  }

  package mutating func clearQueue() {
    queuedEvents.removeAll(keepingCapacity: queuedEvents.capacity <= Self.maximumQueuedEvents)
  }
}
