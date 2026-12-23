import ArgumentParser
import Foundation
import SwiftGateAdapters
import SwiftGateDomain
import SwiftGateRules

/// What `build check-return` found in one task return.
struct BuildCheckReturnReport: Sendable, Equatable, Encodable {
  let command: String
  let plan: String?
  let task: String?
  /// GREEN: every claim holds. RED: at least one finding. BLOCKED: the return or the state it's
  /// checked against couldn't be read.
  let verdict: Verdict
  let findings: [TaskReturnFinding]
  /// Sources read with a degradation the verdict doesn't show, such as unreadable history lines.
  let warnings: [String]
  let message: String
  /// The full sha of the return's last commit, the branch tip `build merge` requires; `nil` when
  /// the check couldn't resolve one.
  var commit: String? = nil
  /// The answer a halt of this return recommends; `nil` when the return doesn't halt its task.
  var haltAdvice: TaskHaltAdvice? = nil
  /// The checked return's outcome, which `build merge` reads off the recorded check.
  var outcome: TaskReturn.Outcome? = nil
  /// Where the checked return now lives in the build run's returns store; `nil` when it wasn't
  /// stored: a fixer's return, a check that didn't pass, or a plan with no build run.
  var stored: String? = nil
  /// The return's `flow row:` lines, which the recorded check keeps for the final `qa run`;
  /// `nil` when it has none.
  var flowRows: [FlowRowVerdict]? = nil
}

/// The testable core of `build check-return` (spec §5.3). Reads the return, the plan's ledger and
/// newest build run, git, and the task worktree's run store and `task-status.json`, and re-runs
/// no gate. Under a plan surface it builds the task's new and changed host tests at the proof
/// bases in scratch trees it removes. The judgement itself is ``TaskReturnCheck``.
enum BuildCheckReturnRun {
  static let command = "build check-return"

  private struct Blocked: Error {
    let message: String
    init(_ message: String) { self.message = message }
  }

  /// - Parameter fix: check a fixer's return: its commits are on `<plan>/fix-<task>`, its gate
  ///   run is in the fix worktree, the tier to meet is the run preset's merge gate, and its
  ///   `review` may be `null`.
  static func run(
    file: String, plan: String?, fix: Bool = false, git: any Git,
    profile: RepositoryProfile = .owned
  ) async -> BuildCheckReturnReport {
    let blocked = { (task: String?, message: String) in
      BuildCheckReturnReport(
        command: command, plan: plan, task: task, verdict: .blocked, findings: [], warnings: [],
        message: message)
    }
    var taskReturn: TaskReturn
    do {
      taskReturn = try TaskReturnJSON.decode(try Data(contentsOf: URL(filePath: file)))
    } catch let error as DecodingError {
      return blocked(namedTask(in: file), "\(file) isn't a task return: \(describe(error))")
    } catch {
      return blocked(namedTask(in: file), "\(file) isn't a task return: \(error)")
    }
    guard let plan else {
      return blocked(taskReturn.task, "--plan is required: the slug of the task's plan")
    }
    do throws(Blocked) {
      var warnings: [String] = []
      let listed = taskReturn
      let evidence = try await gather(
        &taskReturn, plan: plan, fix: fix, git: git, profile: profile, warnings: &warnings)
      if taskReturn != listed {
        do {
          try TaskReturnJSON.encode(taskReturn).write(to: URL(filePath: file))
        } catch {
          warnings.append("the refilled commits weren't written back to \(file): \(error)")
        }
      }
      let findings = TaskReturnCheck.findings(taskReturn, evidence: evidence)
      let verdict: Verdict = findings.isEmpty ? .green : .red
      let flowRows = FlowRowVerdict.parse(notes: taskReturn.notes)
      var rules: [TaskReturnFinding.Rule] = []
      for finding in findings where !rules.contains(finding.rule) { rules.append(finding.rule) }
      return BuildCheckReturnReport(
        command: command, plan: plan, task: taskReturn.task,
        verdict: verdict, findings: findings, warnings: warnings,
        message: findings.isEmpty
          ? "task `\(taskReturn.task)`: the return matches git and the run store"
          : "task `\(taskReturn.task)`: \(findings.count) claim(s) the evidence doesn't support",
        commit: evidence.lastCommit,
        haltAdvice: await haltAdvice(
          taskReturn, verdict: verdict, rules: rules, plan: plan, fix: fix, git: git,
          profile: profile),
        outcome: taskReturn.outcome,
        flowRows: flowRows.isEmpty ? nil : flowRows)
    } catch {
      return blocked(taskReturn.task, error.message)
    }
  }

