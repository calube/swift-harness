import ArgumentParser
import Foundation
import SwiftGateAdapters
import SwiftGateDomain
import SwiftGateRules

struct CalibrateCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "calibrate",
    abstract: "Run an agent against labelled seeds and judge it against the labels.",
    subcommands: [CalibrateDesignCommand.self, CalibrateBuildCommand.self])
}

struct CalibrateDesignCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "design",
    abstract: "Run the design agents against labelled seeds and report per-agent pass/fail (§12).",
    discussion:
      "Runs every \(DesignCalibrationLayout.agentsDirectory)/<agent>.md with seeds under \(DesignCalibrationLayout.seedsDirectory)/"
      + "<agent>/<case>/ through `claude -p`: the agent's prompt as the system prompt, the model "
      + "its frontmatter names, the case's input.md as the prompt. The label's checks score the "
      + "JSON the agent returns; a judge reads the output only for a label no field carries, and "
      + "a judged answer passes at p >= 0.7. A case that misses any label runs up to twice more "
      + "and passes when two of its attempts meet every label. When every case passes it writes "
      + "\(DesignCalibrationLayout.recordPath) with each case's requested and served models, the "
      + "judge's backend, model and served ids, and the content hash of "
      + "\(DesignCalibrationLayout.agentsDirectory)/design-*.md and "
      + "\(DesignCalibrationLayout.workflowsDirectory)/design-*.js. Each agent's reply is kept "
      + "unmodified at \(RunLayout.treePath(RunLayout.runsDirectory))/<run id>/\(DesignCalibrationReplies.directoryName)/"
      + "<agent>/<case>.txt (a retry's at <case>.attempt-<n>.txt), with the requested and served "
      + "models in <case>.json. `--replay <run id>` judges those replies instead of running the agents, and never writes the record. "
      + "`--judge-backend jev` judges through Jev with TYPESAFE_API_KEY, which sends each "
      + "judged reply to api.typesafe.ai, so it needs `--send-to api.typesafe.ai` or a [judge] "
      + "config naming that host; push never counts a pass judged by any but the default Claude "
      + "judge. "
      + "Exit 0 every case passed (record written, unless replayed), 1 on a failed case or a seed "
      + "defect (record untouched), 2 when claude can't run or answer, a seed can't be read, a "
      + "replayed reply is missing, or a remote judge's host isn't named.")

  @Option(
    help: ArgumentHelp(
      "Run every agent on this model instead of its frontmatter's, for experiments. The "
        + "record it writes never counts as fresh."))
  var model: String?

  @Option(
    help: ArgumentHelp(
      "Judge the replies an earlier run kept under .harness/runs/<run id>/ instead of running "
        + "the agents.",
      valueName: "run id"))
  var replay: String?

  @Option(
    help:
      "The backend that answers judged labels. The record of a pass judged by any but the default never counts as fresh."
  )
  var judgeBackend: JudgeBackend = .claude

  @Option(help: "The judge's model; the backend's default when unset.")
  var judgeModel: String?

  @Option(
    help: ArgumentHelp(
      "The host a remote judge backend may send each judged reply to; `--judge-backend jev` "
        + "needs it, or a [judge] config naming it.",
      valueName: "host"))
  var sendTo: String?

  @OptionGroup var output: OutputOptions

  /// Why the judge these flags name may not send replies where it would, given the repository's
  /// `[judge]` config; `nil` when it may.
  func egressRefusal(configuredJudge: JudgeConfig?) -> String? {
    // A config that loaded has already had its `send_to` checked against the backend's host.
    if sendTo == nil, case .enabled(let configured, _, _) = configuredJudge,
      configured == judgeBackend, configured.egressHost != nil
    {
      return nil
    }
    guard let issue = judgeBackend.egressIssue(sendTo: sendTo, path: "--send-to") else {
      return nil
    }
    guard case .judgeHostNotNamed(_, _, let host) = issue else { return "\(issue)" }
    return "\(issue), or pass --send-to \(host)"
  }

  /// The judge these flags name, built by the judge factory.
  func judge(
    runner: any ProcessRunner, transport: any HTTPTransport = URLSessionTransport(),
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> any Judge {
    // Calibration reads each judged answer's probability itself, so the thresholds go unused.
    let config = JudgeConfig.enabled(
      backend: judgeBackend, thresholds: JudgeThresholds(advisory: 0, block: 1),
      model: judgeModel)
    // `make` returns nil only for a disabled config, which this never is.
    return JudgeFactory.make(
      config, runner: runner, cacheDirectory: nil, transport: transport, environment: environment)
      ?? ClaudeCLIJudge(runner: runner, model: JudgeFactory.defaultModel)
  }

  func validate() throws {
    guard let replay else { return }
    guard RunID.isValid(replay) else {
      throw ValidationError(
        "--replay takes a run id under \(RunLayout.treePath(RunLayout.runsDirectory))/")
    }
    guard model == nil else {
      throw ValidationError("--replay judges replies already made; it can't take --model")
    }
  }

  func run() async throws {
    let root = URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
    let now = Date()  // swiftgate:allow det.date-init — the CLI edge stamps when the pass ran
    let runID = RunID.make(startedAt: now, suffix: UInt32.random(in: .min ... .max))
    let replies = DesignCalibrationReplies(
      root: root, runID: replay ?? runID, mode: replay == nil ? .keep : .replay)
    let configuredJudge = try? StaticCheckInputs.loadConfig(root: root).get()?.judge
    if let refusal = egressRefusal(configuredJudge: configuredJudge) {
      try await StaticCheckRun.execute(root: root, format: output.format, runID: runID) {
        .blocked(reason: "calibrate design: \(refusal)")
      }
      return
    }
    let runner = LiveProcessRunner()
    let judge = judge(runner: runner)
    try await JudgeEventRoute.run(root: root, route: .calibrateDesign, runID: runID) {
      try await StaticCheckRun.execute(root: root, format: output.format, runID: runID) {
        await CalibrateDesignRun.run(
          root: root, runner: runner, model: CalibrationModel.unpinned,
          modelOverride: model, now: now,
          concurrentCases: CalibrateDesignRun.defaultConcurrentCases, replies: replies,
          judge: judge)
      }
    }
  }
}

