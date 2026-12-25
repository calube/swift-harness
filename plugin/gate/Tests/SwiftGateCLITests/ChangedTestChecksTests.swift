import Foundation
import SwiftGateAdapters
import SwiftGateDomain
import SwiftGateTestSupport
import Synchronization
import Testing

@testable import SwiftGateCLI

/// `prove`, `stress` and per-test reach over the probe package, with `swift test` replayed from
/// recorded runs and the scratch worktree faked.
@Suite("prove, stress and reach")
struct ChangedTestChecksTests {
  private static let testFile = "XUnitProbe/Tests/ProbeTests/PassTests.swift"
  private static let sourceFile = "XUnitProbe/Sources/Probe/Probe.swift"

  /// The probe repository with `PassTests.swift` on disk, changed along with `Probe.swift`.
  private struct Setup {
    let repository: ProbeRepository
    let git: FakeGit

    init(
      sourceChanged: Bool = true, ancestors: Set<String> = [], before: String? = nil
    ) throws {
      repository = try ProbeRepository()
      try repository.write(
        ChangedTestChecksTests.testFile,
        try String(
          contentsOf: Fixture.gateDirectory.appending(
            path: "Fixtures/swifttest/XUnitProbe/Tests/ProbeTests/PassTests.swift"),
          encoding: .utf8))
      git = FakeGit(
        changed: [ChangedTestChecksTests.testFile]
          + (sourceChanged ? [ChangedTestChecksTests.sourceFile] : []),
        mergeBase: "base",
        addedSince: [AddedLines(path: ChangedTestChecksTests.testFile, ranges: [1...15])],
        contentsAtRef: before.map { [ChangedTestChecksTests.testFile: $0] } ?? [:],
        ancestors: ancestors)
    }

    func environment(
      main: FakeSwiftPM, reverted: FakeSwiftPM? = nil, scratch: FakeScratchWorktrees? = nil
    ) -> ChangedTestChecks.Environment {
      let revertedSwiftPM = reverted ?? main
      return ChangedTestChecks.Environment(
        root: repository.root, git: git, swiftPM: main,
        scratch: scratch ?? FakeScratchWorktrees(root: Self.recordedRoot),
        scratchSwiftPM: { _ in revertedSwiftPM })
    }

    /// Where the recorded runs' compiler paths point, so a replayed compile error is located.
    static let recordedRoot = URL(filePath: "\(Fixture.repositoryRoot)/gate/Fixtures/swifttest")

    func graph() throws -> ModuleGraph {
      try ModuleGraph(packages: [try ProbeRepository.manifest()])
    }

    /// A recorded llvm-cov export rewritten to this repository's root as llvm-cov spells it;
    /// returns its path.
    func coverage(_ fixture: String) throws -> String {
      let export = try Fixture.text("SwiftTest/\(fixture)").replacingOccurrences(
        of: "\(Fixture.repositoryRoot)/gate/Fixtures/swifttest",
        with: CanonicalPath.of(repository.root))
      try repository.write(".coverage/\(fixture)", export)
      return repository.root.appending(path: ".coverage/\(fixture)").path
    }

    func remove() { repository.remove() }
  }

  private func prove(_ setup: Setup, _ environment: ChangedTestChecks.Environment) async throws
    -> ChangedTestJudgement
  {
    let graph = try setup.graph()
    return await ChangedTestChecks.prove(
      environment, graph: graph, base: "origin/main", context: setup.repository.context())
  }

