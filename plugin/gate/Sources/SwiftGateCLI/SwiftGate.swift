import ArgumentParser
import Foundation
import SwiftGateAdapters
import SwiftGateDomain

enum SwiftGateVersion {
  static let current = "0.1.0"
}

@main
struct SwiftGate: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "swiftgate",
    abstract: "The single gate for swift-harness: lint, architecture, tests, and evidence.",
    version: SwiftGateVersion.current,
    subcommands: [
      CommentsCommand.self, TestlintCommand.self, LintCommand.self, ImpactCommand.self,
      ArchCommand.self, SelfTestCommand.self, TestCommand.self, CoverageCommand.self,
      CheckCommand.self, StatsCommand.self, HookCommand.self, ProveCommand.self,
      StressCommand.self, ReachCommand.self, MutateCommand.self, SnapshotsCommand.self,
      DoctorCommand.self,
      GCCommand.self, BootstrapCommand.self, ReviewInputCommand.self, ReviewSynthCommand.self,
      JudgeCommand.self,
      EvidenceCommand.self, ProbeCommand.self, DesignScopeCommand.self, DesignLintCommand.self,
      DesignDiffCommand.self, DesignRenderCommand.self, DocsLintCommand.self, ProseCommand.self,
      PlanCommand.self, PlanScheduleCommand.self, PlanLintCommand.self, ContextPackCommand.self,
      IndexCommand.self, CalibrateCommand.self,
      BuildCommand.self, LedgerCommand.self, WorktreeCommand.self,
      ModuleGraphCommand.self,
      SurfaceCheckCommand.self,
      SprintCommand.self,
      SpecPageCommand.self,
      DesignTelemetryCommand.self,
      EventsCommand.self,
      DiscoverCommand.self, ClaudeCommand.self, RunCommand.self, WarmupCommand.self,
      XcodeCommand.self, AllowCommand.self,
      ReportCommand.self, ViewCommand.self,
      SimCommand.self, QACommand.self, TestOnlyCommand.self,
    ]
  )

  /// Every command runs under a judge event scope naming no route, so a judge call from a route
  /// that never names itself is still recorded, and counted as unattributed.
  /// Every event names the binary `bin/swiftgate` exec'd, read here once. The hash is cleared
  /// from the environment after, since it names this binary and not one a child process runs.
  /// Every command's builds stay within `SWIFTGATE_BUILD_JOBS`, which stays in the environment so
  /// a `swiftgate` a child process runs honours it too. Its builds and test runs also take the
  /// lock `SWIFTGATE_MACHINE_LOCK` names.
  static func main() async {
    let buildJobs: BuildJobs?
    switch BuildJobs.entry(
      arguments: Array(CommandLine.arguments.dropFirst()),
      environment: ProcessInfo.processInfo.environment)
    {
    case .run(let jobs): buildJobs = jobs
    case .runNarrowed(let jobs, let problem):
      buildJobs = jobs
      FileHandle.standardError.write(
        Data("swiftgate: \(problem); this hook's builds run \(jobs.count) job\n".utf8))
    case .refuse(let problem):
      FileHandle.standardError.write(Data("swiftgate: \(problem)\n".utf8))
      Foundation.exit(Verdict.blocked.exitCode)
    }
    let machineLock: MachineLockHolder?
    do throws(MachineLock.Invalid) {
      machineLock = try MachineLock.read(
        arguments: Array(CommandLine.arguments.dropFirst()),
        environment: ProcessInfo.processInfo.environment
      ).map { lock in
        MachineLockHolder(lock) { FileHandle.standardError.write(Data("swiftgate: \($0)\n".utf8)) }
      }
    } catch {
      FileHandle.standardError.write(Data("swiftgate: \(error)\n".utf8))
      Foundation.exit(Verdict.blocked.exitCode)
    }
    let keepsTrees = KeptTrees.isOn(environment: ProcessInfo.processInfo.environment)
    let binary = GateBinaryReader.read(environment: ProcessInfo.processInfo.environment)
    unsetenv(GateBinary.sourceHashVariable)
    for problem in binary.problems {
      FileHandle.standardError.write(Data("swiftgate: \(problem)\n".utf8))
    }
    let root = URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
    let scope = JudgeEventScope(
      log: StderrReportingLog(inner: HarnessEventFiles(root: root, binary: binary.binary)),
      now: { Date() }, newID: { UUID().uuidString.lowercased() },
      source: HarnessEventSource(route: nil),
      secrets: JudgeBackend.allCases.compactMap {
        $0.keyVariable.flatMap { ProcessInfo.processInfo.environment[$0] }
      })
    await GateBinaryScope.$current.withValue(binary.binary) {
      await BuildJobsScope.$current.withValue(buildJobs) {
        await MachineLockScope.$current.withValue(machineLock) {
          await KeptTreesScope.$isOn.withValue(keepsTrees) {
            await JudgeEventScope.bind(scope) { await Self.main(nil) }
          }
        }
      }
    }
  }
}

/// Says on stderr when an event can't be written, for a scope no route reports for.
struct StderrReportingLog: HarnessEventWriting {
  let inner: any HarnessEventWriting

  func append(_ event: HarnessEvent) throws(HarnessEventWriteError) {
    do throws(HarnessEventWriteError) {
      try inner.append(event)
    } catch {
      FileHandle.standardError.write(Data("swiftgate: judge event not written: \(error)\n".utf8))
      throw error
    }
  }
}

/// A command registered ahead of its behavior task is a stub until that task lands (one task per
/// file or command group — see the owning plan's merge-points table). A stub parses its
/// documented arguments, reports which command was called, and exits 2 ("gate error": the
/// behavior does not exist yet), never 0 — so a stub can never pass a gate silently.
enum StubCommand {
  static func notImplemented(_ commandPath: String, json: Bool) throws -> Never {
    Console.write(
      json
        ? "{\"command\":\"\(commandPath)\",\"status\":\"not-implemented\"}"
        : "\(commandPath): not implemented yet")
    throw ExitCode(Verdict.blocked.exitCode)
  }
}