struct CalibrateBuildCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "build",
    abstract: "Run the build worker and fixer on seeded repositories and judge them (§12).",
    discussion:
      "For each case under \(CalibrationSuite.build.seedsDirectory)/<agent>/<case>/ it builds the "
      + "seed's git repository in a scratch directory, runs the agent there through `claude -p` "
      + "with its own prompt and tools, then checks its return, the files its branch touched, "
      + "the refs it moved, a fixer's resolution, and the seed's acceptance tests. Each agent runs "
      + "on the model its frontmatter names, or \(CalibrationModel.unpinned) when it names none. "
      + "When every "
      + "label is met it writes \(CalibrationSuite.build.recordPath) with the content hash of "
      + "\(CalibrationSuite.build.agentsDescription). Exit 0 all labels met (record written), 1 "
      + "on a missed label or a seed defect (record untouched), 2 when git, swift or claude "
      + "can't run, or a seed can't be read. Costs a real agent run per case.")

  @Option(
    help: ArgumentHelp(
      "Run every agent on this model instead of its frontmatter's, for experiments. The "
        + "record it writes never counts as fresh."))
  var model: String?

  @Option(help: "Minutes each agent run may take before it's stopped.")
  var timeoutMinutes: Int = 60

  @OptionGroup var output: OutputOptions

  func validate() throws {
    guard timeoutMinutes > 0 else { throw ValidationError("--timeout-minutes must be positive") }
  }

  func run() async throws {
    let root = URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
    let now = Date()  // swiftgate:allow det.date-init — the CLI edge stamps when the pass ran
    let runner = LiveProcessRunner()
    let calibration = BuildCalibrationRunner(
      agent: runner, tools: runner, root: root,
      sandboxRoot: FileManager.default.temporaryDirectory.appending(
        path: "swiftgate-calibrate-build-\(Int(now.timeIntervalSince1970))-"
          + "\(ProcessInfo.processInfo.processIdentifier)",
        directoryHint: .isDirectory),
      pluginBin: root.appending(path: "\(CalibrationSuite.pluginDirectory)/bin").path,
      defaultModel: CalibrationModel.unpinned, modelOverride: model,
      agentTimeout: .seconds(timeoutMinutes * 60))
    try await StaticCheckRun.execute(root: root, format: output.format) {
      await CalibrateBuildRun.run(root: root, calibration: calibration, now: now)
    }
  }
}

