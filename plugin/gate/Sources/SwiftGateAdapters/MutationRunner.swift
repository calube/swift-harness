import Foundation
import SwiftGateDomain

public enum MutantBuildResult: Sendable, Equatable {
  case built
  /// The compiler rejected the code; `log` is the tail of its output.
  case failed(log: String)
  /// The build tool could not run: not evidence about the code.
  case unavailable(String)
}

public enum MutantTestResult: Sendable, Equatable {
  case passed(executed: Int)
  /// Failing test ids (`Target.Suite/test`), empty when the process died before reporting.
  case failed(failingTests: [String])
  case timedOut(after: Duration)
  case unavailable(String)
}

/// Builds and runs one package's tests inside a scratch tree. Build and test are separate so a
/// mutant that does not compile is told apart from one the tests kill, and so the per-mutant
/// timeout bounds only the test run.
public protocol MutationToolchain: Sendable {
  func buildTests(root: URL, packageDirectory: String) async -> MutantBuildResult

  /// - Parameter reportPath: absolute XCTest xUnit path; Swift Testing's lands beside it.
  func test(root: URL, selection: HostTestSelection, timeout: Duration, reportPath: String) async
    -> (result: MutantTestResult, elapsed: Duration)

  /// This toolchain with each build and test run bounded to `jobs` compile jobs and parallel test
  /// processes, for a worker sharing the machine with others.
  func sharing(jobs: Int) -> any MutationToolchain
}

/// ``MutationToolchain`` over `swift build --build-tests` and `swift test --skip-build`.
///
/// Builds carry no debug information: nothing reads a mutant's symbols, and producing them runs
/// `dsymutil` over every test bundle, which with several workers at once can wedge the machine.
public struct LiveMutationToolchain: MutationToolchain {
  private let runner: any ProcessRunner
  private let executable: String
  private let buildTimeout: Duration
  /// `nil` leaves SwiftPM's default of one per core.
  private var jobs: Int?

  static let noDebugInformation = ["-debug-info-format", "none"]

  public init(
    runner: any ProcessRunner, executable: String = "swift", buildTimeout: Duration = .seconds(900)
  ) {
    self.runner = runner
    self.executable = executable
    self.buildTimeout = buildTimeout
  }

  public func sharing(jobs: Int) -> any MutationToolchain {
    var shared = self
    shared.jobs = max(1, jobs)
    return shared
  }

  public func buildTests(root: URL, packageDirectory: String) async -> MutantBuildResult {
    let output: ProcessOutput
    do {
      output = try await runner.run(
        ProcessInvocation(
          executable: executable,
          // The committed pins are the only ones this scratch tree may trust; an unresolvable
          // pin must fail the build, never resolve to something else and rewrite the lockfile.
          arguments: ["build", "--build-tests", "--only-use-versions-from-resolved-file"]
            + Self.noDebugInformation + (jobs.map { ["--jobs", "\($0)"] } ?? []),
          workingDirectory: Self.directory(root, packageDirectory), timeout: buildTimeout))
    } catch {
      return .unavailable("swift build: \(error)")
    }
    guard output.status.isSuccess else {
      return .failed(log: Self.tail(output.stdout.text + output.stderr.text))
    }
    return .built
  }

  public func test(
    root: URL, selection: HostTestSelection, timeout: Duration, reportPath: String
  ) async -> (result: MutantTestResult, elapsed: Duration) {
    let swiftTestingPath = LiveSwiftPM.swiftTestingReportPath(for: reportPath)
    for path in [reportPath, swiftTestingPath] { try? FileManager.default.removeItem(atPath: path) }
    try? FileManager.default.createDirectory(
      at: URL(filePath: reportPath).deletingLastPathComponent(), withIntermediateDirectories: true)
    let output: ProcessOutput
    do {
      output = try await runner.run(
        ProcessInvocation(
          executable: executable,
          arguments: ["test", "--skip-build", "--parallel"]
            + (jobs.map { ["--num-workers", "\($0)"] } ?? []) + Self.noDebugInformation + [
              "--xunit-output", reportPath, "--filter", selection.filter,
            ],
          // The snapshot library's default silently records missing references and passes.
          environmentOverlay: ["SNAPSHOT_TESTING_RECORD": "never"],
          workingDirectory: Self.directory(root, selection.packagePath), timeout: timeout))
    } catch {
      if case .timedOut(_, let after, _, _) = error { return (.timedOut(after: after), after) }
      return (.unavailable("swift test: \(error)"), .zero)
    }
    let cases = [reportPath, swiftTestingPath].flatMap { path -> [XUnitTestCase] in
      guard let data = FileManager.default.contents(atPath: path) else { return [] }
      return (try? XUnitReport.parse(data)) ?? []
    }
    guard output.status.isSuccess else {
      let failing = cases.compactMap { testCase -> String? in
        guard case .failed = testCase.outcome else { return nil }
        return "\(testCase.className)/\(testCase.name)"
      }
      return (.failed(failingTests: failing), output.elapsed)
    }
    return (.passed(executed: cases.count { $0.isExecuted }), output.elapsed)
  }