  /// The halt advice for `taskReturn` against the plan's newest build run: its time box, or its
  /// preset's budget, and when the task last went `in-progress`. A plan with no readable build
  /// run is advised as a build with no box.
  private static func haltAdvice(
    _ taskReturn: TaskReturn, verdict: Verdict, rules: [TaskReturnFinding.Rule], plan: String,
    fix: Bool, git: any Git, profile: RepositoryProfile
  ) async -> TaskHaltAdvice? {
    let now = Date()  // swiftgate:allow det.date-init — measures the box left at the check
    var startedAt: Date?
    var noNewStartsAt: Date?
    var cutoffAt: Date?
    if let store = try? await BuildRunStore.latest(plan: plan, git: git),
      let record = try? store.record()
    {
      noNewStartsAt = record.noNewStartsAt
      cutoffAt = record.cutoffAt
      if !fix, let log = try? store.events() {
        startedAt =
          log.events.compactMap { event -> Date? in
            guard case .transition(let move) = event, move.task == taskReturn.task,
              move.to == .inProgress
            else { return nil }
            return move.at
          }.last
      }
    }
    return TaskHaltAdvice.advise(
      outcome: taskReturn.outcome, verdict: verdict, rules: rules, startedAt: startedAt, now: now,
      noNewStartsAt: noNewStartsAt, cutoffAt: cutoffAt,
      unconfirmedFix: TaskHaltAdvice.isUnconfirmedFix(
        fix: fix, outcome: taskReturn.outcome, commits: taskReturn.commits,
        gateVerdict: taskReturn.gate?.verdict),
      fixRound: fix ? await fixRound(taskReturn, plan: plan, git: git, profile: profile) : nil)
  }

  /// 1 more fix round of a fixer's task, from the gate runs and before-merge `qa run`s every
  /// checkout of the clone recorded; `nil` when its gate run wasn't measured.
  static func fixRound(
    _ taskReturn: TaskReturn, plan: String, git: any Git, profile: RepositoryProfile
  ) async -> TaskHaltAdvice.FixRound? {
    guard let common = try? await git.commonDirectory(),
      let main = try? TaskWorktree(
        commonDirectory: common, plan: plan, task: taskReturn.task, profile: profile
      ).mainCheckout
    else { return nil }
    let root = URL(filePath: main, directoryHint: .isDirectory)
    return TaskHaltAdvice.FixRound.measured(
      task: taskReturn.task, gateRunID: taskReturn.gate?.runID,
      gateMilliseconds: MeasuredFinalGateReader.milliseconds(worktree: root),
      reports: QARunHistory.beforeMergeReports(worktree: root, plan: plan))
  }

  /// What ``check(file:plan:fix:git:profile:directory:)`` found and recorded.
  struct Checked: Equatable {
    let report: BuildCheckReturnReport
    /// Why the verdict went unrecorded, for stderr; empty when it was recorded or telemetry is
    /// off.
    let notRecorded: [String]
  }

  /// ``run(file:plan:fix:git:profile:)``; a task's GREEN return then stored in the plan's newest
  /// build run's returns store, and the verdict recorded as `build.return-checked` in the main
  /// checkout's store, the one `directory` belongs to. A GREEN return that can't be stored is
  /// BLOCKED: dependents' packs would find no notes.
  static func check(
    file: String, plan: String?, fix: Bool = false, git: any Git,
    profile: RepositoryProfile = .owned,
    directory: String = FileManager.default.currentDirectoryPath
  ) async -> Checked {
    var report = await run(file: file, plan: plan, fix: fix, git: git, profile: profile)
    if report.verdict == .green, !fix {
      do throws(Blocked) {
        report.stored = try await store(file: file, report: report, git: git)
      } catch {
        report = BuildCheckReturnReport(
          command: command, plan: report.plan, task: report.task, verdict: .blocked,
          findings: [], warnings: report.warnings, message: error.message)
      }
    }
    return Checked(
      report: report,
      notRecorded: await record(
        report, fix: fix, git: git, profile: profile, directory: directory))
  }

  /// Writes `file`'s bytes, atomically and over any return already there, to the plan's newest
  /// build run's `returns/<task>.json`, so the orchestrator never copies a store file itself.
  /// Returns that path, or `nil` for a plan with no build run, which ``record`` names.
  private static func store(file: String, report: BuildCheckReturnReport, git: any Git)
    async throws(Blocked) -> String?
  {
    guard let task = report.task, let plan = report.plan, RunID.isValid(task) else {
      throw Blocked("the return passed but names no task it can be stored under")
    }
    let run: BuildRunStore?
    do {
      run = try await BuildRunStore.latest(plan: plan, git: git)
    } catch {
      throw Blocked("the return passed but plan `\(plan)`'s build runs can't be listed: \(error)")
    }
    guard let run else { return nil }
    let destination = run.layout.returnFile(task: task)
    do {
      let bytes = try Data(contentsOf: URL(filePath: file))
      try FileManager.default.createDirectory(
        atPath: run.layout.returnsDirectory, withIntermediateDirectories: true)
      try bytes.write(to: URL(filePath: destination), options: .atomic)
    } catch {
      throw Blocked(
        "the return passed but wasn't stored at \(destination), where dependents' packs read "
          + "its notes: \(error)")
    }
    return destination
  }

