import Darwin
import Foundation
import SwiftGateDomain
import Synchronization

/// Runs processes with `posix_spawn` rather than `Foundation.Process` because the child must lead
/// its own process group: on timeout or cancellation the whole group is signalled, so grandchildren
/// (compilers, test runners, simulators) cannot survive and keep the output pipes open forever.
///
/// Each run blocks one dedicated thread (not a cooperative-pool thread) for its lifetime.
public struct LiveProcessRunner: ProcessRunner {
  private let baseEnvironment: [String: String]
  private let terminationGracePeriod: Duration
  private let postExitDrainLimit: Duration
  private let now: @Sendable () -> ContinuousClock.Instant

  /// `/usr/bin/git` is an `xcrun` shim that exports these into every git hook. Inherited by
  /// `swift`/`xcodebuild`, `SDKROOT` points builds at the CommandLineTools SDK instead of the
  /// pinned Xcode's, and the changed build settings rebuild every package from scratch.
  static let droppedVariables: Set<String> = ["SDKROOT", "CPATH", "LIBRARY_PATH"]

  /// - Parameters:
  ///   - baseEnvironment: the environment every invocation's overlay is applied to, minus
  ///     ``droppedVariables``.
  ///   - terminationGracePeriod: time between SIGTERM and SIGKILL to the process group.
  ///   - postExitDrainLimit: how long to keep reading after the child exits, in case a surviving
  ///     descendant still holds the pipes open.
  ///   - now: the clock the timeout, grace period and drain limit are measured on.
  public init(
    baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
    terminationGracePeriod: Duration = .seconds(2),
    postExitDrainLimit: Duration = .seconds(2),
    now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
  ) {
    self.baseEnvironment = baseEnvironment.filter { !Self.droppedVariables.contains($0.key) }
    self.terminationGracePeriod = terminationGracePeriod
    self.postExitDrainLimit = postExitDrainLimit
    self.now = now
  }

  /// A heavy command first waits for ``MachineLockScope``'s lock, when one is bound; the wait is
  /// not part of the invocation's timeout.
  public func run(_ invocation: ProcessInvocation) async throws(ProcessRunnerError)
    -> ProcessOutput
  {
    guard let lock = MachineLockScope.current,
      let hold = lock.hold(executable: invocation.executable, arguments: invocation.arguments)
    else { return try await launch(invocation) }
    // The child runs inside this hold: a `swiftgate` it starts would wait for it forever.
    var held = invocation
    held.environmentOverlay.updateValue(nil, forKey: MachineLock.variable)
    return try await lock.holding(for: invocation.executable, as: hold) {
      [held] () async throws(ProcessRunnerError) in try await launch(held)
    }
  }

  private func launch(_ invocation: ProcessInvocation) async throws(ProcessRunnerError)
    -> ProcessOutput
  {
    let environment = effectiveEnvironment(overlay: invocation.environmentOverlay)
    let cancellation = CancellationSignal()

    let result = await withTaskCancellationHandler {
      await withCheckedContinuation {
        (continuation: CheckedContinuation<Result<ProcessOutput, ProcessRunnerError>, Never>) in
        // Resolving the executable runs `xcode-select` once per process, so it happens here too.
        let thread = Thread { [self] in
          let resolved = Result { () throws(ProcessRunnerError) -> String in
            try resolveExecutable(invocation.executable, environment: environment)
          }
          continuation.resume(
            returning: resolved.flatMap { path in
              SpawnRequest(
                path: path, invocation: invocation, environment: environment,
                terminationGracePeriod: terminationGracePeriod,
                postExitDrainLimit: postExitDrainLimit, now: now
              ).execute(cancellation: cancellation)
            })
        }
        thread.name = "swiftgate.process"
        thread.start()
      }
    } onCancel: {
      cancellation.cancel()
    }
    return try result.get()
  }

