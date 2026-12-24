import Darwin
import Foundation
import SwiftGateAdapters
import SwiftGateDomain
import SwiftGateTestSupport
import Synchronization
import Testing

@Suite("MachineLockHolder", .timeLimit(.minutes(5)))
struct MachineLockHolderTests {
  /// Long enough that a wait the test ends itself never runs out on a loaded machine.
  static let ample = Duration.seconds(3600)

  final class Notes: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    let appended = AsyncStream<Void>.makeStream()
    func add(_ line: String) {
      lines.withLock { $0.append(line) }
      appended.continuation.yield()
    }
  }

  final class Flag: Sendable {
    private let raised = Atomic<Bool>(false)
    var isRaised: Bool { raised.load(ordering: .acquiring) }
    func raise() { raised.store(true, ordering: .releasing) }
  }

  let path = TestTemporaryDirectory.root
    .appending(path: "swiftgate-machine-\(UUID().uuidString).lock").path

  func holder(timeout: Duration = Self.ample, notes: Notes = Notes()) throws -> MachineLockHolder {
    MachineLockHolder(
      try #require(MachineLock(path: path)), timeout: timeout, pollInterval: .milliseconds(5)
    ) { notes.add($0) }
  }

  /// Another process's hold: `flock` belongs to the open file, so a second open is a stranger.
  func takeElsewhere(_ mode: Int32 = LOCK_EX) -> Int32? {
    let fd = open(path, O_RDONLY | O_CREAT | O_CLOEXEC, 0o666)
    guard fd >= 0 else { return nil }
    guard flock(fd, mode | LOCK_NB) == 0 else {
      close(fd)
      return nil
    }
    return fd
  }

  func isFree() -> Bool {
    guard let fd = takeElsewhere() else { return false }
    close(fd)
    return true
  }

  /// Polled, because a child some other test is starting this instant holds a copy of every open
  /// descriptor until it execs.
  func comesFree() async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(10)
    while clock.now < deadline {
      if isFree() { return true }
      await Task.yield()
    }
    return false
  }

  @Test(
    "the lock is held while a command runs and free after it returns or throws — catches two runs building together, or a failed build keeping the machine"
  )
  func heldOnlyWhileRunning() async throws {
    defer { unlink(path) }
    let notes = Notes()
    let holder = try holder(notes: notes)
    let freeInside = try await holder.holding(for: "swift") { isFree() }
    #expect(!freeInside)
    #expect(await comesFree())

    let failure = ProcessRunnerError.launchFailed(executable: "swift", reason: "gone")
    await #expect(throws: failure) {
      try await holder.holding(for: "swift") { () async throws(ProcessRunnerError) in
        throw failure
      }
    }
    #expect(await comesFree())
    #expect(notes.all.isEmpty)
  }

  @Test(
    "a command waits for another run's hold and says so — catches a build started beside another session's, or a silent wait that looks hung"
  )
  func waitsForAnotherRun() async throws {
    defer { unlink(path) }
    let notes = Notes()
    let holder = try holder(notes: notes)
    let other = try #require(takeElsewhere())
    let started = Flag()

    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        try await holder.holding(for: "swift") { started.raise() }
      }
      #expect(await notes.appended.stream.receivedBeforeTimeout())
      #expect(!started.isRaised)
      close(other)
      try await group.waitForAll()
    }

    #expect(started.isRaised)
    #expect(notes.all.count == 2)
    #expect(notes.all.first?.contains(path) == true)
    #expect(notes.all.last?.hasPrefix("waited ") == true)
  }

  @Test(
    "a lock that never comes free blocks the command without running it — catches a wait with no end, or a build that starts anyway"
  )
  func timesOut() async throws {
    defer { unlink(path) }
    let other = try #require(takeElsewhere())
    defer { close(other) }
    let ran = Flag()
    let holder = try holder(timeout: .milliseconds(20))

    let error = await #expect(throws: ProcessRunnerError.self) {
      try await holder.holding(for: "swift") { ran.raise() }
    }

    guard case .launchFailed("swift", let reason) = error else {
      Issue.record("not a launch failure: \(String(describing: error))")
      return
    }
    #expect(reason.contains(path))
    #expect(error?.verdict == .blocked)
    #expect(!ran.isRaised)
  }

  @Test(
    "commands side by side share one hold, kept until the last ends — catches mutate workers queueing on their own run, or the lock dropped under one still building"
  )
  func sideBySideCommandsShare() async throws {
    defer { unlink(path) }
    let holder = try holder(timeout: .milliseconds(20))
    let freeAfterInner = try await holder.holding(for: "swift") {
      () async throws(ProcessRunnerError) in
      try await holder.holding(for: "xcodebuild") {}
      return isFree()
    }
    #expect(!freeAfterInner)
    #expect(await comesFree())
  }

  @Test(
    "a shared hold goes beside another run's and keeps an exclusive one out — catches builds queueing though they may share, or a simulator test beside a build"
  )
  func sharedBesideShared() async throws {
    defer { unlink(path) }
    let other = try #require(takeElsewhere(LOCK_SH))
    let holder = try holder(timeout: .milliseconds(20))
    let ranBeside = try await holder.holding(for: "swift", as: .shared) { true }
    #expect(ranBeside)
    await #expect(throws: ProcessRunnerError.self) {
      try await holder.holding(for: "xcodebuild", as: .exclusive) {}
    }
    close(other)
    let keptOut = try await holder.holding(for: "swift", as: .shared) { !isFree() }
    #expect(keptOut)
  }

  @Test(
    "an exclusive command waits for its own run's shared build, and says so — catches a simulator test started beside its own run's build, or a wait blamed on another run"
  )
  func waitsForOwnBuild() async throws {
    defer { unlink(path) }
    let notes = Notes()
    let holder = try holder(notes: notes)
    let testing = Flag()

    try await withThrowingTaskGroup(of: Void.self) { group in
      try await holder.holding(for: "swift", as: .shared) {
        group.addTask {
          try await holder.holding(for: "xcodebuild", as: .exclusive) { testing.raise() }
        }
        while notes.all.isEmpty, !testing.isRaised { await Task.yield() }
        #expect(!testing.isRaised)
      }
      try await group.waitForAll()
    }

    #expect(testing.isRaised)
    #expect(notes.all.first?.contains("own builds") == true)
  }

  @Test(
    "a cancelled wait ends as cancelled and leaves the lock alone — catches a stopped run that builds once its turn comes"
  )
  func cancelledWait() async throws {
    defer { unlink(path) }
    let notes = Notes()
    let holder = try holder(notes: notes)
    let other = try #require(takeElsewhere())
    let ran = Flag()

    let waiting = Task {
      try await holder.holding(for: "swift") { ran.raise() }
    }
    #expect(await notes.appended.stream.receivedBeforeTimeout())
    waiting.cancel()
    let error = await #expect(throws: ProcessRunnerError.self) { try await waiting.value }
    #expect(error == .cancelled(executable: "swift"))

    #expect(!ran.isRaised)
    close(other)
    #expect(await comesFree())
  }

  @Test(
    "a lock file that can't be opened blocks the command by name — catches a build that runs unlocked when its lock is misconfigured"
  )
  func unusableFile() async throws {
    let missing = "\(path)-missing/heavy.lock"
    let holder = MachineLockHolder(try #require(MachineLock(path: missing))) { _ in }
    let error = await #expect(throws: ProcessRunnerError.self) {
      try await holder.holding(for: "swift") {}
    }
    guard case .launchFailed("swift", let reason) = error else {
      Issue.record("not a launch failure: \(String(describing: error))")
      return
    }
    #expect(reason.contains(missing))
  }
}