  /// Appends `report` to the plan's newest build run as a `return-check` event, which `build
  /// merge` reads, then writes it as `build.return-checked` under the same id when telemetry is
  /// on. Returns why either went unwritten, except telemetry being off: a verdict on no task or no
  /// build run has nothing to name, and a failed write never changes the verdict.
  private static func record(
    _ report: BuildCheckReturnReport, fix: Bool, git: any Git, profile: RepositoryProfile,
    directory: String
  ) async -> [String] {
    let notRecorded = "the verdict wasn't recorded"
    guard let task = report.task else {
      return ["\(notRecorded): the return names no task (\(report.message))"]
    }
    guard let plan = report.plan else {
      return ["\(notRecorded): no --plan names the task's plan"]
    }
    guard RunID.isValid(task) else { return ["\(notRecorded): task `\(task)` isn't an id"] }
    let store: BuildRunStore
    do {
      guard let latest = try await BuildRunStore.latest(plan: plan, git: git) else {
        return ["\(notRecorded): plan `\(plan)` has no build run"]
      }
      store = latest
    } catch {
      return ["\(notRecorded): listing plan `\(plan)`'s build runs: \(error)"]
    }
    let buildRun = store.runID
    let eventID = UUID().uuidString  // swiftgate:allow det.uuid-init — an id need only be unique
    let now = Date()  // swiftgate:allow det.date-init — stamps the check
    var rules: [TaskReturnFinding.Rule] = []
    for finding in report.findings where !rules.contains(finding.rule) {
      rules.append(finding.rule)
    }
    do throws(BuildRunStoreError) {
      try await store.append(
        .returnCheck(
          .init(
            task: task, fix: fix, verdict: report.verdict, commit: report.commit,
            checkID: eventID, rules: rules, at: now, outcome: report.outcome,
            flowRows: report.flowRows ?? [])))
    } catch {
      return [
        "\(notRecorded) in build run \(buildRun), so `build merge` will refuse this return: "
          + "\(error)"
      ]
    }
    let root: URL
    switch await BuildHaltRun.store(command: command, directory: directory) {
    case .refused(let refused): return [refused.stderr.trimmingCharacters(in: .newlines)]
    case .found(_, false): return []
    case .found(let found, true): root = found
    }
    var roots = [root.path, root.resolvingSymlinksInPath().path, directory]
    if let common = try? await git.commonDirectory(),
      let worktree = try? TaskWorktree(
        commonDirectory: common, plan: plan, task: fix ? "fix-\(task)" : task, profile: profile)
    {
      roots.append(worktree.path)
      roots.append(URL(filePath: worktree.path).resolvingSymlinksInPath().path)
    }
    roots.append(URL(filePath: directory).resolvingSymlinksInPath().path)
    let event = HarnessEvent(
      eventID: eventID, time: now,
      source: HarnessEventSource(route: nil),
      payload: .buildReturnChecked(
        .scrubbed(
          buildRun: buildRun, task: task, fix: fix, verdict: report.verdict,
          findings: report.findings, message: report.message, roots: roots)))
    do throws(HarnessEventWriteError) {
      try HarnessEventFiles(root: root).append(event)
    } catch {
      return ["\(notRecorded): \(error)"]
    }
    return []
  }

