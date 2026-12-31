import Foundation
import SwiftGateAdapters
import SwiftGateDomain
import SwiftGateRules

/// Brownfield prove: each area's changed tests run through `test_files` in a scratch tree at the
/// task head with the task's non-test changes reverted.
enum BrownfieldProve {
  struct Dependencies: Sendable {
    let git: any Git
    let scratch: any ScratchWorktrees
    let runner: any AreaCommandRunning
    /// A file's text, or `nil` when it can't be read.
    let readFile: @Sendable (URL) -> String?
    /// Per command run, when ``bound`` is `nil`.
    let deadline: Duration
    /// The worktree's state, whose prove DerivedData an `xcodebuild` in the scratch tree builds
    /// in; `nil` leaves each command as it is.
    let layout: BrownfieldStateLayout?
    /// Each area's bound for a command in the scratch tree, by step.
    let bound: (@Sendable (_ area: String, _ step: AreaStep) -> AreaCommandBound)?
    /// How many tests a reverted run ran, from the reports it left.
    var testCounts = AreaTestCountReader()
    /// Proves that passed on the same reverted tree, or at the same head tree with the same
    /// changed tests, which this prove takes without running;
    /// `nil` runs every area's.
    var reuse: ProveReuse? = nil

    init(
      git: any Git, scratch: any ScratchWorktrees, runner: any AreaCommandRunning,
      readFile: @escaping @Sendable (URL) -> String? = {
        try? String(contentsOf: $0, encoding: .utf8)
      },
      deadline: Duration, layout: BrownfieldStateLayout? = nil,
      bound: (@Sendable (_ area: String, _ step: AreaStep) -> AreaCommandBound)? = nil
    ) {
      self.git = git
      self.scratch = scratch
      self.runner = runner
      self.readFile = readFile
      self.deadline = deadline
      self.layout = layout
      self.bound = bound
    }

    /// The same dependencies, with each scratch-tree command held to `bound`.
    func bounded(
      by bound: @escaping @Sendable (_ area: String, _ step: AreaStep) -> AreaCommandBound
    ) -> Dependencies {
      var copy = Dependencies(
        git: git, scratch: scratch, runner: runner, readFile: readFile, deadline: deadline,
        layout: layout, bound: bound)
      copy.testCounts = testCounts
      copy.reuse = reuse
      return copy
    }

    /// Live git and scratch trees under `layout`'s scratch directory, around `runner`. A linked
    /// worktree keeps its scratch tree between gates, so its prove builds incrementally where
    /// it built before; the main checkout keeps none, since nothing removes it there.
    static func live(
      root: URL, layout: BrownfieldStateLayout, runner: any AreaCommandRunning, deadline: Duration
    ) -> Dependencies {
      let process = LiveProcessRunner()
      let linked =
        layout.gitDir.standardizedFileURL.path != layout.commonDir.standardizedFileURL.path
      return Dependencies(
        git: LiveGit(runner: process, repositoryRoot: root.path),
        scratch: LiveScratchWorktrees(
          runner: process, repositoryRoot: root.path, directory: layout.scratchDirectory,
          keeping: linked ? KeptScratchTrees(keepsIgnoredFiles: true) : nil),
        runner: runner, deadline: deadline,
        layout: layout)
    }
  }

  /// What a prove needs to take an area's earlier pass: the binary and config every key shares,
  /// the store, the gate run recording new passes, and the files renamed since a merge base.
  struct ProveReuse: Sendable {
    let inputs: GateReuse.Inputs
    let store: any ProveReusing
    let runID: String
    let tier: CheckTier
    /// New path → old path for each file renamed from a commit to `HEAD`; `nil` when git can't
    /// say, so nothing is reused.
    let renames: @Sendable (_ since: String) async -> [String: String]?

    /// Passes kept under `layout`'s clone root, and renames git reads in `root`.
    static func live(
      inputs: GateReuse.Inputs, root: URL, layout: BrownfieldStateLayout, runID: String,
      tier: CheckTier
    ) -> ProveReuse {
      ProveReuse(
        inputs: inputs, store: ProveResults(layout: layout), runID: runID, tier: tier,
        renames: { since in
          await GitRenames.between(
            since, "HEAD", runner: LiveProcessRunner(), directory: root.path)
        })
    }
  }