  @Test(
    "tests that pass on the change and fail on assertions with the source reverted are GREEN, and only the source is reverted — catches prove reverting the tests themselves"
  )
  func proven() async throws {
    let setup = try Setup()
    defer { setup.remove() }
    let scratch = FakeScratchWorktrees(root: Setup.recordedRoot)
    let main = try ProbeRepository.swiftPM(replaying: "pass")
    let reverted = try ProbeRepository.swiftPM(replaying: "reverted")

    let judgement = try await prove(
      setup, setup.environment(main: main, reverted: reverted, scratch: scratch))

    #expect(judgement.verdict == .green)
    #expect(
      scratch.requests == [
        ScratchTreeRequest(
          revision: "HEAD", revertTo: "base", copiedPaths: [Self.testFile],
          revertedPaths: [Self.sourceFile])
      ])
    let filter = #"(^ProbeTests\.PassXCTests/testDoubles$|^ProbeTests\.PassSwiftTests/doubles\(\))"#
    #expect(main.testRequests.map(\.filters) == [[filter]])
    #expect(reverted.testRequests.map(\.filters) == [[filter]])
    #expect(
      judgement.findings.map(\.message).contains {
        $0.hasPrefix("prove: 2 of 2 new or changed host tests fail on an assertion")
      })
  }

  @Test(
    "a test the merge base already holds is left out of the changed tests — catches prove judging a test nobody edited because an added line falls inside it"
  )
  func heldAtMergeBase() async throws {
    let setup = try Setup(
      before: """
        import XCTest

        final class PassXCTests: XCTestCase {
          func testDoubles() {
            XCTAssertEqual(double(2), 4)
          }
        }
        """)
    defer { setup.remove() }

    let selection = try await ChangedTestChecks.select(
      setup.environment(main: try ProbeRepository.swiftPM(replaying: "pass")),
      graph: try setup.graph(), base: "origin/main"
    ).get()

    #expect(selection.tests.map(\.id) == ["ProbeTests.PassSwiftTests/doubles()"])
    #expect(setup.git.contentRefs == ["base"])
  }

  @Test(
    "tests that still pass with the source reverted are RED not-proven — catches a test unrelated to the change passing prove"
  )
  func notProven() async throws {
    let setup = try Setup()
    defer { setup.remove() }

    let judgement = try await prove(
      setup,
      setup.environment(
        main: try ProbeRepository.swiftPM(replaying: "pass"),
        reverted: try ProbeRepository.swiftPM(replaying: "pass")))

    #expect(judgement.verdict == .red)
    #expect(judgement.findings.filter { $0.ruleID == ProofRules.notProvenRuleID }.count == 2)
  }

  @Test(
    "tests that only stop compiling with the source reverted are RED compile-only — catches a compile error accepted as a failing test"
  )
  func compileOnly() async throws {
    let setup = try Setup()
    defer { setup.remove() }

    let judgement = try await prove(
      setup,
      setup.environment(
        main: try ProbeRepository.swiftPM(replaying: "pass"),
        reverted: try ProbeRepository.swiftPM(replaying: "compile-only")))

    #expect(judgement.verdict == .red)
    #expect(judgement.findings.filter { $0.ruleID == ProofRules.compileOnlyRuleID }.count == 2)
  }

  @Test(
    "tests compile-only at the merge base are retried at a proof base, where failing on an assertion proves them — catches a test of new API that no build can prove"
  )
  func compileOnlyProvenAtProofBase() async throws {
    let setup = try Setup(ancestors: ["surface"])
    defer { setup.remove() }
    let scratch = FakeScratchWorktrees(root: Setup.recordedRoot)
    let trees = [
      try ProbeRepository.swiftPM(replaying: "compile-only"),
      try ProbeRepository.swiftPM(replaying: "reverted"),
    ]
    let made = Mutex(0)
    let environment = ChangedTestChecks.Environment(
      root: setup.repository.root, git: setup.git,
      swiftPM: try ProbeRepository.swiftPM(replaying: "pass"), scratch: scratch,
      scratchSwiftPM: { _ in
        made.withLock { count in
          defer { count += 1 }
          return trees[min(count, trees.count - 1)]
        }
      })

    let judgement = await ChangedTestChecks.prove(
      environment, graph: try setup.graph(), base: "origin/main", proofBases: ["surface"],
      context: setup.repository.context())

    #expect(judgement.verdict == .green)
    #expect(scratch.requests.map(\.revertTo) == ["base", "surface"])
    #expect(
      judgement.findings.map(\.message).contains {
        $0.hasPrefix(
          "prove: 2 of 2 new or changed host tests fail on an assertion with the source change "
            + "reverted, 2 of them at a proof base")
      })
  }

  /// An environment whose scratch trees replay `scenarios` in order, the last one repeating.
  private func environment(
    _ setup: Setup, scratch: FakeScratchWorktrees, reverted scenarios: [String]
  )
    throws -> ChangedTestChecks.Environment
  {
    let trees = try scenarios.map { try ProbeRepository.swiftPM(replaying: $0) }
    let made = Mutex(0)
    return ChangedTestChecks.Environment(
      root: setup.repository.root, git: setup.git,
      swiftPM: try ProbeRepository.swiftPM(replaying: "pass"), scratch: scratch,
      scratchSwiftPM: { _ in
        made.withLock { count in
          defer { count += 1 }
          return trees[min(count, trees.count - 1)]
        }
      })
  }

  @Test(
    "a package whose target is emptied at the merge base is retried at the proof base, where its tests fail on an assertion and are proven — catches a proof base tried only for compile-only tests"
  )
  func emptiedTargetProvenAtProofBase() async throws {
    let setup = try Setup(ancestors: ["surface"])
    defer { setup.remove() }
    let scratch = FakeScratchWorktrees(root: Setup.recordedRoot)

    let judgement = await ChangedTestChecks.prove(
      try environment(setup, scratch: scratch, reverted: ["emptied-target", "reverted"]),
      graph: try setup.graph(), base: "origin/main", proofBases: ["surface"],
      context: setup.repository.context())

    #expect(judgement.verdict == .green)
    #expect(scratch.requests.map(\.revertTo) == ["base", "surface"])
    #expect(!judgement.findings.contains { $0.ruleID == ProofRules.noEvidenceRuleID })
    #expect(
      judgement.findings.map(\.message).contains {
        $0.hasPrefix(
          "prove: 2 of 2 new or changed host tests fail on an assertion with the source change "
            + "reverted, 2 of them at a proof base")
      })
  }

  @Test(
    "a package whose target is emptied at the merge base with no proof base is RED compile-only, never BLOCKED — catches a missing surface commit read as an environment failure"
  )
  func emptiedTargetWithoutProofBase() async throws {
    let setup = try Setup()
    defer { setup.remove() }

    let judgement = try await prove(
      setup,
      setup.environment(
        main: try ProbeRepository.swiftPM(replaying: "pass"),
        reverted: try ProbeRepository.swiftPM(replaying: "emptied-target")))

    #expect(judgement.verdict == .red)
    #expect(judgement.findings.filter { $0.ruleID == ProofRules.compileOnlyRuleID }.count == 2)
    #expect(!judgement.findings.contains { $0.ruleID == ProofRules.noEvidenceRuleID })
  }

  @Test(
    "an environment failure at the merge base and again at the proof base is BLOCKED — catches the retry forgiving a broken environment"
  )
  func environmentFailureAtEveryBase() async throws {
    let setup = try Setup(ancestors: ["surface"])
    defer { setup.remove() }
    let scratch = FakeScratchWorktrees(root: Setup.recordedRoot)

    let judgement = await ChangedTestChecks.prove(
      try environment(setup, scratch: scratch, reverted: ["stale-module-cache"]),
      graph: try setup.graph(), base: "origin/main", proofBases: ["surface"],
      context: setup.repository.context())

    #expect(judgement.verdict == .blocked)
    #expect(scratch.requests.map(\.revertTo) == ["base", "surface"])
  }

  @Test(
    "a proof base that isn't an ancestor of HEAD is BLOCKED and builds nothing — catches a proof against code the change never went through"
  )
  func proofBaseMustBeAnAncestor() async throws {
    let setup = try Setup(ancestors: [])
    defer { setup.remove() }
    let scratch = FakeScratchWorktrees(root: Setup.recordedRoot)

    let judgement = await ChangedTestChecks.prove(
      setup.environment(main: try ProbeRepository.swiftPM(replaying: "pass"), scratch: scratch),
      graph: try setup.graph(), base: "origin/main", proofBases: ["elsewhere"],
      context: setup.repository.context())

    #expect(judgement.verdict == .blocked)
    #expect(scratch.requests.isEmpty)
    #expect(
      judgement.findings.contains {
        $0.ruleID == ProofRules.noEvidenceRuleID && $0.message.contains("elsewhere")
      })
  }

  @Test(
    "with no production source changed there is nothing to revert: no scratch tree, GREEN with a note — catches test-only changes failing prove"
  )
  func testOnlyChange() async throws {
    let setup = try Setup(sourceChanged: false)
    defer { setup.remove() }
    let scratch = FakeScratchWorktrees(root: Setup.recordedRoot)

    let judgement = try await prove(
      setup,
      setup.environment(main: try ProbeRepository.swiftPM(replaying: "pass"), scratch: scratch))

    #expect(judgement.verdict == .green)
    #expect(scratch.requests.isEmpty)
    #expect(judgement.findings.map(\.severity) == [.nit])
  }

  @Test(
    "a changed template or self-test seed outside the module graph is reverted like production source, not kept like the test, while other files outside it keep the change — catches a template- or seed-guarding test permanently not-proven"
  )
  func templateInputIsReverted() async throws {
    let setup = try Setup()
    defer { setup.remove() }
    let templatePath = "plugin/templates/AGENTS.md"
    let seedPath = "plugin/gate/Fixtures/seeds/docs-lint/local-path/docs/example.md"
    let docPath = "docs/index.md"
    let git = FakeGit(
      changed: [Self.testFile, Self.sourceFile, templatePath, seedPath, docPath], mergeBase: "base",
      addedSince: [AddedLines(path: Self.testFile, ranges: [1...15])])
    let scratch = FakeScratchWorktrees(root: Setup.recordedRoot)
    let revertedSwiftPM = try ProbeRepository.swiftPM(replaying: "reverted")
    let environment = ChangedTestChecks.Environment(
      root: setup.repository.root, git: git,
      swiftPM: try ProbeRepository.swiftPM(replaying: "pass"), scratch: scratch,
      scratchSwiftPM: { _ in revertedSwiftPM })

    _ = try await prove(setup, environment)

    let request = try #require(scratch.requests.first)
    #expect(request.revertedPaths.contains(templatePath))
    #expect(!request.copiedPaths.contains(templatePath))
    #expect(request.revertedPaths.contains(seedPath))
    #expect(!request.copiedPaths.contains(seedPath))
    #expect(request.copiedPaths.contains(docPath))
    #expect(!request.revertedPaths.contains(docPath))
  }

  /// What `prove` reverts and copies for `changed`, in a project at `app/` whose package also has
  /// the test-support module `ProbeTestSupport`.
  private func scratchRequest(changed: [String], config: ProveConfig) async throws
    -> ScratchTreeRequest
  {
    let setup = try Setup()
    defer { setup.remove() }
    let probe = try ProbeRepository.manifest()
    let package = PackageManifest(
      name: probe.name, path: probe.path,
      targets: probe.targets + [
        PackageTarget(
          name: "ProbeTestSupport", type: .library, path: "XUnitProbe/Sources/ProbeTestSupport")
      ])
    let graph = try ModuleGraph(
      packages: [package],
      config: try Config(
        xcode: "26.2", appScheme: "Probe", packages: ["XUnitProbe"],
        simulator: SimulatorConfig(device: "iPhone 17", os: "26.2"),
        modules: [
          ModuleOverride(name: "ProbeTestSupport", kind: .testSupport, reason: "shared fixtures")
        ]))
    let testFile = "app/\(Self.testFile)"
    let scratch = FakeScratchWorktrees(root: Setup.recordedRoot)
    let revertedSwiftPM = try ProbeRepository.swiftPM(replaying: "reverted")
    let environment = ChangedTestChecks.Environment(
      root: setup.repository.root,
      git: FakeGit(
        changed: [testFile] + changed, mergeBase: "base", prefix: "app/",
        addedSince: [AddedLines(path: testFile, ranges: [1...15])]),
      swiftPM: try ProbeRepository.swiftPM(replaying: "pass"), scratch: scratch,
      scratchSwiftPM: { _ in revertedSwiftPM })

    _ = await ChangedTestChecks.prove(
      environment, graph: graph, config: config, base: "origin/main",
      context: setup.repository.context())

    return try #require(scratch.requests.first)
  }

  @Test(
    "a changed test-support module keeps the change with the tests that call it — catches every contract test failing prove as compile-only because its helper was reverted"
  )
  func testSupportKeepsTheChange() async throws {
    let support = "app/XUnitProbe/Sources/ProbeTestSupport/Contract.swift"

    let request = try await scratchRequest(
      changed: ["app/\(Self.sourceFile)", support], config: ProveConfig())

    #expect(request.copiedPaths == ["app/\(Self.testFile)", support])
    #expect(request.revertedPaths == ["app/\(Self.sourceFile)"])
  }

  @Test(
    "a named production path is reverted wherever it sits: above the project, inside it, in a test target's resources or as a support module, but never a test's own Swift source, and an unnamed file above the project is left alone — catches a contract test passing at the base because the contract kept the change"
  )
  func namedProductionPathsAreReverted() async throws {
    let named = [
      "contracts/schema.json", "app/api/user.json",
      "app/XUnitProbe/Tests/ProbeTests/Contracts/user.json",
      "app/XUnitProbe/Sources/ProbeTestSupport/Contract.swift",
    ]

    let request = try await scratchRequest(
      changed: named + ["server/main.ts", "app/README.md"],
      config: ProveConfig(productionPaths: [
        "contracts/", "app/api", "app/XUnitProbe/Tests",
        "app/XUnitProbe/Sources/ProbeTestSupport",
      ]))

    #expect(request.revertedPaths == named)
    #expect(request.copiedPaths == ["app/\(Self.testFile)", "app/README.md"])
  }

  @Test(
    "a scratch worktree that cannot be made is BLOCKED — catches an environment failure reported as unproven code"
  )
  func scratchFailure() async throws {
    let setup = try Setup()
    defer { setup.remove() }
    let scratch = FakeScratchWorktrees(
      root: Setup.recordedRoot, failure: .fileSystem("disk full"))

    let judgement = try await prove(
      setup,
      setup.environment(main: try ProbeRepository.swiftPM(replaying: "pass"), scratch: scratch))

    #expect(judgement.verdict == .blocked)
  }

  @Test(
    "stress runs the changed tests N times and any failing run is RED — catches a flaky new test passing ready"
  )
  func stress() async throws {
    let setup = try Setup()
    defer { setup.remove() }
    let passing = try ProbeRepository.swiftPM(replaying: "pass")

    let green = await ChangedTestChecks.stress(
      setup.environment(main: passing), graph: try setup.graph(), base: "origin/main",
      iterations: 3, context: setup.repository.context())
    let red = await ChangedTestChecks.stress(
      setup.environment(main: try ProbeRepository.swiftPM(replaying: "reverted")),
      graph: try setup.graph(), base: "origin/main", iterations: 2,
      context: setup.repository.context())

    #expect(passing.testRequests.count == 3)
    #expect(passing.testRequests.allSatisfy { $0.parallel && $0.codeCoverage })
    #expect(green.verdict == .green)
    #expect(red.verdict == .red)
    #expect(red.findings.filter { $0.ruleID == StressRules.failedRuleID }.count == 2)
  }

  @Test(
    "reach runs each changed test alone with coverage and is GREEN when it executes production lines — catches reach judged from a combined run"
  )
  func reach() async throws {
    let setup = try Setup()
    defer { setup.remove() }
    let swiftPM = try ProbeRepository.swiftPM(
      replaying: "pass", coveragePaths: ["XUnitProbe": try setup.coverage("pass-codecov.json")])

    let judgement = await ChangedTestChecks.reach(
      setup.environment(main: swiftPM), graph: try setup.graph(), base: "origin/main",
      context: setup.repository.context())

    #expect(
      swiftPM.testRequests.map(\.filters) == [
        [#"^ProbeTests\.PassXCTests/testDoubles$"#], [#"^ProbeTests\.PassSwiftTests/doubles\(\)"#],
      ])
    #expect(judgement.verdict == .green)
  }

  @Test(
    "reach is RED when a test run alone executes no line of its module — catches a test that exercises nothing"
  )
  func reachNothing() async throws {
    let setup = try Setup()
    defer { setup.remove() }
    let swiftPM = try ProbeRepository.swiftPM(
      replaying: "pass", coveragePaths: ["XUnitProbe": try setup.coverage("zero-codecov.json")])

    let judgement = await ChangedTestChecks.reach(
      setup.environment(main: swiftPM), graph: try setup.graph(), base: "origin/main",
      context: setup.repository.context())

    #expect(judgement.verdict == .red)
    #expect(
      judgement.findings.filter { $0.ruleID == ReachRules.noProductionLinesRuleID }.count == 2)
  }
}