/// Loads the design seeds and runs each agent on its cases.
enum CalibrateDesignRun {
  /// What the command runs at once: each case is one `claude -p` with no tools, so several run
  /// together without contending for the build machine.
  static let defaultConcurrentCases = 4

  /// - Parameters:
  ///   - model: the model for an agent whose frontmatter names none.
  ///   - modelOverride: every agent's model instead of its own, for experiments.
  static func run(
    root: URL, runner: any ProcessRunner, model: String, modelOverride: String? = nil,
    now: Date, concurrentCases: Int = 1, replies: DesignCalibrationReplies? = nil,
    judge: (any Judge)? = nil
  ) async -> StaticCheckOutcome {
    let calibration = DesignCalibrationRunner(
      runner: runner, unpinnedModel: model, modelOverride: modelOverride, replies: replies,
      judge: judge)
    let judgeName = "\(calibration.judgeIdentity.backend)/\(calibration.judgeIdentity.model)"
    return await CalibrationRun.run(
      root: root, seeds: DesignCalibrationSeeds.load(root: root),
      modelOverride: calibration.modelOverride, now: now, concurrentCases: concurrentCases,
      replayOf: replies?.mode == .replay ? replies?.runID : nil,
      judge: calibration.judgeIdentity, retry: .twoOfThree
    ) { agent, seed, attempt throws(CalibrationCaseError) in
      let run = try await calibration.run(agent: agent, seed: seed, attempt: attempt)
      var what = "\(agent.name)/\(seed.name) on \(run.result.model)"
      if !run.servedModels.isEmpty {
        what += " (served \(run.servedModels.joined(separator: ", ")))"
      }
      if !seed.label.judgeQuestions.isEmpty {
        what += ", judged by \(judgeName)"
        if !run.judgeServedModels.isEmpty {
          what += " (served \(run.judgeServedModels.joined(separator: ", ")))"
        }
      }
      var note = CalibrationRun.usage(
        what, costUSD: run.costUSD, durationMilliseconds: run.durationMilliseconds)
      if let replyPath = run.replyPath { note += "; reply at \(replyPath)" }
      return .init(result: run.result, note: note, judgeServedModels: run.judgeServedModels)
    }
  }
}

/// Loads the build seeds and runs each agent on its seeded repository.
enum CalibrateBuildRun {
  static func run(root: URL, calibration: BuildCalibrationRunner, now: Date) async
    -> StaticCheckOutcome
  {
    await CalibrationRun.run(
      root: root, seeds: BuildCalibrationSeeds.load(root: root),
      modelOverride: calibration.modelOverride, now: now
    ) { agent, seed, _ throws(CalibrationCaseError) in
      let run = try await calibration.run(agent: agent, seed: seed)
      var note = CalibrationRun.usage(
        "\(agent.name)/\(seed.name) on \(calibration.model(of: agent))", costUSD: run.costUSD,
        durationMilliseconds: run.durationMilliseconds)
      if let sandbox = run.sandbox { note += "; its repository is kept at \(sandbox)" }
      return .init(result: run.result, note: note)
    }
  }
}

