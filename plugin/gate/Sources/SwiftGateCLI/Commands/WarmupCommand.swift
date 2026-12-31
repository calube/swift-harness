import ArgumentParser
import Foundation
import SwiftGateAdapters
import SwiftGateDomain
import Synchronization

/// `swiftgate warmup [--areas a,b] [--seed-checkout <path>] [--plan <slug>]`: runs every area's
/// generate, build and test at the base tree in parallel, filling the caches, the warm-up times
/// and the baseline; then builds each Xcode area in the plan checkout and in the plan's slots, and
/// each SwiftPM area there into the checkout's own prove scratch path.
struct WarmupCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "warmup",
    abstract: "Warm every brownfield area's caches and record its times and baseline.")

  @Option(help: "Comma-separated area names; every area when absent.")
  var areas: String?

  @Option(
    help: ArgumentHelp(
      "The plan branch's checkout, where each Xcode area's build also runs, warming the "
        + "builds the run makes there."))
  var seedCheckout: String?

  @Option(
    help: ArgumentHelp(
      "The plan whose worktree slots the warm-up adds, up to the preset's max_parallel, and "
        + "builds in before the first task takes one."))
  var plan: String?

  @Flag(help: "Print JSON.")
  var json = false

  /// Why the warm-up couldn't start.
  struct SetupError: Error, Sendable, Equatable {
    let message: String
  }

  /// What 1 warm-up did.
  struct Outcome: Sendable {
    /// `git rev-parse HEAD^{tree}`: the base tree every file is named by.
    let tree: String
    let timesFile: String
    let areas: [WarmupAreaResult]
    /// Each build in the seed checkout and the plan's slots, in checkout and config order.
    let seeded: [WarmupSeedBuild]
    /// The plan's worktree slots this warm-up added for tasks, in slot order.
    let slots: [String]
    /// The slot it added and built the app `qa run` installs in, kept for `qa run`'s trees;
    /// `nil` when it added none.
    var qaSlot: String? = nil
    /// Non-gating lines for stderr: a file not written, an event not recorded.
    let notes: [String]
  }

  /// The run's inputs a test replaces.
  struct Dependencies: Sendable {
    var processRunner: any ProcessRunner = LiveProcessRunner()
    /// `nil` runs each command through `/bin/sh` with ``processRunner``.
    var areaRunner: (any AreaCommandRunning)? = nil
    /// `nil` writes events under the repository's state root.
    var events: (any HarnessEventWriting)? = nil
    /// Per command run: a warm-up is never cut short by the gate budgets.
    var deadline: Duration = .seconds(3600)
    /// Builds the app `qa run` installs in the slot kept for its trees; `nil` runs `xcodebuild`.
    var xcodebuild: (any Xcodebuild)? = nil
  }

  /// The warm-up of `areaNames`, or of every area when `nil`, in the clone holding `directory`.
  static func warm(
    directory: URL, areaNames: [String]?, seedCheckout: URL? = nil, plan: String? = nil,
    dependencies: Dependencies
  ) async throws(SetupError) -> Outcome {
    let process = dependencies.processRunner
    let tracked = GitTrackedTree(runner: process, directory: directory)
    let root: URL
    let layout: BrownfieldStateLayout
    let snapshot: TrackedTreeSnapshot
    let head: String
    do {
      root = try await tracked.repositoryRoot()
      layout = try await tracked.stateLayout()
      snapshot = try await tracked.snapshot()
      head = try await tracked.head()
    } catch {
      throw SetupError(message: error.message)
    }
    let tree = try await baseTree(root: root, runner: process)
    let config = try loadConfig(root: root, layout: layout)
    let areas = try select(areaNames, from: config.areas)

    let store = WarmupTimesStore(layout: layout)
    let known = store.load(tree: tree)
    let runner =
      dependencies.areaRunner
      ?? LeasedDeviceAreaRunner(
        base: LiveAreaCommandRunner(processRunner: process),
        leases: LiveTestDeviceLeases(runner: process))
    let baseline = BaselineStore(
      layout: layout, runner: runner,
      scratch: LiveScratchWorktrees(
        runner: process, repositoryRoot: root.path(percentEncoded: false),
        directory: layout.scratchDirectory))
    let events = dependencies.events ?? EventWriterFactory.make(root: root, enabled: true)
    let generator = XcodeGenerator(runner: process, repositoryRoot: root, layout: layout)
    let notes = Mutex(known.notes)

    let app = qaApp(config: config, areas: areas, root: root)
    let xcodebuild = dependencies.xcodebuild ?? LiveXcodebuild(runner: process)
    // Started beside the base tree's run, so the checkouts the run builds in are warm sooner.
    async let seeded = seed(
      areas: areas, checkout: seedCheckout,
      slots: { () async -> Slots in
        await prepareSlots(
          plan: plan, config: config, areas: areas, layout: layout, revision: head,
          process: process, qa: app != nil)
      },
      qaApp: { slot in
        guard let app else { return nil }
        return await buildQAApp(app, in: slot, xcodebuild: xcodebuild)
      }, tree: snapshot, deadline: dependencies.deadline, process: process, runner: runner)
    let results = await Warmup.run(
      areas: areas,
      dependencies: Warmup.Dependencies(
        layout: layout, repositoryRoot: root.path(percentEncoded: false), trackedTree: snapshot,
        known: known.file, deadline: dependencies.deadline,
        run: { await runner.run($0) },
        generate: { area, body in
          await generate(area, tree: snapshot, generator: generator, body: body)
        },
        finished: { result in
          var lines: [String] = []
          do {
            lines += try await store.record(area: result.area, result.record, tree: tree)
          } catch {
            lines.append("warmup: \(result.area)'s times not written: \(error)")
          }
          do {
            lines += try await baseline.record(result.baseline, tree: tree).map(\.message)
          } catch {
            lines.append("warmup: \(result.area)'s baseline not written: \(error)")
          }
          do {
            try events.append(
              contentsOf: result.events.map {
                HarnessEvent(
                  eventID: UUID().uuidString, time: Date(), head: head,
                  source: HarnessEventSource(route: nil), payload: .warmupRun($0))
              })
          } catch {
            lines.append("warmup: \(result.area)'s warmup.run events not written: \(error)")
          }
          notes.withLock { $0 += lines }
        }))
    let checkouts = await seeded
    return Outcome(
      tree: tree, timesFile: layout.warmup(tree: tree).path, areas: results,
      seeded: checkouts.builds, slots: checkouts.slots, qaSlot: checkouts.qaSlot,
      notes: notes.withLock { $0 } + checkouts.notes)
  }

  /// What the warm-up built in the checkouts the run builds in.
  struct Checkouts: Sendable {
    var builds: [WarmupSeedBuild] = []
    var slots: [String] = []
    var qaSlot: String?
    var notes: [String] = []
  }

  /// The qa app's build in its slot, or why it didn't run.
  typealias QAAppBuild = (build: WarmupSeedBuild?, notes: [String])

  /// The slots the warm-up added: those for tasks, and the 1 kept for `qa run`'s trees.
  struct Slots: Sendable {
    var tasks: [String] = []
    var qa: String?
    var notes: [String] = []
  }

  /// The app `sim up` builds for `qa run`, when 1 of `areas` is the config's 1 `xcode` area and
  /// its container is in the checkout at `root`; `nil` otherwise.
  private static func qaApp(config: BrownfieldConfig, areas: [BrownfieldArea], root: URL)
    -> SimTarget?
  {
    guard areas.contains(where: { $0.xcode != nil }),
      case .success(let target) = SimTarget.brownfield(config),
      (try? SimUp.appBuild(target, in: root, derivedDataPath: "", resultBundlePath: "")) != nil
    else { return nil }
    return target
  }

  /// `sim up`'s build of `target` in the slot at `slot`, into the slot's own `sim up`
  /// DerivedData, so the first `qa run` tree there builds warm.
  private static func buildQAApp(_ target: SimTarget, in slot: String, xcodebuild: any Xcodebuild)
    async -> QAAppBuild
  {
    let worktree = URL(filePath: slot, directoryHint: .isDirectory)
    let derived = SimUpCommand.derivedDataDirectory(root: worktree)
    let folder = derived.deletingLastPathComponent()
    let name = "\(SimUp.derivedDataDirectoryName)-warmup"
    let bundle = folder.appending(path: "\(name).xcresult", directoryHint: .isDirectory)
    let log = folder.appending(path: "\(name).log", directoryHint: .notDirectory)
    // `xcodebuild` refuses a result bundle path that already exists.
    try? FileManager.default.removeItem(at: bundle)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let request: AppBuild.Request
    do {
      // The path as `sim up` passes it, so both builds name 1 DerivedData.
      request = try SimUp.appBuild(
        target, in: worktree, derivedDataPath: derived.path, resultBundlePath: bundle.path)
    } catch {
      return (nil, ["warmup: the qa app not built in \(slot): \(error.message)"])
    }
    let started = ContinuousClock.now
    let outcome: AreaCommandOutcome
    do {
      switch try await xcodebuild.build(request, logPath: log.path) {
      case .exited(0): outcome = .passed
      case .exited(let code), .signaled(let code):
        outcome = .failed(exit: code, tail: "read \(log.path)", junit: nil)
      }
    } catch {
      outcome = .failed(exit: 1, tail: error.message, junit: nil)
    }
    return (
      Warmup.seedBuild(
        area: target.scheme, checkout: slot, outcome: outcome,
        milliseconds: milliseconds(ContinuousClock.now - started)), []
    )
  }

  /// Each xcode area's build in `checkout`, and each swiftpm area's into its prove scratch path,
  /// then the same in each slot `slots` adds, turn by turn (``Warmup/slotTurns(tasks:qa:)``): the
  /// plan checkout takes the contract's build before any task takes a slot, and the contract's gate
  /// shares the machine with 1 slot's builds at a time. Last, each xcode area's tests are built in
  /// `checkout`'s kept prove tree, where its merge gates prove, once nothing waits on the slots.
  private static func seed(
    areas: [BrownfieldArea], checkout: URL?, slots: @Sendable () async -> Slots,
    qaApp: @escaping @Sendable (_ slot: String) async -> QAAppBuild?,
    tree: TrackedTreeSnapshot, deadline: Duration, process: any ProcessRunner,
    runner: any AreaCommandRunning
  ) async -> Checkouts {
    var checkouts = Checkouts()
    if let checkout {
      var path = checkout.path(percentEncoded: false)
      while path.count > 1, path.hasSuffix("/") { path.removeLast() }
      let (builds, notes) = await build(
        areas: areas, in: [path], tree: tree,
        deadline: deadline, process: process, runner: runner)
      checkouts.builds += builds
      checkouts.notes += notes
    }
    let added = await slots()
    checkouts.slots = added.tasks
    checkouts.qaSlot = added.qa
    checkouts.notes += added.notes
    for turn in Warmup.slotTurns(tasks: added.tasks, qa: added.qa) {
      switch turn {
      case .tasks(let paths):
        let (builds, notes) = await build(
          areas: areas, in: paths, tree: tree, deadline: deadline, process: process,
          runner: runner)
        checkouts.builds += builds
        checkouts.notes += notes
      case .qa(let slot):
        if let built = await qaApp(slot) {
          checkouts.builds += built.build.map { [$0] } ?? []
          checkouts.notes += built.notes
        }
      }
    }
    if let checkout {
      let (builds, notes) = await buildProveTree(
        areas: areas, checkout: checkout, deadline: deadline, process: process, runner: runner)
      checkouts.builds += builds
      checkouts.notes += notes
    }
    return checkouts
  }

  /// Every ``Warmup/proveTreeRequest(area:toplevel:layout:deadline:)`` in `checkout`'s kept prove
  /// tree at its `HEAD`, 1 after another.
  private static func buildProveTree(
    areas: [BrownfieldArea], checkout: URL, deadline: Duration, process: any ProcessRunner,
    runner: any AreaCommandRunning
  ) async -> (builds: [WarmupSeedBuild], notes: [String]) {
    guard areas.contains(where: { $0.kind == .xcode }) else { return ([], []) }
    let path = checkout.path(percentEncoded: false)
    let layout: BrownfieldStateLayout
    do {
      layout = try await GitTrackedTree(runner: process, directory: checkout).stateLayout()
    } catch {
      return ([], ["warmup: \(path)'s prove tree not built: \(error.message)"])
    }
    // Only a linked worktree's prove keeps its tree.
    guard layout.gitDir.standardizedFileURL.path != layout.commonDir.standardizedFileURL.path
    else { return ([], []) }
    let scratch = LiveScratchWorktrees(
      runner: process, repositoryRoot: path, directory: layout.scratchDirectory,
      keeping: KeptScratchTrees(keepsIgnoredFiles: true))
    do throws(ScratchWorktreeError) {
      let builds = try await scratch.withScratchTree(
        ScratchTreeRequest(revision: "HEAD", revertTo: "HEAD", copiedPaths: [], revertedPaths: [])
      ) { toplevel in
        var builds: [WarmupSeedBuild] = []
        var top = toplevel.path(percentEncoded: false)
        while top.count > 1, top.hasSuffix("/") { top.removeLast() }
        for area in areas {
          guard
            let request = Warmup.proveTreeRequest(
              area: area, toplevel: top, layout: layout, deadline: deadline)
          else { continue }
          let started = ContinuousClock.now
          let outcome = await runner.run(request)
          builds.append(
            Warmup.seedBuild(
              area: area.name, checkout: top, outcome: outcome,
              milliseconds: milliseconds(ContinuousClock.now - started)))
        }
        return builds
      }
      return (builds, [])
    } catch {
      return ([], ["warmup: \(path)'s prove tree not built: \(error)"])
    }
  }

  /// Every ``Warmup/seedRequest(area:checkout:layout:tree:deadline:)`` and
  /// ``Warmup/proveSeedRequest(area:checkout:layout:tree:deadline:)`` in `paths`, all at once, in
  /// checkout and then config order.
  private static func build(
    areas: [BrownfieldArea], in paths: [String], tree: TrackedTreeSnapshot, deadline: Duration,
    process: any ProcessRunner, runner: any AreaCommandRunning
  ) async -> (builds: [WarmupSeedBuild], notes: [String]) {
    var requests: [(checkout: String, request: AreaCommandRequest)] = []
    var notes: [String] = []
    for path in paths {
      let layout: BrownfieldStateLayout
      do {
        layout = try await GitTrackedTree(
          runner: process, directory: URL(filePath: path, directoryHint: .isDirectory)
        ).stateLayout()
      } catch {
        notes.append("warmup: \(path) not built: \(error.message)")
        continue
      }
      requests += areas.compactMap { area in
        (Warmup.seedRequest(
          area: area, checkout: path, layout: layout, tree: tree, deadline: deadline)
          ?? Warmup.proveSeedRequest(
            area: area, checkout: path, layout: layout, tree: tree, deadline: deadline)).map {
            (path, $0)
          }
      }
    }
    let built = await withTaskGroup(of: (Int, WarmupSeedBuild).self) { group in
      for (index, (checkout, request)) in requests.enumerated() {
        group.addTask {
          let started = ContinuousClock.now
          let outcome = await runner.run(request)
          return (
            index,
            Warmup.seedBuild(
              area: request.area, checkout: checkout, outcome: outcome,
              milliseconds: milliseconds(ContinuousClock.now - started))
          )
        }
      }
      var built: [(Int, WarmupSeedBuild)] = []
      for await result in group { built.append(result) }
      return built
    }
    return (built.sorted { $0.0 < $1.0 }.map(\.1), notes)
  }

  /// Adds `plan`'s slots at `revision`: ``Warmup/taskSlotCount(maxParallel:)`` for the preset's
  /// `max_parallel`, then, with `qa`, 1 more kept for `qa run`'s trees. None without a plan, a
  /// preset, or an xcode or swiftpm area a slot's own build would warm.
  private static func prepareSlots(
    plan: String?, config: BrownfieldConfig, areas: [BrownfieldArea],
    layout: BrownfieldStateLayout, revision: String, process: any ProcessRunner, qa: Bool
  ) async -> Slots {
    guard let plan,
      let count = config.buildPresets[BrownfieldConfigSchema.profileName]?.maxParallel,
      areas.contains(where: { $0.kind == .xcode || $0.kind == .swiftpm })
    else { return Slots() }
    let tasks = Warmup.taskSlotCount(maxParallel: count)
    let common = layout.commonDir.path(percentEncoded: false)
    let pool = WorktreePool(commonDirectory: common, plan: plan)
    do throws(GitWorkspaceError) {
      let main = try TaskWorktree.mainCheckout(commonDirectory: common)
      let added = try await pool.prepare(
        count: tasks + (qa ? 1 : 0), revision: revision,
        workspace: LiveGitWorkspace(runner: process, repositoryRoot: main))
      // Only a pool this warm-up filled from empty has its last slot free for the qa app.
      let all = try pool.state().slots.map(\.path)
      let kept = qa && all.count == tasks + 1 && added.last == all.last ? added.last : nil
      return Slots(tasks: added.filter { $0 != kept }, qa: kept)
    } catch {
      return Slots(notes: ["warmup: \(plan)'s slots not added: \(error)"])
    }
  }

  /// A generator's outcome as the warm-up records it.
  static func generation(
    from outcome: XcodeGenerateOutcome<WarmupTreeRun>, milliseconds: Int
  ) -> WarmupGeneration {
    switch outcome {
    case .generated(let generation, let run):
      .generated(milliseconds: Self.milliseconds(generation.elapsed), run: run)
    case .notInstalled(_, let message):
      .notGenerated(milliseconds: milliseconds, outcome: .notInstalled, detail: message)
    case .versionMismatch(let tool, let pinned, let installed):
      .notGenerated(
        milliseconds: milliseconds, outcome: .failed,
        detail:
          "\(pinned.source) pins \(tool.rawValue) \(pinned.version), but \(installed) is installed")
    case .failed(let tool, let status, let output):
      .notGenerated(
        milliseconds: milliseconds, outcome: .failed,
        detail: "\(tool.rawValue) generate ended \(status):\n\(output)")
    case .blocked(let tool, let reason):
      .notGenerated(
        milliseconds: milliseconds, outcome: .failed,
        detail: "\(tool.rawValue) generate couldn't run: \(reason)")
    }
  }

  private static func generate(
    _ area: BrownfieldArea, tree: TrackedTreeSnapshot, generator: XcodeGenerator,
    body: @escaping @Sendable (String) async -> WarmupTreeRun
  ) async -> WarmupGeneration {
    guard let xcode = area.xcode,
      let request = XcodeGenerateRequest(
        xcode: xcode, generatedProjectTracked: Warmup.generatedProjectTracked(xcode, tree: tree))
    else {
      return .notGenerated(
        milliseconds: 0, outcome: .failed,
        detail: "\(area.name) names no generator manifest in [areas.xcode]")
    }
    let started = ContinuousClock.now
    let outcome = await generator.generate(request) { generation in
      await body(generation.tree.path(percentEncoded: false))
    }
    return generation(from: outcome, milliseconds: milliseconds(ContinuousClock.now - started))
  }

  private static func baseTree(root: URL, runner: any ProcessRunner) async throws(SetupError)
    -> String
  {
    let output: ProcessOutput
    do {
      output = try await runner.run(
        ProcessInvocation(
          executable: "git", arguments: ["rev-parse", "--verify", "HEAD^{tree}"],
          workingDirectory: root.path, timeout: .seconds(60)))
    } catch {
      throw SetupError(message: "git rev-parse HEAD^{tree}: \(error)")
    }
    let tree = output.stdout.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard output.status.isSuccess, !tree.isEmpty else {
      throw SetupError(message: "git rev-parse HEAD^{tree}: \(output.stderr.text)")
    }
    return tree
  }

  private static func loadConfig(root: URL, layout: BrownfieldStateLayout) throws(SetupError)
    -> BrownfieldConfig
  {
    let loaded: LoadedConfig?
    do {
      loaded = try ConfigLoader().loadProfile(repositoryRoot: root, commonDir: layout.commonDir)
    } catch {
      throw SetupError(message: "\(error)")
    }
    guard case .brownfield(let config)? = loaded else {
      throw SetupError(
        message: "\(layout.config.path) holds no brownfield config; run swiftgate discover --apply")
    }
    return config
  }

  /// Every area for `nil`; a name the config lacks fails naming it and the known ones.
  private static func select(_ names: [String]?, from areas: [BrownfieldArea])
    throws(SetupError) -> [BrownfieldArea]
  {
    guard let names else { return areas }
    let unknown = names.filter { name in !areas.contains { $0.name == name } }
    guard unknown.isEmpty else {
      throw SetupError(
        message: "no area named \(unknown.joined(separator: ", ")); the config has "
          + areas.map(\.name).joined(separator: ", "))
    }
    return areas.filter { names.contains($0.name) }
  }

  private static func milliseconds(_ duration: Duration) -> Int {
    Int(
      duration.components.seconds * 1_000
        + duration.components.attoseconds / 1_000_000_000_000_000)
  }

  func run() async throws {
    let directory = URL(
      filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
    let names = areas.map {
      $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter {
        !$0.isEmpty
      }
    }
    let outcome: Outcome
    do {
      outcome = try await Self.warm(
        directory: directory, areaNames: names,
        seedCheckout: seedCheckout.map { URL(filePath: $0, directoryHint: .isDirectory) },
        plan: plan, dependencies: .init())
    } catch {
      FileHandle.standardError.write(Data("warmup: \(error.message)\n".utf8))
      throw ExitCode(Verdict.blocked.exitCode)
    }
    for note in outcome.notes { FileHandle.standardError.write(Data((note + "\n").utf8)) }
    let runs = outcome.areas.flatMap(\.events)
    if json {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      let report = Report(tree: outcome.tree, times: outcome.timesFile, runs: runs)
      Console.write(String(decoding: try encoder.encode(report), as: UTF8.self))
      return
    }
    var lines = ["warmup at tree \(outcome.tree): \(outcome.timesFile)"]
    for result in outcome.areas {
      for step in result.steps {
        lines.append(
          "\(result.area) \(step.step.rawValue): \(step.outcome.rawValue), \(step.milliseconds) ms, "
            + step.cache.rawValue)
        if step.outcome != .passed, let detail = step.detail {
          lines += detail.split(separator: "\n", omittingEmptySubsequences: false).map {
            "  \($0)"
          }
        }
      }
    }
    for slot in outcome.slots { lines.append("added slot \(slot)") }
    if let slot = outcome.qaSlot { lines.append("added slot \(slot) for qa run's trees") }
    for build in outcome.seeded {
      lines.append(
        "\(build.area) build in \(build.checkout): \(build.outcome.rawValue), "
          + "\(build.milliseconds) ms")
      if build.outcome != .passed, let detail = build.detail {
        lines += detail.split(separator: "\n", omittingEmptySubsequences: false).map { "  \($0)" }
      }
    }
    Console.write(lines.joined(separator: "\n"))
  }

  /// `--json`: the base tree, the times file, and every `warmup.run` payload.
  private struct Report: Encodable {
    let tree: String
    let times: String
    let runs: [WarmupRunEvent]
  }
}