  /// Runs `invocation` on the calling thread, for a synchronous caller such as the run view's
  /// reader; the same spawn, timeout and process-group handling as ``run(_:)``.
  public func runBlocking(_ invocation: ProcessInvocation) -> Result<
    ProcessOutput, ProcessRunnerError
  > {
    let environment = effectiveEnvironment(overlay: invocation.environmentOverlay)
    return Result { () throws(ProcessRunnerError) -> String in
      try resolveExecutable(invocation.executable, environment: environment)
    }.flatMap { path in
      SpawnRequest(
        path: path, invocation: invocation, environment: environment,
        terminationGracePeriod: terminationGracePeriod, postExitDrainLimit: postExitDrainLimit,
        now: now
      ).execute(cancellation: CancellationSignal())
    }
  }

  private func effectiveEnvironment(overlay: [String: String?]) -> [String: String] {
    var environment = baseEnvironment
    for (key, value) in overlay {
      if let value {
        environment[key] = value
      } else {
        environment.removeValue(forKey: key)
      }
    }
    return environment
  }

  private func resolveExecutable(_ executable: String, environment: [String: String])
    throws(ProcessRunnerError) -> String
  {
    guard !executable.isEmpty else {
      throw .launchFailed(executable: executable, reason: "empty executable")
    }
    if executable.contains("/") { return executable }
    let searchPath = environment["PATH"] ?? ""
    for directory in searchPath.split(separator: ":") where !directory.isEmpty {
      let candidate = "\(directory)/\(executable)"
      if Self.isExecutableFile(candidate) {
        return Self.skippingXcrunShim(candidate, environment: environment)
      }
    }
    throw .launchFailed(executable: executable, reason: "not found on PATH")
  }

  /// `/usr/bin/git` is an `xcrun` shim, byte-identical to `/usr/bin/swift`: it picks the tool to
  /// launch from a lookup cache in the user's temp dir that every concurrent `git`, `swift` and
  /// `xcrun` launch on the machine reads and rewrites, and under parallel runs that lookup has
  /// launched `swift` for `git`. The developer dir's own `usr/bin/git` is the tool the shim would
  /// pick, so it runs directly; a developer dir without one keeps the shim.
  private static func skippingXcrunShim(_ path: String, environment: [String: String]) -> String {
    let requested = environment["DEVELOPER_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    guard path == "/usr/bin/git", let developer = requested ?? selectedDeveloperDirectory else {
      return path
    }
    let direct = developer + "/usr/bin/git"
    return isExecutableFile(direct) ? direct : path
  }

  /// `xcode-select -p`, read once per process: only `xcode-select -s` changes it, which no run
  /// does mid-flight. `nil` when nothing is selected. Spawned the same way as every run, so it
  /// gets `/dev/null` for stdin, no inherited descriptors, and its own process group.
  private static let selectedDeveloperDirectory: String? = {
    let tool = "/usr/bin/xcode-select"
    let request = SpawnRequest(
      path: tool,
      invocation: ProcessInvocation(executable: tool, arguments: ["-p"], timeout: .seconds(30)),
      environment: ProcessInfo.processInfo.environment, terminationGracePeriod: .seconds(2),
      postExitDrainLimit: .seconds(2), now: { ContinuousClock.now })
    guard case .success(let output) = request.execute(cancellation: CancellationSignal()),
      output.status.isSuccess
    else { return nil }
    let directory = output.stdout.text.trimmingCharacters(in: .whitespacesAndNewlines)
    return directory.isEmpty ? nil : directory
  }()

  private static func isExecutableFile(_ path: String) -> Bool {
    var info = stat()
    guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
    return access(path, X_OK) == 0
  }
}

/// Every child leads its own process group, so a signal to this process's group (Ctrl-C, or a
/// harness stopping a run) never reaches the children. Without this, a killed run leaves its
/// builds and test runners behind, and they pile up across runs until the machine wedges.
/// Signals are process-wide, so this is too; it arms itself before the first child starts.
private let liveChildGroups = ChildProcessGroups()

/// The write end of the pipe the signal handler reports to; `-1` until the handler is installed.
private let signalPipeWriteEnd = Atomic<Int32>(-1)

private final class ChildProcessGroups: Sendable {
  static let forwarded: [Int32] = [SIGTERM, SIGINT, SIGHUP]

  private let groups = Mutex<Set<pid_t>>([])