/// What every suite shares: seed defects stop the run before any agent is called, so a broken
/// seed set costs nothing; the pass record is written only when nothing missed.
enum CalibrationRun {
  /// Every rule a calibration run reports; a finding's id is `calibrate-<suite>.<rule>`.
  enum Rule: String, Sendable, CaseIterable {
    case usage
    case seedDefect = "seed-defect"
    case labelMissed = "label-missed"
    case passed
    case noSeeds = "no-seeds"
    case missingLabel = "missing-label"
    case missingInput = "missing-input"
    case missingEntry = "missing-entry"
    case invalidLabel = "invalid-label"
    case unknownAgent = "unknown-agent"
    case uncalibratedAgent = "uncalibrated-agent"
  }

  static func ruleID(_ suite: CalibrationSuite, _ rule: Rule) -> String {
    "calibrate-\(suite.rawValue).\(rule.rawValue)"
  }

  struct CaseRun: Sendable {
    let result: CalibrationRecord.CaseResult
    /// Shown as a non-gating `usage` finding, such as what the agent run cost.
    let note: String?
    /// The ids the judge reported serving this case's judged labels.
    var judgeServedModels: [String] = []
  }

  static func usage(_ what: String, costUSD: Double?, durationMilliseconds: Int?) -> String {
    var note = what
    if let costUSD { note += String(format: ", $%.2f", costUSD) }
    if let durationMilliseconds { note += ", \(durationMilliseconds / 1000)s" }
    return note
  }