  private static func directory(_ root: URL, _ packageDirectory: String) -> String {
    packageDirectory.isEmpty ? root.path : root.appending(path: packageDirectory).path
  }

  private static func tail(_ text: String) -> String {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
    let errors = lines.filter { $0.contains("error:") }
    return (errors.isEmpty ? lines.suffix(5) : errors.prefix(5)).joined(separator: "\n")
  }
}

/// How long a mutant's tests may run: a multiple of the unmutated run in the same tree, never
/// under `floor`. A mutant that loops forever is stopped here and counted as killed.
public struct MutantTimeout: Sendable, Equatable {
  public let floor: Duration
  public let multiplier: Int

  public init(floor: Duration = .seconds(20), multiplier: Int = 5) {
    self.floor = floor
    self.multiplier = max(1, multiplier)
  }

  public func limit(baseline: Duration) -> Duration { max(floor, baseline * multiplier) }
}

/// One mutant to run: the file's text before and after, and the T1 selections that exercise it.
public struct MutantJob: Sendable, Equatable {
  public let mutant: Mutant
  public let originalText: String
  public let mutatedText: String
  /// Every package's test targets depending on the mutated module. Empty: no test can kill it.
  public let selections: [HostTestSelection]

  public init(
    mutant: Mutant, originalText: String, mutatedText: String, selections: [HostTestSelection]
  ) {
    self.mutant = mutant
    self.originalText = originalText
    self.mutatedText = mutatedText
    self.selections = selections
  }
}

public struct MutationRunResult: Sendable, Equatable {
  /// In job order.
  public let results: [MutantResult]
  public let workers: Int
}

/// Runs mutants in parallel scratch worktrees, one worker per tree, so builds never share a
/// build directory. Each worker builds each package unmutated in its tree, then takes mutants as
/// ``MutantSchedule`` hands them out: write the mutant, build, run the affected tests, restore
/// the file.
///
/// A package's unmutated tests (the baseline every timeout scales from) run once, in the first
/// tree to build it, once no other worker is compiling or testing, while the others wait: every
/// tree holds the same change, and the whole suite run beside other workers fails
/// timing-sensitive tests for want of headroom, which leaves every mutant unjudged.
///
/// Trees kept from earlier runs don't share a past, so with `provesEachTree` each tree runs the
/// unmutated tests itself, still 1 tree at a time. Without that, something left in 1 of them that
/// fails a test on its own would count every mutant there as killed.
public struct MutationRunner: Sendable {
  private let scratch: any ScratchWorktrees
  private let toolchain: any MutationToolchain
  private let workers: Int
  private let timeout: MutantTimeout
  private let baselineTimeout: Duration
  private let provesEachTree: Bool

  public init(
    scratch: any ScratchWorktrees, toolchain: any MutationToolchain, workers: Int,
    timeout: MutantTimeout = MutantTimeout(), baselineTimeout: Duration = .seconds(900),
    provesEachTree: Bool = false
  ) {
    self.scratch = scratch
    self.toolchain = toolchain
    self.workers = max(1, workers)
    self.timeout = timeout
    self.baselineTimeout = baselineTimeout
    self.provesEachTree = provesEachTree
  }