  /// `tree` as a bound prices it for `area`: a scratch tree whose build directories already hold a
  /// build is ``AreaCommandTree/builtScratch``. Read as each command starts.
  static func pricedTree(
    _ tree: AreaCommandTree, area: String, areas: [BrownfieldArea], layout: BrownfieldStateLayout
  ) -> AreaCommandTree {
    guard tree == .scratch, let owner = areas.first(where: { $0.name == area }) else { return tree }
    let directories = ScratchTreeBuild.buildDirectories(area: owner, layout: layout)
    let built =
      !directories.isEmpty && directories.allSatisfy { FileManager.default.fileExists(atPath: $0) }
    return built ? .builtScratch : tree
  }

  /// Whether the scratch-tree build directories of `areas` already hold a build; `none` when no
  /// area's kind has 1 the harness places.
  static func derivedData(_ areas: [BrownfieldArea], layout: BrownfieldStateLayout)
    -> GateDerivedData
  {
    GateStepCollector.derivedData(
      buildDirectories: areas.flatMap {
        ScratchTreeBuild.buildDirectories(area: $0, layout: layout)
      }
      .map { URL(filePath: $0, directoryHint: .isDirectory) })
  }

  /// - Parameters:
  ///   - root: the worktree's toplevel.
  ///   - junitDirectory: where `{junit}` paths point.
  ///   - proofs: takes each changed test the reverted runs said something about, for the gate
  ///     run's `prove.result` events.
  static func run(
    root: URL, base: String, config: BrownfieldConfig, junitDirectory: URL,
    proofs: ProveResultCollector, dependencies: Dependencies
  ) async -> ChangedTestJudgement {
    await prove(
      root: root, base: base, config: config, junitDirectory: junitDirectory, proofs: proofs,
      dependencies: dependencies
    ).judgement
  }

  /// What a prove does with an area whose reverted run the box can't hold.
  enum OutOfTime: Sendable, Equatable {
    /// BLOCKED: a later gate can still prove it.
    case blocks
    /// A `prove.unproven` note: no later gate runs, and the area's tests passed at the head.
    case unproven
  }

  /// 1 timed part of an area's prove, its build or its test runs, as it ends.
  struct StepTime: Sendable, Equatable {
    let area: String
    let step: GateStep
    let milliseconds: Int
    let verdict: Verdict
    /// Whether the area's scratch build directories held a build as the prove started.
    let derivedData: GateDerivedData
  }

  /// What a prove decided, and how its reverted runs built: `none` when it ran none.
  struct Outcome: Sendable, Equatable {
    let judgement: ChangedTestJudgement
    let derivedData: GateDerivedData
    /// How long its reverted runs waited for their build directories, added up; `nil` when none
    /// took a turn.
    var lockWaitMilliseconds: Int? = nil
  }