  init() {
    var fds: [Int32] = [-1, -1]
    guard pipe(&fds) == 0 else { return }
    for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
    signalPipeWriteEnd.store(fds[1], ordering: .releasing)
    let reader = fds[0]
    // A signal handler may only make async-signal-safe calls, so it hands the signal to this
    // thread, which may take the lock a spawn in progress holds.
    Thread { [self] in
      var number: Int32 = 0
      while read(reader, &number, MemoryLayout<Int32>.size) == MemoryLayout<Int32>.size {
        terminate(on: number)
      }
    }.start()
    for number in Self.forwarded {
      var action = sigaction()
      action.__sigaction_u.__sa_handler = { number in
        var number = number
        _ = write(
          signalPipeWriteEnd.load(ordering: .acquiring), &number, MemoryLayout<Int32>.size)
      }
      action.sa_flags = SA_RESTART
      sigaction(number, &action, nil)
    }
  }

  /// How long a child's tree has to exit after SIGTERM before it gets SIGKILL.
  static let killGracePeriod: Duration = .seconds(2)

  /// Signals every child's whole descendant tree, waiting out a spawn in progress so a child
  /// started this instant is signalled too, then ends this process as `number` would have. A
  /// tree still running after ``killGracePeriod``, such as a test runner that handles SIGTERM
  /// and keeps going, gets SIGKILL: nothing is left to stop it once this process is gone. The
  /// lock stays held until then, so a command that starts after its predecessor died of the
  /// SIGTERM never starts.
  private func terminate(on number: Int32) {
    groups.withLock { roots in
      var signalled = Set<pid_t>()
      for root in roots {
        signalled.formUnion(ProcessTree.terminate(root: root, signal: SIGTERM))
      }
      let deadline = ContinuousClock.now.advanced(by: Self.killGracePeriod)
      while ContinuousClock.now < deadline, signalled.contains(where: { kill(-$0, 0) == 0 }) {
        usleep(20_000)  // swiftgate:equivalent-mutant — paces the wait only
      }
      for root in roots {
        ProcessTree.terminate(root: root, signal: SIGKILL, alongside: signalled)
      }
    }
    signal(number, SIG_DFL)
    kill(getpid(), number)
  }

  /// Runs `spawn` and records the child it started as one atomic step with respect to the
  /// signal handler.
  func spawning<Failure: Error>(_ spawn: () -> Result<pid_t, Failure>) -> Result<pid_t, Failure> {
    groups.withLock { groups in
      let spawned = spawn()
      if case .success(let pid) = spawned { groups.insert(pid) }
      return spawned
    }
  }

  func remove(_ group: pid_t) { _ = groups.withLock { $0.remove(group) } }
}

private final class CancellationSignal: Sendable {
  private let flag = Atomic<Bool>(false)

  func cancel() { flag.store(true, ordering: .releasing) }
  var isCancelled: Bool { flag.load(ordering: .acquiring) }
}

private struct SpawnRequest: Sendable {
  let path: String
  let invocation: ProcessInvocation
  let environment: [String: String]
  let terminationGracePeriod: Duration
  let postExitDrainLimit: Duration
  let now: @Sendable () -> ContinuousClock.Instant

  private enum Termination {
    case none
    case timedOut
    case cancelled
  }

