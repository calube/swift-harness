import Foundation
import SwiftGateAdapters
import SwiftGateDomain
import SwiftGateTestSupport
import Testing

@Suite("HostTestRunner")
struct HostTestRunnerTests {
  private static let package = "gate/Fixtures/swifttest/XUnitProbe"
  private static let selection = HostTestSelection(
    packagePath: package,
    targets: [
      TestTargetReference(name: "ProbeTests", path: "\(package)/Tests/ProbeTests"),
      TestTargetReference(name: "EmptyTests", path: "\(package)/Tests/EmptyTests"),
    ])

  private func scratch() throws -> URL {
    let url = TestTemporaryDirectory.root
      .appending(path: "swiftgate-t1-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// Answers `swift test` by copying a recorded scenario's reports to the requested paths.
  private func replaying(_ scenario: String) -> FakeSwiftPM {
    FakeSwiftPM(serving: []) { request throws(SwiftPMError) in
      let st = LiveSwiftPM.swiftTestingReportPath(for: request.xunitOutputPath)
      for (name, destination) in [
        ("\(scenario).xml", request.xunitOutputPath), ("\(scenario)-swift-testing.xml", st),
      ] {
        if let data = try? Fixture.data("SwiftTest/\(name)") {
          try? data.write(to: URL(filePath: destination))
        }
      }
      let stdout = (try? Fixture.text("SwiftTest/\(scenario).stdout")) ?? ""
      return SwiftTestRun(
        output: ProcessOutput(status: .exited(1), stdout: stdout),
        xctestReportPath: request.xunitOutputPath, swiftTestingReportPath: st)
    }
  }

  @Test(
    "runs the package filtered to exactly its selected targets with coverage — catches T1 running unselected or T2 targets"
  )
  func request() async throws {
    let output = try scratch()
    defer { try? FileManager.default.removeItem(at: output) }
    let swiftPM = replaying("fail")

    _ = await HostTestRunner(swiftPM: swiftPM, root: Fixture.checkoutRoot)
      .run([Self.selection], outputDirectory: output, readCoverage: false)

    let request = try #require(swiftPM.testRequests.first)
    #expect(request.packageDirectory == Self.package)
    #expect(request.filters == [#"^(ProbeTests|EmptyTests)\."#])
    #expect(request.parallel && request.codeCoverage)
    #expect(request.xunitOutputPath.hasPrefix(output.path))
  }

  @Test(
    "gathers both reports and the targets' sources so issues resolve to paths — catches a Swift Testing failure reported without its file"
  )
  func evidence() async throws {
    let output = try scratch()
    defer { try? FileManager.default.removeItem(at: output) }

    let results = await HostTestRunner(swiftPM: replaying("fail"), root: Fixture.checkoutRoot)
      .run([Self.selection], outputDirectory: output, readCoverage: false)

    guard case .ran(let evidence, _) = try #require(results.first) else {
      Issue.record("expected a run, got \(results)")
      return
    }
    #expect(evidence.xctestReport != nil && evidence.swiftTestingReport != nil)
    #expect(evidence.testSourceFiles.contains("\(Self.package)/Tests/ProbeTests/FailTests.swift"))
    let outcome = HostTestEvidenceRules.evaluate(evidence)
    #expect(outcome.findings.contains { $0.file.hasSuffix("FailTests.swift") && $0.line == 13 })
    #expect(
      FileManager.default.fileExists(
        atPath: output.appending(path: "gate_Fixtures_swifttest_XUnitProbe.log").path))
  }