  /// ``run(root:base:config:junitDirectory:proofs:dependencies:)``, labelled by the scratch-tree
  /// build directories of the areas whose changed tests it runs, read before they run, and `none`
  /// when it runs none.
  ///
  /// - Parameters:
  ///   - layout: the clone's state the label reads; `nil` reads `dependencies`'.
  ///   - outOfTime: what an area the box leaves too little time becomes.
  ///   - timed: takes each area's prove build and test runs as each ends, so a slow prove says
  ///     which of the 2 took its time.
  static func prove(
    root: URL, base: String, config: BrownfieldConfig, junitDirectory: URL,
    proofs: ProveResultCollector, dependencies: Dependencies, layout: BrownfieldStateLayout? = nil,
    outOfTime: OutOfTime = .blocks, timed: @escaping @Sendable (StepTime) -> Void = { _ in }
  ) async -> Outcome {
    func unbuilt(_ judgement: ChangedTestJudgement) -> Outcome {
      Outcome(judgement: judgement, derivedData: .none)
    }
    let git = dependencies.git
    let mergeBase: String
    let changed: [String]
    let added: [AddedLines]
    let before: [String: String]
    do throws(GitError) {
      guard let found = try await git.mergeBase("HEAD", base) else {
        return unbuilt(
          blocked("HEAD and \(base) share no history, so there is no tree to revert to"))
      }
      mergeBase = found
      changed = try await git.changedFiles(since: mergeBase)
      added = try await git.addedLines(since: mergeBase)
      before = try await git.contents(
        of: added.map(\.path).filter { path in
          config.areas.contains { ChangedTestIDs.isTestFile(path, of: $0) }
        }, at: mergeBase)
    } catch {
      return unbuilt(blocked("git: \(error)"))
    }
    let tests = changed.filter { path in
      config.areas.contains { ChangedTestIDs.isTestFile(path, of: $0) }
    }
    var judgement = ChangedTestJudgement.empty
    var plans: [AreaPlan] = []
    for area in config.areas {
      var files: [ChangedTestFile] = []
      for change in added where ChangedTestIDs.isTestFile(change.path, of: area) {
        guard let content = dependencies.readFile(root.appending(path: change.path)) else {
          judgement = judgement.merged(
            with: blocked("can't read \(change.path)", file: change.path))
          continue
        }
        files.append(
          ChangedTestFile(
            path: change.path, content: content, added: change, base: before[change.path]))
      }
      guard !files.isEmpty else { continue }
      switch plan(area, files: files) {
      case .run(let plan): plans.append(plan)
      case .nothing: continue
      case .cannot(let reason): judgement = judgement.merged(with: reason)
      }
    }
    guard !plans.isEmpty else {
      let names = config.areas.map(\.name).joined(separator: ", ")
      return unbuilt(
        judgement.merged(with: note("prove: no new or changed tests in \(names) since \(base)")))
    }
    let taken = await reused(
      plans, tests: tests, mergeBase: mergeBase, root: root, dependencies: dependencies)
    plans = taken.left
    /// What the areas run here and the areas taken from earlier passes came to together.
    func outcome(_ ran: AreaRun, derivedData: GateDerivedData, lockWait: Int?) -> Outcome {
      let all = ran + taken.run
      proofs.record(all.proved)
      return Outcome(
        judgement: judgement.merged(with: all.judgement).merged(
          with: note(
            "prove: \(all.proven) of \(all.total) changed tests fail with the change's source "
              + "reverted")),
        derivedData: derivedData, lockWaitMilliseconds: lockWait)
    }
    guard !plans.isEmpty else { return outcome(AreaRun(), derivedData: .reused, lockWait: nil) }
    // A plan whose run the box leaves too little time isn't started: it would only be killed.
    plans = plans.filter { plan in
      guard let bound = dependencies.bound?(plan.area.name, plan.step), bound.cannotFinish else {
        return true
      }
      let expected = bound.expected.map { " its measured \($0.components.seconds) s" } ?? ""
      let file = plan.ids.first?.file ?? "."
      switch outOfTime {
      case .blocks:
        judgement = judgement.merged(
          with: blocked(
            "\(plan.area.name)'s changed tests not run: \(bound.reason) can't hold\(expected)",
            file: file))
      case .unproven:
        judgement = judgement.merged(
          with: unproven(
            "\(plan.area.name)'s changed tests unproven, though its tests passed: "
              + "\(bound.reason) can't hold\(expected)", file: file))
      }
      return false
    }
    guard !plans.isEmpty else {
      return taken.run.total > 0
        ? outcome(AreaRun(), derivedData: .reused, lockWait: nil) : unbuilt(judgement)
    }
    let reverted = changed.filter { !tests.contains($0) }
    guard !reverted.isEmpty else {
      if taken.run.total > 0 { return outcome(AreaRun(), derivedData: .reused, lockWait: nil) }
      return unbuilt(
        judgement.merged(
          with: note("prove: only tests changed since \(base), so there is nothing to revert")))
    }
    let request = ScratchTreeRequest(
      revision: "HEAD", revertTo: mergeBase, copiedPaths: tests, revertedPaths: reverted)
    let built =
      (layout ?? dependencies.layout).map { Self.derivedData(plans.map(\.area), layout: $0) }
      ?? .none
    let ran: AreaRun
    let waits = BuildLockWaits()
    do throws(ScratchWorktreeError) {
      ran = try await dependencies.scratch.withScratchTree(request) { toplevel in
        var total = AreaRun()
        for plan in plans {
          let run = await execute(
            plan, in: toplevel, junitDirectory, proofBase: mergeBase, dependencies,
            derivedData: built, waits: waits, timed: timed)
          if let reuse = dependencies.reuse, let keys = taken.keys[plan.area.name] {
            record(run, keys: keys, reuse: reuse)
          }
          total = total + run
        }
        return total
      }
    } catch {
      return unbuilt(judgement.merged(with: blocked("scratch worktree: \(error)")))
    }
    return outcome(ran, derivedData: built, lockWait: waits.milliseconds)
  }