  /// - Parameters:
  ///   - tree: what every worker's scratch tree holds (the change, uncommitted work included).
  ///   - projectPrefix: where the project sits inside the tree (`""` at its toplevel); mutant
  ///     files and package paths are relative to the project.
  ///   - reportDirectory: where each worker writes its test reports.
  public func run(
    _ jobs: [MutantJob], tree: ScratchTreeRequest, projectPrefix: String, reportDirectory: URL
  ) async -> MutationRunResult {
    var results = [MutantOutcome?](repeating: nil, count: jobs.count)
    let pending = jobs.indices.filter { !jobs[$0].selections.isEmpty }
    for index in jobs.indices where jobs[index].selections.isEmpty { results[index] = .noTests }
    let workerCount = min(workers, pending.count)
    var scratchFailure: String?
    if workerCount > 0 {
      let baselines = BaselineRuns()
      let machine = Machine()
      let queue = MutantQueue(
        pending, packages: pending.map { Set(jobs[$0].selections.map(\.packagePath)) })
      let finished = await withTaskGroup(of: WorkerOutput.self) { group in
        for worker in 1...workerCount {
          group.addTask {
            await work(
              worker, jobs: jobs, queue: queue, baselines: baselines, machine: machine, tree: tree,
              projectPrefix: projectPrefix,
              reportDirectory: reportDirectory.appending(path: "worker-\(worker)"))
          }
        }
        var outputs: [WorkerOutput] = []
        for await output in group { outputs.append(output) }
        return outputs
      }
      for output in finished {
        for (index, outcome) in output.outcomes { results[index] = outcome }
        if let failure = output.failure { scratchFailure = failure }
      }
    }
    let reason = scratchFailure ?? "no worker ran this mutant"
    return MutationRunResult(
      results: jobs.indices.map { index in
        MutantResult(mutant: jobs[index].mutant, outcome: results[index] ?? .noEvidence(reason))
      },
      workers: workerCount)
  }

  private struct WorkerOutput: Sendable {
    var outcomes: [(Int, MutantOutcome)] = []
    var failure: String?
  }

  private func work(
    _ worker: Int, jobs: [MutantJob], queue: MutantQueue, baselines shared: BaselineRuns,
    machine: Machine, tree: ScratchTreeRequest, projectPrefix: String, reportDirectory: URL
  ) async -> WorkerOutput {
    do throws(ScratchWorktreeError) {
      return try await scratch.withScratchTree(tree) { toplevel in
        let root = projectPrefix.isEmpty ? toplevel : toplevel.appending(path: projectPrefix)
        var output = WorkerOutput()
        var baselines: [String: Baseline] = [:]
        var reportIndex = 0
        func reportPath(_ selection: HostTestSelection) -> String {
          reportIndex += 1
          return reportDirectory.appending(
            path: "\(reportIndex)-\(HostTestRunner.fileStem(selection.packagePath)).xml"
          ).path
        }
        while let index = await queue.next(worker: worker) {
          let job = jobs[index]
          for selection in job.selections where baselines[baselineKey(selection)] == nil {
            baselines[baselineKey(selection)] = await baseline(
              selection, root: root, reportPath: reportPath(selection), shared: shared,
              machine: machine)
          }
          let outcome = await run(
            job, root: root, baselines: baselines, machine: machine, reportPath: reportPath)
          output.outcomes.append((index, outcome.outcome))
          if let failure = outcome.fatal {
            output.failure = failure
            await queue.finish(worker: worker)
            break
          }
        }
        return output
      }
    } catch {
      return WorkerOutput(failure: "scratch worktree: \(error)")
    }
  }

  private func baseline(
    _ selection: HostTestSelection, root: URL, reportPath: String, shared: BaselineRuns,
    machine: Machine
  ) async -> Baseline {
    let toolchain = toolchain
    let built = await machine.sharing {
      await toolchain.buildTests(root: root, packageDirectory: selection.packagePath)
    }
    switch built {
    case .failed(let log):
      return .broken("\(selection.packagePath) does not build unmutated: \(log)")
    case .unavailable(let reason): return .broken(reason)
    case .built: break
    }
    let timeout = baselineTimeout
    let measure = { @Sendable () async -> Baseline in
      let (result, elapsed) = await machine.alone {
        await toolchain.test(
          root: root, selection: selection, timeout: timeout, reportPath: reportPath)
      }
      return Self.baseline(selection, result: result, elapsed: elapsed)
    }
    if provesEachTree { return await measure() }
    return await shared.baseline(for: selection.packagePath, measure)
  }

  /// What 1 unmutated run in a tree vouches for: the package, or with ``provesEachTree`` only the
  /// tests it ran, since a mutant in another module may be judged by others.
  private func baselineKey(_ selection: HostTestSelection) -> String {
    provesEachTree ? "\(selection.packagePath) \(selection.filter)" : selection.packagePath
  }

  private static func baseline(
    _ selection: HostTestSelection, result: MutantTestResult, elapsed: Duration
  ) -> Baseline {
    switch result {
    case .passed: return .ready(elapsed)
    case .failed(let tests):
      return .broken(
        "\(selection.packagePath) tests fail unmutated"
          + (tests.isEmpty ? "" : ": \(tests.prefix(3).joined(separator: ", "))"))
    case .timedOut(let after):
      return .broken("\(selection.packagePath) tests time out unmutated after \(after)")
    case .unavailable(let reason): return .broken(reason)
    }
  }

