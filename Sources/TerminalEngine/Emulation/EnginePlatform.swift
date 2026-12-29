#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Monotonic clock for incremental work budgets and timestamps across Darwin and WASI.
enum EngineClock {
  #if os(WASI)
  private static let origin = ContinuousClock.now
  #endif

  @inline(__always)
  static var uptimeNanoseconds: UInt64 {
    #if os(WASI)
    let elapsed = origin.duration(to: .now).components
    let seconds = UInt64(max(0, elapsed.seconds))
    let nanoseconds = UInt64(max(0, elapsed.attoseconds / 1_000_000_000))
    return seconds &* 1_000_000_000 &+ nanoseconds
    #else
    return DispatchTime.now().uptimeNanoseconds
    #endif
  }

  @inline(__always)
  static var uptimeMilliseconds: UInt64 {
    uptimeNanoseconds / 1_000_000
  }
}

/// Mutual-exclusion lock that compiles away on single-threaded WASI.
final class EngineLock: @unchecked Sendable {
  #if !os(WASI)
  private let underlying = NSLock()
  #endif

  @inline(__always)
  func lock() {
    #if !os(WASI)
    underlying.lock()
    #endif
  }

  @inline(__always)
  func unlock() {
    #if !os(WASI)
    underlying.unlock()
    #endif
  }

  @inline(__always)
  func withLock<T>(_ body: () throws -> T) rethrows -> T {
    lock()
    defer { unlock() }
    return try body()
  }
}

/// Non-blocking admission slot pool (`tryAcquire` / `release`), backed by
/// `DispatchSemaphore` on multithreaded hosts and a plain counter on WASI.
final class EngineCredit: @unchecked Sendable {
  #if os(WASI)
  private var available: Int
  init(value: Int) { self.available = value }
  @inline(__always)
  func tryAcquire() -> Bool {
    guard available > 0 else { return false }
    available -= 1
    return true
  }
  @inline(__always)
  func release() { available += 1 }
  #else
  private let semaphore: DispatchSemaphore
  init(value: Int) { self.semaphore = DispatchSemaphore(value: value) }
  @inline(__always)
  func tryAcquire() -> Bool { semaphore.wait(timeout: .now()) == .success }
  @inline(__always)
  func release() { semaphore.signal() }
  #endif
}

/// Background serial queue for off-owner resource retirement and linguistic
/// word-boundary work. Runs inline on single-threaded WASI.
final class EngineBackgroundQueue: @unchecked Sendable {
  enum Priority { case utility, userInitiated }
  #if !os(WASI)
  private let queue: DispatchQueue
  init(label: String, priority: Priority) {
    let qos: DispatchQoS = priority == .utility ? .utility : .userInitiated
    self.queue = DispatchQueue(label: label, qos: qos)
  }
  func async(_ body: @escaping @Sendable () -> Void) {
    queue.async(execute: body)
  }
  #if DEBUG
  func drainForTesting() { queue.sync {} }
  func drainForTesting(timeoutSeconds: Int) -> Bool {
    let finished = DispatchSemaphore(value: 0)
    queue.async { finished.signal() }
    return finished.wait(timeout: .now() + .seconds(timeoutSeconds)) == .success
  }
  func withPausedForTesting(onEnter: (() -> Void)? = nil, onLeave: (() -> Void)? = nil, _ body: () -> Void) {
    let entered = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    queue.async { entered.signal(); resume.wait() }
    entered.wait()
    onEnter?()
    defer {
      onLeave?()
      resume.signal()
    }
    body()
  }
  #endif
  #else
  init(label: String, priority: Priority) {}
  func async(_ body: @escaping @Sendable () -> Void) { body() }
  #if DEBUG
  func drainForTesting() {}
  func drainForTesting(timeoutSeconds: Int) -> Bool { true }
  func withPausedForTesting(onEnter: (() -> Void)? = nil, onLeave: (() -> Void)? = nil, _ body: () -> Void) {
    onEnter?()
    defer { onLeave?() }
    body()
  }
  #endif
  #endif
}