  /// The plans left to run once each area whose prove passed on the same reverted tree, or at
  /// the same head tree with the same changed tests, is taken from its pass, the keys each plan
  /// left records its own pass under, and what the taken areas came to. With no
  /// ``Dependencies/reuse``, or no renames read, every plan is left.
  private static func reused(
    _ plans: [AreaPlan], tests: [String], mergeBase: String, root: URL,
    dependencies: Dependencies
  ) async -> (left: [AreaPlan], keys: [String: [String]], run: AreaRun) {
    guard let reuse = dependencies.reuse, let renames = await reuse.renames(mergeBase) else {
      return (plans, [:], AreaRun())
    }
    var copied: [String: String?] = [:]
    for path in tests {
      copied[path] = .some(
        dependencies.readFile(root.appending(path: path)).map { GateReuse.digest(Data($0.utf8)) })
    }
    var left: [AreaPlan] = []
    var keys: [String: [String]] = [:]
    var run = AreaRun()
    for plan in plans {
      let template =
        switch plan.command {
        case .selected(let template), .whole(let template): template
        }
      let command = "\(plan.step.rawValue) \(template)"
      let selectors = plan.ids.map { "\($0.file) \($0.selector)" }
      let revertedKey = GateReuse.proveKey(
        reuse.inputs, mergeBase: mergeBase, area: plan.area.name, command: command,
        tests: selectors, copied: copied, renames: renames)
      let headKey = GateReuse.proveHeadKey(
        reuse.inputs, area: plan.area.name, command: command, tests: selectors, copied: copied)
      let found =
        reuse.store.pass(revertedKey).map { ($0, Credit.revertedTree) }
        ?? reuse.store.pass(headKey).map { ($0, Credit.headTree) }
      guard let (pass, credit) = found else {
        left.append(plan)
        keys[plan.area.name] = [revertedKey, headKey]
        continue
      }
      run =
        run
        + AreaRun(
          judgement: ChangedTestJudgement(
            findings: pass.findings + reusedNote(plan.area, pass: pass, credit: credit),
            blocked: false),
          proven: pass.proven, total: pass.total, proved: pass.proved)
    }
    return (left, keys, run)
  }

  /// Keeps `run` under each of `keys` for a later gate on the same reverted tree, or at the same
  /// head tree with the same changed tests, when it proved every changed test it ran and nothing
  /// it found gates.
  private static func record(_ run: AreaRun, keys: [String], reuse: ProveReuse) {
    guard run.total > 0, run.proven == run.total, run.judgement.verdict == .green else { return }
    let pass = ProvePass(
      runID: reuse.runID, tier: reuse.tier.rawValue, proved: run.proved,
      findings: run.judgement.findings, proven: run.proven, total: run.total)
    for key in keys { reuse.store.record(pass, key: key) }
  }

  /// Which of an earlier pass's keys a prove matched.
  private enum Credit {
    /// ``GateReuse/proveKey(_:mergeBase:area:command:tests:copied:renames:)``.
    case revertedTree
    /// ``GateReuse/proveHeadKey(_:area:command:tests:copied:)``.
    case headTree
  }

  /// A prove taken from an earlier pass, named so the run says what it didn't run.
  private static func reusedNote(_ area: BrownfieldArea, pass: ProvePass, credit: Credit)
    -> [Finding]
  {
    let same =
      switch credit {
      case .revertedTree: "on the same reverted tree, command and binary"
      case .headTree: "at the same head tree with the same changed tests, command and binary"
      }
    let finding = try? Finding(
      ruleID: GateReuse.ruleID, severity: .nit, file: area.root, line: nil,
      message:
        "prove: \(area.name)'s changed tests were proven in \(pass.tier) gate run \(pass.runID) "
        + "\(same), so they didn't run again",
      failureScenario: nil)
    return finding.map { [$0] } ?? []
  }

  /// How 1 area's changed tests run.
  struct AreaPlan: Sendable {
    enum Command: Sendable {
      /// `test_files`, expanded per selection.
      case selected(String)
      /// `test`, once, because the area can't select its changed tests.
      case whole(String)
    }

    let area: BrownfieldArea
    let ids: [AreaTestID]
    let command: Command
    /// The step its first run is.
    var step: AreaStep {
      switch command {
      case .selected: .testFiles
      case .whole: .test
      }
    }
  }

  /// The outcome of running some areas' plans.
  struct AreaRun: Sendable {
    var judgement = ChangedTestJudgement.empty
    var proven = 0
    var total = 0
    var proved: [ProvedTest] = []