  /// Refills `taskReturn`'s commits from its branch when 1 doesn't resolve, or a ready-to-merge
  /// return lists none, so the check judges the commits the branch holds.
  private static func gather(
    _ taskReturn: inout TaskReturn, plan slug: String, fix: Bool, git: any Git,
    profile: RepositoryProfile, warnings: inout [String]
  ) async throws(Blocked) -> TaskReturnEvidence {
    let store: PlanStateStore
    do throws(PlanStateStoreError) {
      store = try await PlanStateStore.locate(slug: slug, git: git)
    } catch {
      throw Blocked("can't locate plan `\(slug)`: \(error)")
    }
    let ledger: Ledger
    do throws(PlanStateStoreError) {
      ledger = try store.ledger()
    } catch {
      throw Blocked("\(error)")
    }
    guard let task = ledger.tasks.first(where: { $0.id == taskReturn.task }) else {
      throw Blocked("plan `\(slug)` has no task `\(taskReturn.task)`")
    }
    let (taskGate, taskProof) = try await taskGate(
      of: task, plan: store.plan, slug: slug, fix: fix, profile: profile, git: git)
    let names: TaskWorktree
    do {
      names = try TaskWorktree(
        commonDirectory: try await git.commonDirectory(), plan: slug,
        task: fix ? "fix-\(task.id)" : task.id, profile: profile)
    } catch {
      throw Blocked("can't name task `\(task.id)`'s worktree: \(error)")
    }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: names.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      throw Blocked("task `\(task.id)` has no worktree at \(names.path)")
    }
    let worktree = URL(filePath: names.path, directoryHint: .isDirectory)
    let branchRef = "refs/heads/\(names.branch)"
    let branchTip: String?
    do {
      branchTip = try await git.revision(branchRef)
    } catch {
      throw Blocked("reading branch \(names.branch): \(error)")
    }
    var commits: [String: TaskReturnEvidence.CommitState] = [:]
    var outside: [String] = []
    var changed: [String] = []
    var surface: TaskReturnEvidence.CommitState?
    var manifests: PlanSurfaceManifests?
    var testBuild: ProofBaseTestBuild?
    var lastCommit: String?
    var addedTests: [TaskReturnEvidence.AddedTest] = []
    let planSurface = try planSurfaceCommit(store, warnings: &warnings)
    if let branchTip {
      for commit in taskReturn.commits {
        commits[commit] = try await state(of: commit, onBranchAt: branchTip, git: git)
      }
      if let refilled = try await refill(
        taskReturn, states: commits, tip: branchTip, names: names, git: git)
      {
        warnings.append(
          refilled.notes.split(separator: "\n").last.map(String.init) ?? "commits refilled")
        taskReturn = refilled
        commits = [:]
        for commit in taskReturn.commits {
          commits[commit] = try await state(of: commit, onBranchAt: branchTip, git: git)
        }
      }
      if let last = taskReturn.commits.last, commits[last] == .onBranch {
        do {
          lastCommit = try await git.revision(last)
        } catch {
          throw Blocked("reading commit \(last): \(error)")
        }
      }
      if let surfaceCommit = taskReturn.surfaceCommit {
        surface = try await state(of: surfaceCommit, onBranchAt: branchTip, git: git)
      }
      changed = try await branchChanges(tip: branchTip, base: names.baseBranch, git: git)
      if let planSurface {
        manifests = try await surfaceManifests(
          changed, surface: planSurface, tip: branchTip, git: git)
        if changed.contains(where: { $0.hasSuffix(".swift") }) {
          testBuild = try await testsAtProofBases(
            plan: slug, planSurface: planSurface,
            stub: surface == .onBranch ? taskReturn.surfaceCommit : nil, tip: branchTip,
            worktree: worktree, baseBranch: names.baseBranch, git: git, warnings: &warnings)
        }
      }
      if profile == .brownfield {
        addedTests = try await brownfieldTests(
          changed, tip: branchTip, worktree: worktree, git: git, warnings: &warnings)
      }
      let writeSet =
        fix
        ? try await carriedWriteSet(
          task, ledger: ledger, slug: slug, tip: branchTip, base: names.baseBranch, git: git,
          profile: profile)
        : task.writeSet
      outside = WriteSet.outsideChanges(changed, writeSet: writeSet)
      if !outside.isEmpty {
        warnings.append(
          "the task branch changed \(outside.count) file(s) outside its write set: "
            + outside.joined(separator: ", "))
      }
    }
    return TaskReturnEvidence(
      branch: names.branch, branchExists: branchTip != nil, commits: commits,
      gateRun: try gateRun(taskReturn.gate, in: worktree, warnings: &warnings),
      taskGate: taskGate, taskStatus: try taskStatus(in: worktree), filesOutsideWriteSet: outside,
      changedFiles: changed, explainedEditsAllowed: fix, unrunGateAllowed: fix,
      proofRequired: !fix && taskProof == .perTask,
      surfaceCommit: surface, reviewRequired: !fix, taskGateStepsRequired: !fix,
      planSurface: manifests, testBuild: testBuild, lastCommit: lastCommit,
      addedTests: addedTests)
  }

  /// The test files the task branch adds or changes and that still declare a test at its tip, in
  /// the areas that own them, for the areas whose `slice` runs changed tests alone. A test in any other area is a warning:
  /// a slice over the budget only builds it, so it first runs at `merge`.
  private static func brownfieldTests(
    _ changed: [String], tip: String, worktree: URL, git: any Git, warnings: inout [String]
  ) async throws(Blocked) -> [TaskReturnEvidence.AddedTest] {
    guard !changed.isEmpty else { return [] }
    let unmatched = "so the branch's tests weren't matched to the areas its gate tested"
    let config: BrownfieldConfig
    do {
      let common = URL(filePath: try await git.commonDirectory(), directoryHint: .isDirectory)
      guard
        case .brownfield(let loaded)? = try ConfigLoader().loadProfile(
          repositoryRoot: worktree, commonDir: common)
      else {
        warnings.append("the clone has no brownfield config, \(unmatched)")
        return []
      }
      config = loaded
    } catch {
      warnings.append("the clone's brownfield config can't be read (\(error)), \(unmatched)")
      return []
    }
    let tests = changed.filter { path in
      AreaGating.owner(of: path, in: config.areas).map { ChangedTestIDs.isTestFile(path, of: $0) }
        ?? false
    }
    guard !tests.isEmpty else { return [] }
    let held: Set<String>
    do {
      held = Set(
        try await git.contents(of: tests, at: tip).filter { path, text in
          declaresTests(path: path, text: text)
        }.keys)
    } catch {
      throw Blocked("reading the task branch's test files at \(tip): \(error)")
    }
    var added: [TaskReturnEvidence.AddedTest] = []
    var buildOnly: [String] = []
    for path in tests where held.contains(path) {
      guard let area = AreaGating.owner(of: path, in: config.areas) else { continue }
      if area.selectsChangedTests {
        added.append(TaskReturnEvidence.AddedTest(path: path, area: area.name))
      } else {
        buildOnly.append(path)
      }
    }
    if !buildOnly.isEmpty {
      warnings.append(
        "\(buildOnly.joined(separator: ", ")) sit in areas whose test_files can't run changed "
          + "tests alone, so a slice over the budget only builds them and they first run at merge")
    }
    return added
  }

  /// Whether a test file at the branch tip still declares a test. A Swift file emptied to its
  /// imports holds none, so no gate could run it; any other language's file counts as holding
  /// tests.
  private static func declaresTests(path: String, text: String) -> Bool {
    guard path.hasSuffix(".swift") else { return true }
    return ChangedTestDiscovery.declaresTests(
      in: SourceUnit(input: SourceInput(path: path, text: text), scope: nil))
  }

  /// Builds the host tests the task branch adds or changes, in scratch trees of its tip, with the
  /// production source it changed since the plan surface reverted to each proof base in turn:
  /// the plan surface, each merged task's stub the branch holds, then the return's own stub.
  /// `nil` when the branch changes no host test or no production source.
  private static func testsAtProofBases(
    plan slug: String, planSurface: String, stub: String?, tip: String, worktree: URL,
    baseBranch: String, git: any Git, warnings: inout [String]
  ) async throws(Blocked) -> ProofBaseTestBuild? {
    let worktreeGit = LiveGit(runner: LiveProcessRunner(), repositoryRoot: worktree.path)
    let head: String?
    let worktreeHead: String?
    do {
      head = try await git.revision("refs/heads/\(baseBranch)")
      worktreeHead = try await worktreeGit.revision("HEAD")
    } catch {
      throw Blocked("reading \(baseBranch) and the task worktree's HEAD: \(error)")
    }
    guard let head else { throw Blocked("\(baseBranch) names no commit to measure the task from") }
    guard worktreeHead == tip else {
      throw Blocked(
        "the task worktree \(worktree.path) is at \(worktreeHead ?? "no commit"), not its branch "
          + "tip \(tip), so its tests can't be built as the branch holds them")
    }
    let swiftPM = ScopeResolution.liveSwiftPM(root: worktree)
    let repository: ConfiguredRepository.Loaded
    switch await ConfiguredRepository.load(root: worktree, swiftPM: swiftPM, command: command) {
    case .failed(let outcome):
      warnings.append(
        "the task worktree's module graph can't be loaded (\(outcome)), so its tests weren't "
          + "built at the proof bases")
      return nil
    case .loaded(let loaded): repository = loaded
    }
    let environment = ChangedTestChecks.Environment.live(
      root: worktree, git: worktreeGit, swiftPM: swiftPM)
    let selection: ChangedTestChecks.Selection
    switch await ChangedTestChecks.select(environment, graph: repository.graph, base: head) {
    case .failure(let reason): throw Blocked("selecting the task's tests: \(reason.text)")
    case .success(let found): selection = found
    }
    guard !selection.packages.isEmpty else { return nil }
    let proofBases = try await proofBases(
      plan: slug, planSurface: planSurface, stub: stub, tip: tip, git: git)
    let prefix: String
    let reverted: [String]
    do throws(GitError) {
      prefix = try await worktreeGit.workingDirectoryPrefix()
      reverted =
        ChangedTestChecks.partition(
          try await worktreeGit.changedFiles(from: planSurface, to: tip), prefix: prefix,
          graph: repository.graph, config: repository.config.prove
        ).reverted
    } catch {
      throw Blocked("listing the task branch's changes since the plan surface: \(error)")
    }
    guard !reverted.isEmpty else { return nil }
    let output = FileManager.default.temporaryDirectory.appending(
      path: "swiftgate-check-return-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { TemporaryDirectories.remove(output) }
    let builds:
      [(package: ChangedTestChecks.PackageTests, base: String, outcome: ProofBaseTestBuild.Outcome)]
    do throws(ScratchWorktreeError) {
      builds = try await ChangedTestChecks.buildAtProofBases(
        environment, selection: selection, revision: tip, reverted: reverted,
        proofBases: proofBases, prefix: prefix, output: output)
    } catch {
      throw Blocked("building the task's tests at the proof bases: scratch worktree: \(error)")
    }
    var uncompiled: [ProofBaseTestBuild.UncompiledFile] = []
    for build in builds {
      switch build.outcome {
      case .compiled: break
      case .testsDontCompile(let files): uncompiled += files
      case .noEvidence(let reason):
        warnings.append(
          "the tests of \(build.package.packagePath) say nothing at proof base \(build.base) "
            + "(\(reason)); the final gate's prove judges them")
      }
    }
    return ProofBaseTestBuild(proofBases: proofBases, uncompiled: uncompiled)
  }

  /// `build proof-bases`' list that the task branch holds, then the return's stub.
  private static func proofBases(
    plan slug: String, planSurface: String, stub: String?, tip: String, git: any Git
  ) async throws(Blocked) -> [String] {
    let listed = await BuildProofBasesRun.run(slug: slug, git: git)
    guard let report = listed.report, listed.verdict == .green else {
      throw Blocked("listing the plan's proof bases: \(listed.message)")
    }
    var bases: [String] = []
    do throws(GitError) {
      for base in [planSurface] + report.proofBases + (stub.map { [$0] } ?? [])
      where !bases.contains(base) {
        if try await git.isAncestor(base, of: tip) { bases.append(base) }
      }
    } catch {
      throw Blocked("reading the proof bases' ancestry: \(error)")
    }
    guard bases.first == planSurface else {
      throw Blocked(
        "the plan surface \(planSurface) isn't an ancestor of the task branch, so its tests "
          + "can't be built there")
    }
    return bases
  }

  /// `plan.json`'s `surfaceCommit`. A plan claimed before plan state had a `plan.json` has no
  /// surface to check against, which the warnings name.
  private static func planSurfaceCommit(_ store: PlanStateStore, warnings: inout [String])
    throws(Blocked) -> String?
  {
    do throws(PlanStateStoreError) {
      return try store.planFile().surfaceCommit
    } catch .missing(let path) {
      warnings.append("\(path) is missing, so no manifest was checked against a plan surface")
      return nil
    } catch {
      throw Blocked("reading the plan's surface commit: \(error)")
    }
  }

  /// Every `Package.swift` among `changed`, read at the plan surface and at the branch tip.
  private static func surfaceManifests(
    _ changed: [String], surface: String, tip: String, git: any Git
  ) async throws(Blocked) -> PlanSurfaceManifests {
    let paths = changed.filter(ManifestDeclarationsReader.isManifest)
    guard !paths.isEmpty else { return PlanSurfaceManifests(surface: surface, manifests: []) }
    let before: [String: String]
    let after: [String: String]
    do {
      before = try await git.contents(of: paths, at: surface)
      after = try await git.contents(of: paths, at: tip)
    } catch {
      throw Blocked("reading the task branch's manifests at the plan surface \(surface): \(error)")
    }
    return PlanSurfaceManifests(
      surface: surface,
      manifests: paths.map { path in
        SliceManifest(
          path: path, atSurface: before[path].map(ManifestDeclarationsReader.read),
          atHead: after[path].map(ManifestDeclarationsReader.read))
      })
  }

  /// `task`'s write set, joined by the write set of each other task whose branch tip the fix
  /// branch at `tip` holds and `baseBranch`, the branch tasks merge into, lacked when the fix left
  /// it: a fix worktree cut for a RED run over several tasks takes their branches in, so its fixer
  /// may edit their files.
  private static func carriedWriteSet(
    _ task: LedgerTask, ledger: Ledger, slug: String, tip: String, base baseBranch: String,
    git: any Git, profile: RepositoryProfile
  ) async throws(Blocked) -> [String] {
    var writeSet = task.writeSet
    do {
      guard let head = try await git.revision("refs/heads/\(baseBranch)"),
        let base = try await git.mergeBase(tip, head)
      else { return writeSet }
      let common = try await git.commonDirectory()
      for other in ledger.tasks where other.id != task.id {
        let names = try TaskWorktree(
          commonDirectory: common, plan: slug, task: other.id, profile: profile)
        guard let otherTip = try await git.revision("refs/heads/\(names.branch)"),
          try await git.isAncestor(otherTip, of: tip),
          try await !git.isAncestor(otherTip, of: base)
        else { continue }
        writeSet += other.writeSet
      }
      writeSet += redRowOwners(task, ledger: ledger, slug: slug, common: common, profile: profile)
        .flatMap(\.writeSet)
    } catch {
      throw Blocked("reading the task branches the fix branch holds: \(error)")
    }
    return writeSet
  }

  /// The tasks whose write sets `task`'s fixer may edit by the plan's recorded runs: those its
  /// red before-merge runs took in and the merged owners of their red rows, whether or not
  /// their branches still exist (``FixerWriteSet``).
  private static func redRowOwners(
    _ task: LedgerTask, ledger: Ledger, slug: String, common: String,
    profile: RepositoryProfile
  ) -> [LedgerTask] {
    guard
      let main = try? TaskWorktree(
        commonDirectory: common, plan: slug, task: task.id, profile: profile
      ).mainCheckout
    else { return [] }
    let reports = QARunHistory.beforeMergeReports(
      worktree: URL(filePath: main, directoryHint: .isDirectory), plan: slug)
    return FixerWriteSet.credited(task: task.id, tasks: ledger.tasks, reports: reports)
  }

  /// Files the task branch changed since it forked from `baseBranch`, the branch tasks merge into:
  /// `main`, or a brownfield run's plan branch, whichever checkout runs this.
  private static func branchChanges(tip: String, base baseBranch: String, git: any Git)
    async throws(Blocked) -> [String]
  {
    do {
      guard let head = try await git.revision("refs/heads/\(baseBranch)"),
        let base = try await git.mergeBase(tip, head)
      else { return [] }
      return try await git.changedFiles(from: base, to: tip)
    } catch {
      throw Blocked("listing the task branch's changed files: \(error)")
    }
  }

  /// The preset's fixed tier, or the ledger's own when the preset defers to it. An owned fix is
  /// merged straight after, so it meets the preset's merge gate instead. A brownfield fix meets
  /// the task gate: its branch tip lacks whatever merged after it was cut, so a merge tier there
  /// gates a tree that never lands, and the plan branch's merge gate runs on the merged tree.
  /// Also the run preset's `taskProof`, which says whether the task gate had to prove and mutate.
  private static func taskGate(
    of task: LedgerTask, plan: PlanStateLayout.Plan, slug: String, fix: Bool,
    profile: RepositoryProfile, git: any Git
  ) async throws(Blocked) -> (CheckTier, BuildPreset.TaskProof) {
    let store: BuildRunStore?
    do {
      store = try await BuildRunStore.latest(plan: slug, git: git)
    } catch {
      throw Blocked("listing \(plan.buildDirectory): \(error)")
    }
    guard let store else { throw Blocked(LedgerSetRun.noBuildRun) }
    let record: BuildRunRecord
    do {
      record = try store.record()
    } catch {
      throw Blocked("reading build run \(store.runID): \(error)")
    }
    let proof = record.preset.taskProof
    if fix, profile == .owned { return (record.preset.mergeGate, proof) }
    switch record.preset.taskGate {
    case .ledger: return (task.gate, proof)
    case .tier(let tier): return (tier, proof)
    }
  }

  /// ``TaskReturnCommitRefill`` over the branch's commits past its merge base with the branch it
  /// was cut from, or its listed commits put in that order; `nil` when nothing needs either or
  /// the base doesn't resolve.
  private static func refill(
    _ taskReturn: TaskReturn, states: [String: TaskReturnEvidence.CommitState], tip: String,
    names: TaskWorktree, git: any Git
  ) async throws(Blocked) -> TaskReturn? {
    let unresolved = taskReturn.commits.contains { (states[$0] ?? .missing) == .missing }
    let refills = unresolved || (taskReturn.commits.isEmpty && taskReturn.outcome == .readyToMerge)
    let orderable =
      taskReturn.commits.count > 1
      && taskReturn.commits.allSatisfy {
        states[$0] == .onBranch
      }
    guard refills || orderable else { return nil }
    do {
      guard let head = try await git.revision("refs/heads/\(names.baseBranch)"),
        let base = try await git.mergeBase(tip, head)
      else { return nil }
      let branchCommits = try await git.commits(from: base, to: tip)
      let range = "\(names.baseBranch)..\(names.branch)"
      return refills
        ? TaskReturnCommitRefill.refill(
          taskReturn, states: states, branchCommits: branchCommits, range: range)
        : TaskReturnCommitRefill.reorder(taskReturn, branchCommits: branchCommits, range: range)
    } catch {
      throw Blocked("listing \(names.branch)'s commits: \(error)")
    }
  }

  /// A commit is only named by a hex object id; a ref or `<rev>~1` names whatever it points at
  /// today, not the work the worker committed.
  private static func state(of commit: String, onBranchAt tip: String, git: any Git)
    async throws(Blocked) -> TaskReturnEvidence.CommitState
  {
    let isHex =
      (4...64).contains(commit.utf8.count)
      && commit.utf8.allSatisfy {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
          || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0)
      }
    guard isHex else { return .missing }
    do {
      guard let full = try await git.revision(commit) else { return .missing }
      return try await git.mergeBase(full, tip) == full ? .onBranch : .offBranch
    } catch {
      throw Blocked("reading commit \(commit): \(error)")
    }
  }

  private static func gateRun(
    _ gate: TaskReturn.Gate?, in worktree: URL, warnings: inout [String]
  ) throws(Blocked) -> TaskReturnEvidence.GateRun? {
    guard let gate else { return nil }
    let store = RunStore(worktreeRoot: worktree)
    let history: (records: [RunHistoryRecord], invalidLines: Int)
    do {
      history = try store.readHistory()
    } catch {
      throw Blocked("reading \(store.historyFile.path): \(error)")
    }
    if history.invalidLines > 0 {
      warnings.append(
        "\(store.historyFile.path) has \(history.invalidLines) unreadable line(s), skipped")
    }
    guard let record = history.records.last(where: { $0.runID == gate.runID }) else {
      return nil
    }
    return TaskReturnEvidence.GateRun(record: record)
  }

  private static func taskStatus(in worktree: URL) throws(Blocked) -> TaskStatusReport? {
    let file = StateRootResolver.resolve(worktree: worktree).url(RunLayout.taskStatusFile)
    let data: Data
    do {
      data = try Data(contentsOf: file)
    } catch CocoaError.fileReadNoSuchFile {
      return nil
    } catch {
      throw Blocked("reading \(file.path): \(error.localizedDescription)")
    }
    do {
      return try TaskStatusReportJSON.decode(data)
    } catch {
      throw Blocked("\(file.path) isn't a task status report: \(error)")
    }
  }

  /// The `task` a return that doesn't decode still names, so its BLOCKED check is recorded
  /// under that task; `nil` when the file holds no such string.
  private static func namedTask(in file: String) -> String? {
    guard let data = try? Data(contentsOf: URL(filePath: file)),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return object["task"] as? String
  }

  /// Names the key and, for a bad value, what was there, so the worker can fix its return.
  private static func describe(_ error: DecodingError) -> String {
    switch error {
    case .valueNotFound(_, let context)
    where context.codingPath.map(\.stringValue) == ["gate", "runId"]:
      return "`gate.runId` is null, but only a BLOCKED gate may name no run; a return whose gate "
        + "never ran writes `\"gate\": null`"
    case .dataCorrupted(let context), .typeMismatch(_, let context), .valueNotFound(_, let context):
      let path = context.codingPath.map(\.stringValue).joined(separator: ".")
      return path.isEmpty
        ? context.debugDescription : "`\(path)`: \(context.debugDescription)"
    case .keyNotFound(let key, _):
      return "missing key `\(key.stringValue)`"
    @unknown default:
      return "\(error)"
    }
  }

  static func render(_ report: BuildCheckReturnReport, format: OutputFormat) -> String {
    switch format {
    case .json:
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      let data = (try? encoder.encode(report)) ?? Data()
      return String(decoding: data, as: UTF8.self)
    case .human:
      let lines =
        ["\(report.command): \(report.verdict.rawValue) \(report.message)"]
        + report.findings.map { "  \($0.rule.rawValue): \($0.message)" }
        + report.warnings.map { "  warning: \($0)" }
        + (report.stored.map { ["  stored: \($0)"] } ?? [])
      return lines.joined(separator: "\n")
    }
  }
}