  func execute(cancellation: CancellationSignal) -> Result<ProcessOutput, ProcessRunnerError> {
    let executable = invocation.executable
    if cancellation.isCancelled { return .failure(.cancelled(executable: executable)) }

    let stdoutPipe: Pipe
    let stderrPipe: Pipe
    do {
      stdoutPipe = try Pipe.make()
      stderrPipe = try Pipe.make()
    } catch {
      return .failure(.launchFailed(executable: executable, reason: error.reason))
    }

    let stdin: Int32?
    do {
      stdin = try invocation.standardInput.map(Self.standardInputPipe(holding:))
    } catch {
      stdoutPipe.closeAll()
      stderrPipe.closeAll()
      return .failure(.launchFailed(executable: executable, reason: error.reason))
    }

    let start = now()
    let pid: pid_t
    let spawned = liveChildGroups.spawning {
      spawn(stdin: stdin, stdout: stdoutPipe.write, stderr: stderrPipe.write)
    }
    if let stdin { close(stdin) }
    switch spawned {
    case .success(let child): pid = child
    case .failure(let error):
      stdoutPipe.closeAll()
      stderrPipe.closeAll()
      return .failure(.launchFailed(executable: executable, reason: error.reason))
    }
    close(stdoutPipe.write)
    close(stderrPipe.write)

    var stdoutReader = StreamReader(fd: stdoutPipe.read, cap: invocation.maxCapturedBytesPerStream)
    var stderrReader = StreamReader(fd: stderrPipe.read, cap: invocation.maxCapturedBytesPerStream)
    defer {
      stdoutReader.close()
      stderrReader.close()
    }

    let deadline = start.advanced(by: invocation.timeout)
    var status: ExitStatus?
    var exitedAt: ContinuousClock.Instant?
    var termination = Termination.none
    var terminateSentAt: ContinuousClock.Instant?
    var terminatedGroups: Set<pid_t> = []
    var killSent = false

    while true {
      let now = self.now()
      if termination == .none {
        if cancellation.isCancelled {
          termination = .cancelled
        } else if status == nil, now >= deadline {
          termination = .timedOut
        }
        if termination != .none {
          terminatedGroups = ProcessTree.terminate(root: pid, signal: SIGTERM)
          terminateSentAt = now
        }
      } else if !killSent, let sent = terminateSentAt, now - sent >= terminationGracePeriod {
        ProcessTree.terminate(root: pid, signal: SIGKILL, alongside: terminatedGroups)
        killSent = true
      }

      if status == nil, let reaped = Self.reap(pid) {
        status = reaped
        exitedAt = now
      }
      if let exitedAt {
        let drained = !stdoutReader.isOpen && !stderrReader.isOpen
        let drainExpired = now - exitedAt >= postExitDrainLimit
        let waitingOnKill = termination != .none && !killSent && !drained
        if drained || (drainExpired && !waitingOnKill) { break }
      }

      Self.pollReadable(&stdoutReader, &stderrReader, timeoutMilliseconds: 20)
    }

    liveChildGroups.remove(pid)  // swiftgate:equivalent-mutant — observable only on pid reuse
    let elapsed = now() - start
    switch termination {
    case .cancelled:
      return .failure(.cancelled(executable: executable))
    case .timedOut:
      return .failure(
        .timedOut(
          executable: executable, after: invocation.timeout, stdout: stdoutReader.captured,
          stderr: stderrReader.captured))
    case .none:
      // `status` is always set here: the loop only exits after the child is reaped.
      guard let status else {
        return .failure(.launchFailed(executable: executable, reason: "child was never reaped"))
      }
      return .success(
        ProcessOutput(
          status: status, stdout: stdoutReader.captured, stderr: stderrReader.captured,
          elapsed: elapsed))
    }
  }

  /// Standard input is a pipe, and no file ever has a name for it, so a run killed midway leaves
  /// nothing behind in the temp directory. What fits in the pipe's buffer is written before the
  /// spawn; the rest is written by a thread of its own, so a child that writes a lot before it
  /// reads can't deadlock against a parent blocked on a full pipe.
  private static func standardInputPipe(holding data: Data) throws(SystemError) -> Int32 {
    var fds: [Int32] = [0, 0]
    guard pipe(&fds) == 0 else { throw SystemError(code: errno) }
    let (read, write) = (fds[0], fds[1])
    for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
    // A child that exits without reading fails the write with EPIPE instead of signalling us.
    _ = fcntl(write, F_SETNOSIGPIPE, 1)
    _ = fcntl(write, F_SETFL, fcntl(write, F_GETFL) | O_NONBLOCK)
    let written: Int
    do throws(SystemError) {
      written = try writeUntilFull(data, to: write)
    } catch {
      close(read)
      close(write)
      throw error
    }
    guard written < data.count else {
      close(write)
      return read
    }
    _ = fcntl(write, F_SETFL, fcntl(write, F_GETFL) & ~O_NONBLOCK)
    let rest = data.subdata(in: written..<data.count)
    let writer = Thread {
      _ = try? writeUntilFull(rest, to: write)
      close(write)
    }
    writer.name = "swiftgate.stdin"
    writer.start()
    return read
  }