    static func + (lhs: AreaRun, rhs: AreaRun) -> AreaRun {
      AreaRun(
        judgement: lhs.judgement.merged(with: rhs.judgement), proven: lhs.proven + rhs.proven,
        total: lhs.total + rhs.total, proved: lhs.proved + rhs.proved)
    }
  }

  enum Planned: Sendable {
    case run(AreaPlan)
    /// The change touches test files but no test in them.
    case nothing
    case cannot(ChangedTestJudgement)
  }

  static func plan(_ area: BrownfieldArea, files: [ChangedTestFile]) -> Planned {
    if let template = area.testFiles {
      if template.contains("{tests}") {
        let ids =
          area.kind == .swiftpm
          ? ChangedTestIDs.swift(files.flatMap(swiftTests))
          : ChangedTestIDs.ids(kind: area.kind, areaRoot: area.root, files: files)
        if let ids {
          return ids.isEmpty
            ? .nothing : .run(AreaPlan(area: area, ids: ids, command: .selected(template)))
        }
      } else if template.contains("{files}") {
        return .run(
          AreaPlan(
            area: area, ids: ChangedTestIDs.files(areaRoot: area.root, files: files),
            command: .selected(template)))
      }
    }
    guard let whole = area.test ?? area.testFiles else {
      return .cannot(
        blocked(
          "\(area.name) has changed tests but neither test nor test_files, so prove can't run "
            + "them", file: files[0].path))
    }
    return .run(
      AreaPlan(
        area: area, ids: ChangedTestIDs.files(areaRoot: area.root, files: files),
        command: .whole(whole)))
  }

  /// The test functions a Swift file's change adds or edits, in the target its `Tests/<target>/`
  /// directory names.
  private static func swiftTests(_ file: ChangedTestFile) -> [ChangedTest] {
    let components = file.path.split(separator: "/").map(String.init)
    let target =
      components.firstIndex(of: "Tests").flatMap {
        $0 + 2 < components.count ? components[$0 + 1] : nil
      } ?? components.dropLast().last ?? ""
    let unit = SourceUnit(input: SourceInput(path: file.path, text: file.content), scope: nil)
    return ChangedTestDiscovery.tests(in: unit, target: target, added: file.added, base: file.base)
  }

