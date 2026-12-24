import Darwin
import Foundation
import SwiftGateDomain

/// This process's hold on the ``MachineLock``. Heavy commands it runs side by side, such as
/// `mutate` workers, share one hold: they are one run, already kept to its share by its own width.
/// The lock is free whenever none of them runs, so another run gets its turn between steps. A
/// command that needs it exclusively first waits for this run's own shared builds to end.
public actor MachineLockHolder {
  /// Longer than any healthy build ahead in the queue, short enough that a wedged one is noticed.
  public static let defaultTimeout: Duration = .seconds(30 * 60)

  private let lock: MachineLock
  private let timeout: Duration
  private let pollInterval: Duration
  private let notify: @Sendable (String) -> Void
  private var held: (descriptor: Int32, hold: MachineLock.Hold)?
  private var commands = 0
  private var announced = false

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

  /// How a command holds the lock; `nil` when it runs without it.
  public nonisolated func hold(executable: String, arguments: [String]) -> MachineLock.Hold? {
    lock.hold(executable: executable, arguments: arguments)
  }

  /// Runs `body` with the lock held. Throws without running it when the lock can't be had: the
  /// command produced no status to judge, so its gate reports blocked.
  public nonisolated func holding<T: Sendable>(
    for executable: String, as hold: MachineLock.Hold = .exclusive,
    _ body: () async throws(ProcessRunnerError) -> T
  ) async throws(ProcessRunnerError) -> T {
    try await enter(executable, hold)
    do throws(ProcessRunnerError) {
      let value = try await body()
      await leave()
      return value
    } catch {
      await leave()
      throw error
    }
  }

  private func enter(_ executable: String, _ hold: MachineLock.Hold)
    async throws(ProcessRunnerError)
  {
    let clock = ContinuousClock()
    let start = clock.now
    while true {
      if Task.isCancelled { throw .cancelled(executable: executable) }
      if held == nil, let descriptor = try take(hold, for: executable) {
        held = (descriptor, hold)
      }
      if let held, held.hold == .exclusive || hold == .shared {
        commands += 1
        if announced {
          announced = false
          let waited = (clock.now - start).components.seconds
          notify("waited \(waited) s for another heavy run on this machine")
        }
        return
      }
      guard clock.now - start < timeout else {
        throw .launchFailed(
          executable: executable,
          reason: "another heavy run on this machine held \(lock.path) for \(timeout)")
      }
      if !announced {
        announced = true
        notify(
          held == nil
            ? "waiting for another heavy run on this machine to release \(lock.path)"
            : "waiting for this run's own builds, then for \(lock.path)")
      }
      // A cancelled sleep returns at once; the top of the loop reports it.
      try? await Task.sleep(for: pollInterval)  // swiftgate:allow det.task-sleep — queue poll
    }
  }

  /// `nil` while another process has it.
  private func take(
    _ hold: MachineLock.Hold, for executable: String
  ) throws(ProcessRunnerError) -> Int32? {
    // Read only, because the file may belong to another user of the machine. Closed on exec, or a
    // daemon the build leaves behind would keep the lock.
    let fd = open(lock.path, O_RDONLY | O_CREAT | O_CLOEXEC, 0o666)
    guard fd >= 0 else { throw unusable(errno, for: executable) }
    if flock(fd, (hold == .shared ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 { return fd }
    let code = errno
    close(fd)
    guard code == EWOULDBLOCK || code == EINTR else { throw unusable(code, for: executable) }
    return nil
  }

  private func leave() {
    commands -= 1
    guard commands == 0, let held else { return }
    self.held = nil
    close(held.descriptor)
  }

  private func unusable(_ code: Int32, for executable: String) -> ProcessRunnerError {
    .launchFailed(
      executable: executable,
      reason: "can't take the machine lock \(lock.path): \(String(cString: strerror(code)))")
  }
}

/// The machine lock of this process's heavy commands, bound once by the CLI's entry point.
/// ``LiveProcessRunner`` honours it for every adapter, so a new build path can't forget to.
public enum MachineLockScope {
  @TaskLocal public static var current: MachineLockHolder?
}