  /// Writes from the start of `data` until it is all written or a non-blocking `fd` is full;
  /// returns how much was written. Any error but a full pipe is thrown, EPIPE included.
  private static func writeUntilFull(_ data: Data, to fd: Int32) throws(SystemError) -> Int {
    var offset = 0
    while offset < data.count {
      let count = data.withUnsafeBytes { buffer in
        Darwin.write(fd, buffer.baseAddress?.advanced(by: offset), data.count - offset)
      }
      if count >= 0 {
        offset += count
      } else if errno == EAGAIN {
        break
      } else if errno != EINTR {
        throw SystemError(code: errno)
      }
    }
    return offset
  }

  private func spawn(stdin: Int32?, stdout: Int32, stderr: Int32) -> Result<pid_t, SystemError> {
    var fileActions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&fileActions)
    defer {
      posix_spawn_file_actions_destroy(&fileActions)  // swiftgate:equivalent-mutant — memory only
    }
    if let stdin {
      posix_spawn_file_actions_adddup2(&fileActions, stdin, 0)
    } else {
      posix_spawn_file_actions_addopen(&fileActions, 0, "/dev/null", O_RDONLY, 0)
    }
    posix_spawn_file_actions_adddup2(&fileActions, stdout, 1)
    posix_spawn_file_actions_adddup2(&fileActions, stderr, 2)
    if let directory = invocation.workingDirectory {
      posix_spawn_file_actions_addchdir_np(&fileActions, directory)
    }

    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer {
      posix_spawnattr_destroy(&attributes)  // swiftgate:equivalent-mutant — frees memory only
    }
    // CLOEXEC_DEFAULT keeps unrelated descriptors (other runs' pipes) out of the child.
    let flags =
      POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
      | POSIX_SPAWN_CLOEXEC_DEFAULT
    posix_spawnattr_setflags(&attributes, Int16(flags))
    posix_spawnattr_setpgroup(&attributes, 0)
    var defaultSignals = sigset_t()
    sigfillset(&defaultSignals)
    posix_spawnattr_setsigdefault(&attributes, &defaultSignals)
    var noMask = sigset_t()
    sigemptyset(&noMask)
    posix_spawnattr_setsigmask(&attributes, &noMask)

    let argv = CStringArray([path] + invocation.arguments)
    let envp = CStringArray(environment.map { "\($0.key)=\($0.value)" }.sorted())
    defer {
      argv.free()  // swiftgate:equivalent-mutant — frees memory only
      envp.free()  // swiftgate:equivalent-mutant — frees memory only
    }

    var pid: pid_t = 0
    let rc = posix_spawn(&pid, path, &fileActions, &attributes, argv.pointers, envp.pointers)
    return rc == 0 ? .success(pid) : .failure(SystemError(code: rc))
  }

  /// `nil` while the child runs. `WNOHANG` never sleeps, so the wait can't be interrupted by a
  /// signal and needs no `EINTR` retry.
  private static func reap(_ pid: pid_t) -> ExitStatus? {
    var raw: Int32 = 0
    guard waitpid(pid, &raw, WNOHANG) == pid else { return nil }
    let signal = raw & 0x7f
    return signal == 0 ? .exited((raw >> 8) & 0xff) : .signaled(signal)
  }

  private static func pollReadable(
    _ first: inout StreamReader, _ second: inout StreamReader, timeoutMilliseconds: Int32
  ) {
    var fds: [pollfd] = []
    if first.isOpen { fds.append(pollfd(fd: first.fd, events: Int16(POLLIN), revents: 0)) }
    if second.isOpen { fds.append(pollfd(fd: second.fd, events: Int16(POLLIN), revents: 0)) }
    guard !fds.isEmpty else {
      usleep(UInt32(timeoutMilliseconds) * 1000)  // swiftgate:equivalent-mutant — paces only
      return
    }
    let ready = poll(&fds, nfds_t(fds.count), timeoutMilliseconds)
    guard ready > 0 else { return }  // swiftgate:equivalent-mutant — timeouts set no revents
    for entry in fds where entry.revents != 0 {
      if entry.fd == first.fd { first.drainAvailable() } else { second.drainAvailable() }
    }
  }
}

private struct SystemError: Error {
  let code: Int32
  var reason: String { String(cString: strerror(code)) }
}

private struct Pipe {
  let read: Int32
  let write: Int32