  @Test(
    "a report left by an earlier run is removed first — catches a stale green report standing in for a run that wrote none"
  )
  func staleReportsRemoved() async throws {
    let output = try scratch()
    defer { try? FileManager.default.removeItem(at: output) }
    let stale = output.appending(path: "gate_Fixtures_swifttest_XUnitProbe.xml")
    try Fixture.data("SwiftTest/pass.xml").write(to: stale)

    let results = await HostTestRunner(
      swiftPM: replaying("build-error"), root: Fixture.checkoutRoot
    )
    .run([Self.selection], outputDirectory: output, readCoverage: false)

    guard case .ran(let evidence, _) = try #require(results.first) else {
      Issue.record("expected a run, got \(results)")
      return
    }
    #expect(evidence.xctestReport == nil)
  }

  @Test(
    "under a build limit packages run one at a time, and without one 2 overlap — catches 2 packages each building with the whole limit"
  )
  func packagesWithinBuildJobs() async throws {
    let output = try scratch()
    defer { try? FileManager.default.removeItem(at: output) }
    let selections = ["A", "B", "C"].map { HostTestSelection(packagePath: $0, targets: []) }
    let executor = DedicatedThreadExecutor()
    defer { executor.stop() }

    for (limit, expected) in [(BuildJobs(count: 6), 1), (nil, 2)] as [(BuildJobs?, Int)] {
      let swiftPM = OverlapCountingSwiftPM(releaseAt: expected, executor: executor)
      let runner = HostTestRunner(
        swiftPM: swiftPM, root: Fixture.checkoutRoot, buildJobs: limit)
      // On one thread that runs work in order, a call that yields lets every package already
      // started reach its own call first, so an overlap can't be missed by timing.
      let results = await withTaskExecutorPreference(executor) {
        await runner.run(selections, outputDirectory: output, readCoverage: false)
      }

      #expect(results.count == 3)
      #expect(await swiftPM.gate.most == expected)
    }
  }

  @Test(
    "swift test failing to launch is a failed package, not evidence — catches a timeout judged as zero tests"
  )
  func launchFailure() async throws {
    let output = try scratch()
    defer { try? FileManager.default.removeItem(at: output) }
    let swiftPM = FakeSwiftPM(serving: []) { _ throws(SwiftPMError) in
      throw .process(.launchFailed(executable: "swift", reason: "gone"))
    }

    let results = await HostTestRunner(swiftPM: swiftPM, root: Fixture.checkoutRoot)
      .run([Self.selection], outputDirectory: output, readCoverage: true)

    #expect(
      results == [
        .failed(
          packagePath: Self.package, .process(.launchFailed(executable: "swift", reason: "gone")))
      ])
  }

  @Test(
    "a real run of the probe's failing and crashing tests is RED at the failing line and the crash — catches evidence rules drifting from real swift test output"
  )
  func live() async throws {
    let output = try scratch()
    defer { try? FileManager.default.removeItem(at: output) }
    let swiftPM = LiveSwiftPM(
      runner: LiveProcessRunner(),
      repositoryRoot: Fixture.checkoutRoot.resolvingSymlinksInPath().path)
    let selection = HostTestSelection(
      packagePath: Self.package, targets: [Self.selection.targets[0]])

    let results = await HostTestRunner(swiftPM: swiftPM, root: Fixture.checkoutRoot)
      .run([selection], outputDirectory: output, readCoverage: true)

    guard case .ran(let evidence, _) = try #require(results.first) else {
      Issue.record("expected a run, got \(results)")
      return
    }
    let outcome = HostTestEvidenceRules.evaluate(evidence)
    #expect(outcome.verdict == .red)
    let located = Set(outcome.findings.map { "\($0.ruleID) \($0.file):\($0.line ?? 0)" })
    #expect(located.contains("t1.test-failed \(Self.package)/Tests/ProbeTests/FailTests.swift:7"))
    #expect(outcome.findings.contains { $0.ruleID == "t1.crashed" })
  }
}

/// Holds each `test` call until `releaseAt` calls have overlapped once, and records the most that
/// ever did.
private struct OverlapCountingSwiftPM: SwiftPM {
  actor Gate {
    private let releaseAt: Int
    private let executor: DedicatedThreadExecutor
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var most = 0

    init(releaseAt: Int, executor: DedicatedThreadExecutor) {
      self.releaseAt = releaseAt
      self.executor = executor
    }

    func enter() async {
      running += 1
      most = max(most, running)
      guard most < releaseAt else {
        for call in waiting { call.resume() }
        waiting = []
        // Drain the executor's already queued calls before leaving the gate.
        await withCheckedContinuation { continuation in
          executor.run { continuation.resume() }
        }
        return
      }
      await withCheckedContinuation { waiting.append($0) }
    }

    func leave() { running -= 1 }
  }

  let gate: Gate

  init(releaseAt: Int, executor: DedicatedThreadExecutor) {
    gate = Gate(releaseAt: releaseAt, executor: executor)
  }

  func test(_ request: SwiftTestRequest) async throws(SwiftPMError) -> SwiftTestRun {
    await gate.enter()
    await gate.leave()
    return SwiftTestRun(
      output: ProcessOutput(status: .exited(0)), xctestReportPath: request.xunitOutputPath,
      swiftTestingReportPath: LiveSwiftPM.swiftTestingReportPath(for: request.xunitOutputPath))
  }

  func describe(packageDirectory: String) async throws(SwiftPMError) -> PackageManifest {
    throw .unparseableOutput(command: "describe", detail: "not scripted")
  }

  func settings(packageDirectory: String) async throws(SwiftPMError) -> PackageSettings {
    throw .unparseableOutput(command: "dump-package", detail: "not scripted")
  }

  func codeCoveragePath(packageDirectory: String) async throws(SwiftPMError) -> String {
    throw .unparseableOutput(command: "codecov", detail: "not scripted")
  }
}
