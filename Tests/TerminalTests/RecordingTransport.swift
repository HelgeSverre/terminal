import Foundation
import TerminalHost

/// A far end in place of a process: it records what the session asks of it,
/// and a test plays the program through `connection`.
final class RecordingTransport: TerminalTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var storedConnection: TerminalConnection?
  private var storedSent = Data()
  private var storedSizes: [[Int]] = []
  private var storedCloses = 0
  private var storedStarts = 0
  var connection: TerminalConnection? { lock.lock(); defer { lock.unlock() }; return storedConnection }
  var sent: String { lock.lock(); defer { lock.unlock() }; return String(decoding: storedSent, as: UTF8.self) }
  var sentBytes: Data { lock.lock(); defer { lock.unlock() }; return storedSent }
  var sizes: [[Int]] { lock.lock(); defer { lock.unlock() }; return storedSizes }
  var closes: Int { lock.lock(); defer { lock.unlock() }; return storedCloses }
  var starts: Int { lock.lock(); defer { lock.unlock() }; return storedStarts }
  /// Forgets what was sent so far.
  func clear() { lock.lock(); storedSent.removeAll(); lock.unlock() }

  func start(_ connection: TerminalConnection, columns: Int, rows: Int) {
    lock.lock(); storedConnection = connection; storedStarts += 1; storedSizes.append([columns, rows]); lock.unlock()
  }
  func send(_ bytes: Data) { lock.lock(); storedSent.append(bytes); lock.unlock() }
  func resize(columns: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) {
    lock.lock(); storedSizes.append([columns, rows, pixelWidth, pixelHeight]); lock.unlock()
  }
  func close() { lock.lock(); storedCloses += 1; storedConnection = nil; lock.unlock() }
}