  /// `fatal` stops the worker: its tree can no longer be trusted to hold the unmutated change.
  private func run(
    _ job: MutantJob, root: URL, baselines: [String: Baseline], machine: Machine,
    reportPath: (HostTestSelection) -> String
  ) async -> (outcome: MutantOutcome, fatal: String?) {
    var budgets: [Duration] = []
    for selection in job.selections {
      switch baselines[baselineKey(selection)] {
      case .ready(let elapsed): budgets.append(timeout.limit(baseline: elapsed))
      case .broken(let reason): return (.noEvidence(reason), nil)
      case nil: return (.noEvidence("no baseline for \(selection.packagePath)"), nil)
      }
    }
    let file = root.appending(path: job.mutant.file)
    guard let current = try? String(contentsOf: file, encoding: .utf8),
      current == job.originalText
    else {
      return (
        .noEvidence("the scratch tree's \(job.mutant.file) differs from the working tree"), nil
      )
    }
    do {
      try Data(job.mutatedText.utf8).write(to: file)
    } catch {
      return (.noEvidence("writing the mutant: \(error)"), nil)
    }
    let outcome = await judge(
      job, root: root, budgets: budgets, machine: machine, reportPath: reportPath)
    do {
      try Data(job.originalText.utf8).write(to: file)
    } catch {
      return (outcome, "restoring \(job.mutant.file) after a mutant: \(error)")
    }
    return (outcome, nil)
  }

  private func judge(
    _ job: MutantJob, root: URL, budgets: [Duration], machine: Machine,
    reportPath: (HostTestSelection) -> String
  ) async -> MutantOutcome {
    let toolchain = toolchain
    for selection in job.selections {
      let built = await machine.sharing {
        await toolchain.buildTests(root: root, packageDirectory: selection.packagePath)
      }
      switch built {
      case .built: continue
      case .failed(let log): return .unviable(log)
      case .unavailable(let reason): return .noEvidence(reason)
      }
    }
    var executed = 0
    for (selection, budget) in zip(job.selections, budgets) {
      let path = reportPath(selection)
      let (result, _) = await machine.sharing {
        await toolchain.test(root: root, selection: selection, timeout: budget, reportPath: path)
      }
      switch result {
      case .failed(let tests): return .killed(failingTests: tests)
      case .timedOut(let after): return .timedOut(after: after)
      case .unavailable(let reason): return .noEvidence(reason)
      case .passed(let count): executed += count
      }
    }
    return executed == 0 ? .noTests : .survived(testsRun: executed)
  }
}

private enum Baseline: Sendable {
  case ready(Duration)
  case broken(String)
}

/// Gives an unmutated test run the machine to itself: it waits for the builds and test runs in
/// flight, and what other workers start meanwhile waits for it, so workers that keep judging
/// can't hold it off.
private actor Machine {
  private var running = 0
  private var aloneQueued = 0
  private var isAlone = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  func sharing<T: Sendable>(_ work: @Sendable () async -> T) async -> T {
    while isAlone || aloneQueued > 0 { await change() }
    running += 1
    let result = await work()
    running -= 1
    wake()
    return result
  }

  func alone<T: Sendable>(_ work: @Sendable () async -> T) async -> T {
    aloneQueued += 1
    while isAlone || running > 0 { await change() }
    aloneQueued -= 1
    isAlone = true
    let result = await work()
    isAlone = false
    wake()
    return result
  }

  private func change() async { await withCheckedContinuation { waiting.append($0) } }

  private func wake() {
    let woken = waiting
    waiting = []
    for waiter in woken { waiter.resume() }
  }
}

/// Each package's unmutated test run, started by the first worker to ask and awaited by the rest.
private actor BaselineRuns {
  private var runs: [String: Task<Baseline, Never>] = [:]

  func baseline(for package: String, _ make: @escaping @Sendable () async -> Baseline) async
    -> Baseline
  {
    if let run = runs[package] { return await run.value }
    let run = Task { await make() }
    runs[package] = run
    return await run.value
  }
}

private actor MutantQueue {
  private let indices: [Int]
  private var schedule: MutantSchedule

  init(_ indices: [Int], packages: [Set<String>]) {
    self.indices = indices
    schedule = MutantSchedule(jobPackages: packages)
  }

  func next(worker: Int) -> Int? { schedule.next(worker: worker).map { indices[$0] } }

  func finish(worker: Int) { schedule.finish(worker: worker) }
}