  static func make() throws(SystemError) -> Pipe {
    var fds: [Int32] = [0, 0]
    guard pipe(&fds) == 0 else { throw SystemError(code: errno) }
    for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
    _ = fcntl(fds[0], F_SETFL, fcntl(fds[0], F_GETFL) | O_NONBLOCK)
    return Pipe(read: fds[0], write: fds[1])
  }

  func closeAll() {
    close(read)
    close(write)
  }
}

private struct StreamReader {
  let fd: Int32
  let cap: Int
  private(set) var isOpen = true
  private(set) var captured = CapturedStream()

  init(fd: Int32, cap: Int) {
    self.fd = fd
    self.cap = cap
  }

  mutating func drainAvailable() {
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while isOpen {
      let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
      if count > 0 {
        append(buffer[0..<count])
      } else if count == 0 {
        close()
      } else if errno == EINTR {
        continue
      } else {
        if errno != EAGAIN { close() }
        return
      }
    }
  }

  mutating func close() {
    guard isOpen else { return }
    isOpen = false
    Darwin.close(fd)
  }

  private mutating func append(_ bytes: ArraySlice<UInt8>) {
    let room = max(0, cap - captured.bytes.count)
    if bytes.count > room { captured.truncated = true }
    captured.bytes.append(contentsOf: bytes.prefix(room))
  }
}

private struct CStringArray {
  let pointers: [UnsafeMutablePointer<CChar>?]

  init(_ strings: [String]) {
    pointers = strings.map { strdup($0) } + [nil]
  }

  func free() {
    for pointer in pointers { Darwin.free(pointer) }
  }
}

/// Kills a spawned process's whole descendant tree, one process group at a time — not just the
/// group it was born into. `swift test` puts its own test-runner helper (`xctest` /
/// `swiftpm-testing-helper`) in a new process group, so a plain `kill(-pid, …)` on the spawned
/// child's original group leaves that helper behind, reparented to init, still spinning on an
/// infinite-loop mutant. The machine-wide process table (the same `sysctl` `ps` reads, not
/// `proc_listchildpids`, which this process cannot always resolve for pids outside its own tree)
/// finds it regardless of which group it put itself in.
private enum ProcessTree {
  /// Sends `signal` to `root`'s own group, the group of every process descended from it, and
  /// `groups`, then returns every group it signalled. `root` leads its own group, so `-root` still
  /// reaches the members after `root` itself is reaped; a descendant in a group of its own is
  /// reparented once `root` dies and can no longer be found by walking parents, so a later signal
  /// passes the groups an earlier one returned. A group already gone is not an error: `kill` on
  /// an empty group is a no-op.
  @discardableResult
  static func terminate(root: pid_t, signal: Int32, alongside groups: Set<pid_t> = [])
    -> Set<pid_t>
  {
    let all = groups.union([root]).union(descendantGroups(of: root))
    for group in all { kill(-group, signal) }
    return all
  }

  /// The process group of every process descended from `root`, from one snapshot of the table.
  private static func descendantGroups(of root: pid_t) -> Set<pid_t> {
    var childrenByParent: [pid_t: [kinfo_proc]] = [:]
    for process in processTable() {
      childrenByParent[process.kp_eproc.e_ppid, default: []].append(process)
    }
    var groups = Set<pid_t>()
    var frontier = [root]
    while !frontier.isEmpty {
      let next = frontier.flatMap { childrenByParent[$0] ?? [] }
      groups.formUnion(next.map(\.kp_eproc.e_pgid))
      frontier = next.map(\.kp_proc.p_pid)
    }
    return groups
  }

  /// Every process on the machine. An unreadable table leaves only the groups the caller already
  /// knows (`root`'s own among them) to signal: this runs on a kill path, with nowhere to report.
  private static func processTable() -> [kinfo_proc] {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
    var size = 0
    guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0 else { return [] }
    // Processes started between the size query and the read would otherwise fail it with ENOMEM.
    size += size / 4
    var table = [kinfo_proc](
      repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
    guard sysctl(&mib, UInt32(mib.count), &table, &size, nil, 0) == 0 else { return [] }
    return Array(table.prefix(size / MemoryLayout<kinfo_proc>.stride))
  }
}