  /// Runs up to `concurrentCases` cases at once, and judges them in seed order.
  /// - Parameters:
  ///   - replayOf: the run whose kept replies were judged. A replay proves nothing about the
  ///     agents, so it never writes the record.
  ///   - judge: who answers judged labels, recorded with the ids that served it; `nil` for a suite
  ///     with no judge.
  ///   - retry: when a case that missed runs again, and what its attempts add up to.
  ///   - runCase: runs one attempt at a case, numbered from 1.
  static func run<Label>(
    root: URL, seeds: CalibrationSeeds<Label>, modelOverride: String?, now: Date,
    concurrentCases: Int = 1, replayOf: String? = nil, judge: JudgeIdentity? = nil,
    retry: CalibrationRetryPolicy = .singleAttempt,
    runCase:
      @escaping @Sendable (CalibrationSeeds<Label>.Agent, CalibrationSeeds<Label>.Case, Int)
      async throws(CalibrationCaseError) -> CaseRun
  ) async -> StaticCheckOutcome {
    let suite = Label.suite
    let unreadable = seeds.problems.compactMap { problem -> String? in
      guard case .unreadable(let path, let reason) = problem else { return nil }
      return "can't read \(path): \(reason)"
    }
    if !unreadable.isEmpty {
      return .blocked(reason: "calibrate \(suite.rawValue): " + unreadable.joined(separator: "; "))
    }
    if !seeds.problems.isEmpty {
      return checked(seeds.problems.flatMap { findings($0, suite: suite) })
    }

    var judgeRecord: CalibrationRecord.JudgeRecord?
    if let judge {
      guard let backend = JudgeBackend(rawValue: judge.backend) else {
        return .blocked(
          reason: "calibrate \(suite.rawValue): the judge backend `\(judge.backend)` can't be "
            + "recorded")
      }
      judgeRecord = .init(backend: backend, model: judge.model, servedModels: nil)
    }
    var results: [CalibrationRecord.CaseResult] = []
    var judgeServed: Set<String> = []
    var notes: [Finding] = []
    var defects: [Finding] = []
    let jobs = seeds.agents.flatMap { agent in agent.cases.map { (agent: agent, seed: $0) } }
    var outcomes = [Result<[CaseRun], CalibrationCaseError>?](repeating: nil, count: jobs.count)
    await withTaskGroup(of: (Int, Result<[CaseRun], CalibrationCaseError>).self) { group in
      var next = 0
      var inFlight = 0
      // A blocked case means the environment can't answer, so no new case starts after one.
      var blocked = false
      while true {
        while !blocked, next < jobs.count, inFlight < max(concurrentCases, 1) {
          let index = next
          let job = jobs[index]
          group.addTask {
            // A case's attempts run one after another: each depends on how the last went.
            var runs: [CaseRun] = []
            do throws(CalibrationCaseError) {
              repeat {
                runs.append(try await runCase(job.agent, job.seed, runs.count + 1))
              } while retry.verdict(runs.map { attemptOutcome($0.result) }) == .retry
              return (index, .success(runs))
            } catch {
              return (index, .failure(error))
            }
          }
          next += 1
          inFlight += 1
        }
        guard let (index, outcome) = await group.next() else { break }
        inFlight -= 1
        outcomes[index] = outcome
        if case .failure(.blocked) = outcome { blocked = true }
      }
    }
    var missed: [Finding] = []
    var attemptsByCase: [[CalibrationAttemptOutcome]] = []
    for (job, outcome) in zip(jobs, outcomes) {
      switch outcome {
      case .success(let runs):
        let attempts = runs.map { attemptOutcome($0.result) }
        attemptsByCase.append(attempts)
        let file = "\(suite.seedsDirectory)/\(job.agent.name)/\(job.seed.name)"
        let tally = "[" + attempts.map(\.rawValue).joined(separator: ", ") + "]"
        for (offset, run) in runs.enumerated() {
          judgeServed.formUnion(run.judgeServedModels)
          if let note = run.note {
            let attempt = runs.count > 1 ? "attempt \(offset + 1): " : ""
            notes += make(suite, .usage, .nit, file: job.seed.directory, attempt + note)
          }
        }
        guard let decided = runs.last?.result else { continue }
        if retry.verdict(attempts) == .passed {
          let served = runs.compactMap(\.result.servedModels)
          results.append(
            .init(
              agent: decided.agent, caseName: decided.caseName, model: decided.model,
              servedModels: served.isEmpty ? nil : Array(Set(served.joined())).sorted(),
              answers: decided.answers, attempts: attempts))
          if runs.count > 1 {
            let misses = runs.enumerated().flatMap { offset, run in
              run.result.answers.filter { !$0.met }.map {
                "attempt \(offset + 1) \(missDescription($0))"
              }
            }
            notes += make(
              suite, .usage, .nit, file: file,
              "\(decided.agent)/\(decided.caseName) on \(decided.model) passed \(tally): "
                + misses.joined(separator: "; "))
          }
          continue
        }
        for (offset, run) in runs.enumerated() {
          for answer in run.result.answers where !answer.met {
            missed += make(
              suite, .labelMissed, .major, file: file,
              "\(run.result.agent)/\(run.result.caseName) on \(run.result.model), attempt "
                + "\(offset + 1) of \(tally): \(missDescription(answer))")
          }
        }
      case .failure(.seedDefect(let reason)):
        defects += make(
          suite, .seedDefect, .major, file: job.seed.directory,
          "\(job.agent.name)/\(job.seed.name): \(reason)")
      case .failure(.blocked(let reason)):
        return .blocked(
          reason: "calibrate \(suite.rawValue): \(job.agent.name)/\(job.seed.name): \(reason)")
      case nil:
        return .blocked(
          reason: "calibrate \(suite.rawValue): \(job.agent.name)/\(job.seed.name) never finished")
      }
    }

    missed = defects + missed
    if !missed.isEmpty || !retry.runPassed(attemptsByCase) { return checked(missed + notes) }

    let agents = Set(results.map(\.agent)).count
    let retried = results.filter { ($0.attempts?.count ?? 1) > 1 }.count
    let metEvery =
      "met every label"
      + (retried == 0
        ? ""
        : " (\(retried) of them after a miss, on \(retry.requiredPasses) of "
          + "\(retry.maxAttempts) attempts)")
    if let replayOf {
      return checked(
        make(
          suite, .passed, .nit, file: suite.recordPath,
          "replay of \(replayOf): \(results.count) case(s) across \(agents) agent(s) \(metEvery); "
            + "\(suite.recordPath) is left untouched, since a replay runs no agent")
          + notes)
    }

    let hashed: [CalibrationHash.File]
    do {
      hashed = try CalibrationHash.discover(root: root, suite: suite)
    } catch {
      return .blocked(
        reason: "calibrate \(suite.rawValue): can't read the \(suite.rawValue) prompts to hash: "
          + "\(error)")
    }
    let record = CalibrationRecord(
      contentHash: CalibrationHash.hash(hashed), hashedFiles: hashed.map(\.path),
      modelOverride: modelOverride, passedAt: now, cases: results,
      judge: judgeRecord.map {
        .init(backend: $0.backend, model: $0.model, servedModels: judgeServed.sorted())
      })
    do {
      try record.encoded().write(to: root.appending(path: suite.recordPath), options: .atomic)
    } catch {
      return .blocked(
        reason: "calibrate \(suite.rawValue): can't write \(suite.recordPath): \(error)")
    }
    return checked(
      make(
        suite, .passed, .nit, file: suite.recordPath,
        "\(results.count) case(s) across \(agents) agent(s) \(metEvery); recorded content "
          + "hash \(record.contentHash)"
          + (modelOverride.map {
            " on the `--model \($0)` override, which push never counts as fresh"
          } ?? " with each agent on its own model")) + notes)
  }