  /// - Parameters:
  ///   - derivedData: whether the scratch build directories held a build as the prove started.
  ///   - waits: where its runs add how long they waited for their build directories.
  ///   - timed: takes the area's prove build, and its test runs together, as each ends.
  private static func execute(
    _ plan: AreaPlan, in toplevel: URL, _ junitDirectory: URL, proofBase: String,
    _ dependencies: Dependencies, derivedData: GateDerivedData, waits: BuildLockWaits,
    timed: @Sendable (StepTime) -> Void
  ) async -> AreaRun {
    let area = plan.area
    let directory = area.root == "." ? toplevel : toplevel.appending(path: area.root)
    // Read again for each run: the box's time left shrinks between them.
    var bound: AreaCommandBound?
    var runs = 0
    /// The run's outcome and how many tests its reports show it ran.
    func run(_ template: String, step: AreaStep, ids: [AreaTestID]) async -> (
      outcome: AreaCommandOutcome, executed: Int?
    ) {
      runs += 1
      bound = dependencies.bound?(area.name, step)
      var junit: String?
      if template.contains("{junit}") {
        try? FileManager.default.createDirectory(
          at: junitDirectory, withIntermediateDirectories: true)
        let path = junitDirectory.appending(path: "\(area.name)-prove-\(runs).xml").path
        // An earlier prove's report at the same path would read as this run's.
        for stale in [path] + JUnitReports.companionPaths(of: path) {
          try? FileManager.default.removeItem(atPath: stale)
        }
        junit = path
      }
      let command = ChangedTestIDs.expand(
        template, tests: ChangedTestIDs.testsArgument(kind: area.kind, ids: ids),
        files: ChangedTestIDs.filesArgument(areaRoot: area.root, ids: ids),
        junit: junit.map(ChangedTestIDs.shellQuoted))
      let request = AreaCommandRequest(
        area: area.name, step: step, command: command, workingDirectory: directory.path,
        deadline: bound?.duration ?? dependencies.deadline, environment: [:], junitPath: junit)
      let placed =
        dependencies.layout.map {
          ScratchTreeBuild.request(request, kind: area.kind, layout: $0, waits: waits)
        }
        ?? request
      let outcome = await dependencies.runner.run(placed)
      return (outcome, await dependencies.testCounts.counts(of: placed)?.tests)
    }
    /// The build `template`'s tests need, run alone and timed; `nil` when the area has none to
    /// run apart from its tests.
    func build(_ template: String) async -> AreaCommandOutcome? {
      guard let command = ProveBuild.command(fromTestFiles: template, kind: area.kind) else {
        return nil
      }
      let request = AreaCommandRequest(
        area: area.name, step: .build, command: command, workingDirectory: directory.path,
        deadline: dependencies.bound?(area.name, .build).duration ?? dependencies.deadline,
        environment: [:], junitPath: nil)
      let placed =
        dependencies.layout.map {
          ScratchTreeBuild.request(request, kind: area.kind, layout: $0, waits: waits)
        }
        ?? request
      let (outcome, milliseconds) = await GateRun.timed { await dependencies.runner.run(placed) }
      timed(
        StepTime(
          area: area.name, step: .proveBuild, milliseconds: milliseconds,
          verdict: outcome == .passed ? .green : .red, derivedData: derivedData))
      return outcome
    }
    /// The changed tests run together, and alone only where the run's report doesn't say how
    /// each did.
    func selected(_ template: String) async -> [(AreaTestID, AreaCommandOutcome)] {
      let together = await run(template, step: .testFiles, ids: plan.ids)
      guard
        ProveVerdict.needsRerunAlone(
          together.outcome, idCount: plan.ids.count, executed: together.executed)
      else {
        let outcome = ProveVerdict.reading(together.outcome, executed: together.executed)
        return plan.ids.map { ($0, outcome) }
      }
      let attribution = ProveVerdict.attributed(together.outcome, ids: plan.ids)
      var settled = attribution.outcomes
      for id in attribution.rerun {
        let ran = await run(template, step: .testFiles, ids: [id])
        settled[id] = ProveVerdict.reading(ran.outcome, executed: ran.executed)
      }
      return plan.ids.map { ($0, settled[$0] ?? together.outcome) }
    }
    let outcomes: [(AreaTestID, AreaCommandOutcome)]
    let judgement: ChangedTestJudgement
    let whole: Bool
    switch plan.command {
    case .whole(let command):
      whole = true
      let outcome = await run(command, step: .test, ids: plan.ids).outcome
      outcomes = plan.ids.map { ($0, outcome) }
      judgement = ProveVerdict.judgeWhole(
        area: area.name, ids: plan.ids, outcome: outcome, bound: bound)
    case .selected(let template):
      whole = false
      if let built = await build(template), case .failed = built {
        outcomes = plan.ids.map { ($0, built) }
      } else {
        let (ran, milliseconds) = await GateRun.timed { await selected(template) }
        timed(
          StepTime(
            area: area.name, step: .proveTest, milliseconds: milliseconds,
            verdict: ran.allSatisfy { $0.1 == .passed } ? .green : .red,
            derivedData: derivedData))
        outcomes = ran
      }
      judgement = ProveVerdict.judge(area: area.name, outcomes: outcomes, bound: bound)
    }
    let proven = outcomes.filter {
      if case .failed = $0.1 { return true }
      return false
    }.count
    return AreaRun(
      judgement: judgement, proven: proven, total: plan.ids.count,
      proved: BrownfieldProofs.proved(
        area: area.name, outcomes: outcomes, whole: whole, proofBase: proofBase))
  }

  private static func blocked(_ message: String, file: String = ".") -> ChangedTestJudgement {
    let finding = try? Finding(
      ruleID: ProofRules.noEvidenceRuleID, severity: .minor, file: file, line: nil,
      message: "prove: \(message)", failureScenario: nil)
    return ChangedTestJudgement(findings: finding.map { [$0] } ?? [], blocked: true)
  }

  private static func unproven(_ message: String, file: String) -> ChangedTestJudgement {
    let finding = try? Finding(
      ruleID: ProofRules.unprovenRuleID, severity: .nit, file: file, line: nil,
      message: "prove: \(message)", failureScenario: nil)
    return ChangedTestJudgement(findings: finding.map { [$0] } ?? [], blocked: false)
  }

  private static func note(_ message: String) -> ChangedTestJudgement {
    let finding = try? Finding(
      ruleID: ProofRules.summaryRuleID, severity: .nit, file: ".", line: nil, message: message,
      failureScenario: nil)
    return ChangedTestJudgement(findings: finding.map { [$0] } ?? [], blocked: false)
  }
}