struct BuildCheckReturnCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "check-return",
    abstract: "Check a task's return against git and the run store.",
    discussion:
      "Checks that each commit is on the task's branch <plan>/<task>, that the gate run is in "
      + "the task worktree's run history with the claimed tier and verdict (GREEN at the task "
      + "gate or above for ready-to-merge and review-blocked, and for a worker having run the "
      + "task gate's impact, coverage and app-build steps), and that designConflict matches "
      + "the worktree's .harness/task-status.json. For a plan with a surface commit it also "
      + "checks the task's manifests against that surface, and builds the host tests the branch "
      + "adds or changes with its production source reverted to each proof base (the plan "
      + "surface, merged tasks' stubs, the return's surfaceCommit) in scratch worktrees it "
      + "removes: a test file that compiles at none is build-return.test-needs-stub. Re-runs no "
      + "gate. A ready-to-merge or review-blocked return's gate run must have started at the "
      + "return's last commit on a clean tree (build-return.stale-gate). In a brownfield clone, "
      + "a test file the branch adds or changes in an area whose test_files narrows a run must "
      + "have run in that gate (build-return.tests-not-run). Records the verdict in "
      + "the plan's newest build run as a return-check event naming the return's last commit, "
      + "which build merge requires GREEN at the branch tip it merges, and as build.return-checked "
      + "in the main checkout's store: the task, the verdict, the rule ids and each finding's "
      + "message on 1 line, cut and with machine paths taken out; a failed write prints 1 line "
      + "and changes nothing. A task's GREEN return is stored, byte for byte and replacing any "
      + "there, as returns/<task>.json in the plan's newest build run, where dependents' context "
      + "packs read its notes; a fixer's or a failing return isn't stored. Exits 0 when every "
      + "claim holds, 1 for any finding, and 2 when the return or plan state can't be read or a "
      + "passing return can't be stored.")

  @Argument(help: "Path to the task's return JSON file.")
  var file: String

  @Option(help: "The slug of the plan the task belongs to.")
  var plan: String?

  @Option(
    help: ArgumentHelp(
      "The orchestrator's session id. Accepted so every build verb takes it; this check claims "
        + "nothing, so it isn't required."))
  var session: String?

  @Flag(
    help: ArgumentHelp(
      "Check a fixer's return: commits on <plan>/fix-<task>, the gate run in the fix worktree, "
        + "and the run preset's merge gate as the tier to meet; its review may be null."))
  var fix = false

  @OptionGroup var output: OutputOptions

  func run() async throws {
    let root = URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
    let git = LiveGit(runner: LiveProcessRunner(), repositoryRoot: root.path)
    let checked = await BuildCheckReturnRun.check(
      file: file, plan: plan, fix: fix, git: git, profile: BuildPresetCatalog.profile(root: root),
      directory: root.path)
    let report = checked.report
    let blocked = report.verdict == .blocked ? ["BLOCKED: \(report.message)"] : []
    for note in blocked + checked.notRecorded {
      FileHandle.standardError.write(Data("swiftgate build check-return: \(note)\n".utf8))
    }
    Console.write(BuildCheckReturnRun.render(report, format: output.format))
    if report.verdict != .green { throw ExitCode(report.verdict.exitCode) }
  }
}