  /// An attempt passes when every one of its label checks is met.
  private static func attemptOutcome(_ result: CalibrationRecord.CaseResult)
    -> CalibrationAttemptOutcome
  {
    result.answers.allSatisfy(\.met) ? .pass : .miss
  }

  private static func missDescription(_ answer: CalibrationRecord.QuestionResult) -> String {
    let margin =
      answer.answered == answer.expected
      ? ", below the \(String(format: "%.2f", CalibrationRecord.QuestionResult.passMargin)) "
        + "a judged answer needs"
      : ""
    return "`\(answer.question)` answered `\(answer.answered)` "
      + "(p=\(String(format: "%.2f", answer.probability))\(margin)), label expects "
      + "`\(answer.expected)`"
  }

  private static func checked(_ findings: [Finding]) -> StaticCheckOutcome {
    .checked(RuleRunResult(findings: findings, allowances: []))
  }

  /// Every argument here is non-empty by construction, so the report contract can't reject it.
  private static func make(
    _ suite: CalibrationSuite, _ rule: Rule, _ severity: Severity, file: String,
    _ message: String
  ) -> [Finding] {
    guard
      let finding = try? Finding(
        ruleID: ruleID(suite, rule), severity: severity, file: file, line: nil,
        message: message, failureScenario: nil)
    else { return [] }
    return [finding]
  }

  private static func findings<Label>(
    _ problem: CalibrationSeeds<Label>.Problem, suite: CalibrationSuite
  ) -> [Finding] {
    let layout = "see \(suite.seedsDirectory)/README.md"
    return switch problem {
    case .noSeeds(let path):
      make(
        suite, .noSeeds, .major, file: path,
        "no calibration seeds: nothing to calibrate (\(layout))")
    case .missingLabel(let path):
      make(
        suite, .missingLabel, .major, file: path,
        "case \(path) has no \(CalibrationSuite.labelFile) (\(layout))")
    case .missingInput(let path):
      make(
        suite, .missingInput, .major, file: path,
        "case \(path) has no \(CalibrationSuite.inputFile) (\(layout))")
    case .missingEntry(let path):
      make(suite, .missingEntry, .major, file: path, "case entry \(path) is missing (\(layout))")
    case .invalidLabel(let path, let reason):
      make(suite, .invalidLabel, .major, file: path, "\(path): \(reason)")
    case .unknownAgent(let path):
      make(
        suite, .unknownAgent, .major, file: path,
        "seeds in \(path) name no \(suite.agentsDescription) agent")
    case .uncalibratedAgent(let path):
      make(
        suite, .uncalibratedAgent, .major, file: path,
        "\(path) has no calibration case under \(suite.seedsDirectory)")
    case .unreadable: []
    }
  }
}
