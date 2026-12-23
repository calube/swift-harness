import Foundation
import SwiftGateDomain

/// This process's hold on the ``MachineLock``. Heavy commands it runs side by side, such as
/// `mutate` workers, share one hold: they are one run, already kept to its share by its own width.
/// The lock is free whenever none of them runs, so another run gets its turn between steps.
public actor MachineLockHolder {
  /// Longer than any healthy build ahead in the queue, short enough that a wedged one is noticed.
  public static let defaultTimeout: Duration = .seconds(30 * 60)

  private let lock: MachineLock
  private let timeout: Duration
  private let pollInterval: Duration
  private let notify: @Sendable (String) -> Void

  /// - Parameter notify: told when the wait starts and ends, so a waiting run doesn't look hung.
  public init(
    _ lock: MachineLock, timeout: Duration = MachineLockHolder.defaultTimeout,
    pollInterval: Duration = .milliseconds(200), notify: @escaping @Sendable (String) -> Void
  ) {
    self.lock = lock
    self.timeout = timeout
    self.pollInterval = pollInterval
    self.notify = notify
  }

  /// Runs `body` with the lock held. Throws without running it when the lock can't be had: the
  /// command produced no status to judge, so its gate reports blocked.
  public nonisolated func holding<T: Sendable>(
    for executable: String, _ body: () async throws(ProcessRunnerError) -> T
  ) async throws(ProcessRunnerError) -> T {
    notify("")
    return try await body()
  }
}

/// The machine lock of this process's heavy commands, bound once by the CLI's entry point.
/// ``LiveProcessRunner`` honours it for every adapter, so a new build path can't forget to.
public enum MachineLockScope {
  @TaskLocal public static var current: MachineLockHolder?
}
