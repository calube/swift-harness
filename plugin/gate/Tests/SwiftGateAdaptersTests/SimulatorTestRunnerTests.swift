import Foundation
import SwiftGateDomain
import SwiftGateTestSupport
import Testing

@testable import SwiftGateAdapters

@Suite("simulator test runner — what runs while the clone is booted")
struct SimulatorTestRunnerTests {
  private static let jobs = [
    SimulatorJob.appJob(containerPath: "A.xcodeproj", scheme: "A"),
    SimulatorJob.appJob(containerPath: "B.xcodeproj", scheme: "B"),
  ]

  /// Every `simctl` and `xcodebuild` call of one run, in order, each as `tool verb scheme`.
  private func calls(buildExit: Int32 = 0, buildTimesOut: Bool = false) async throws -> (
    calls: [String], invocations: [ProcessInvocation], results: [SimulatorJobResult],
    buildLog: String?
  ) {
    let root = TestTemporaryDirectory.root.appending(
      path: "swiftgate-sim-runner-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let list = try Fixture.text("Simctl/list-devices.stdout")
    let clone = try Fixture.text("Simctl/clone.stdout")
    let runner = FakeProcessRunner { invocation throws(ProcessRunnerError) in
      switch invocation.arguments.dropFirst().first {
      case "list": ProcessOutput(status: .exited(0), stdout: list)
      case "clone": ProcessOutput(status: .exited(0), stdout: clone)
      case "build-for-testing" where buildTimesOut:
        throw .timedOut(
          executable: invocation.executable, after: .seconds(2700),
          stdout: CapturedStream(bytes: Data("Compiling Stuck.swift".utf8)),
          stderr: CapturedStream())
      case "build-for-testing": ProcessOutput(status: .exited(buildExit))
      default: ProcessOutput(status: .exited(0))
      }
    }
    let clones = SimulatorClones(
      simctl: LiveSimctl(runner: runner), lock: nil,
      config: SimulatorConfig(device: "iPhone 17", os: "26.2"), ownerPID: 1,
      isAlive: { _ in true }, makeToken: { "tok" })

    let results = await SimulatorTestRunner(
      devices: clones, xcodebuild: LiveXcodebuild(runner: runner, buildJobs: nil),
      reader: FakeXcresultReader(scenario: "pass"), root: root
    ).run(Self.jobs, tier: .t3, outputDirectory: root, recording: .never)

    let calls = runner.invocations.map { invocation in
      let arguments = invocation.arguments
      let scheme = arguments.firstIndex(of: "-scheme").map { " " + arguments[$0 + 1] } ?? ""
      return arguments.prefix(2).joined(separator: " ") + scheme
    }
    let log = try? String(
      contentsOf: root.appending(path: "t3/\(Self.jobs[0].name).build.log"), encoding: .utf8)
    return (calls, runner.invocations, results, log)
  }

  @Test(
    "every job is compiled before the clone boots and tested after — catches a booting simulator and a full build loading the machine together"
  )
  func buildsBeforeBoot() async throws {
    let run = try await calls()

    #expect(
      run.calls == [
        "simctl list", "simctl clone",
        "xcodebuild build-for-testing A", "xcodebuild build-for-testing B",
        "simctl boot", "simctl spawn", "simctl bootstatus",
        "xcodebuild test A", "xcodebuild test B", "simctl shutdown", "simctl delete",
      ])
  }

  @Test(
    "the early build differs from the test run only in its action and result bundle — catches a second full compile once the clone is on"
  )
  func buildsWhatTestRuns() async throws {
    let invocations = try await calls().invocations
    let build = try #require(invocations.first { $0.arguments.contains("build-for-testing") })
    let test = try #require(invocations.first { $0.arguments.contains("test") })

    var expected = test.arguments
    expected[1] = "build-for-testing"
    let bundle = try #require(expected.firstIndex(of: "-resultBundlePath"))
    expected.removeSubrange(bundle...(bundle + 1))
    #expect(build.arguments == expected)
    #expect(build.arguments.contains("id=F59E25E2-6DDE-4203-BEE9-A7A51BE97CA2"))
    #expect(build.environmentOverlay == test.environmentOverlay)
  }

  @Test(
    "a failed early build still runs the tests, whose bundle decides — catches a build error reported as a machine problem"
  )
  func failedBuild() async throws {
    let run = try await calls(buildExit: 65)

    #expect(
      run.calls.filter { $0.hasPrefix("xcodebuild ") } == [
        "xcodebuild build-for-testing A", "xcodebuild build-for-testing B",
        "xcodebuild test A", "xcodebuild test B",
      ])
    #expect(
      run.results.allSatisfy { if case .ran = $0 { true } else { false } } && run.results.count == 2
    )
  }

  @Test(
    "a build that hits its time limit deletes the clone without booting it — catches a stuck compiler holding the simulator slot for a second limit"
  )
  func timedOutBuild() async throws {
    let run = try await calls(buildTimesOut: true)

    #expect(
      run.calls == [
        "simctl list", "simctl clone", "xcodebuild build-for-testing A",
        "simctl shutdown", "simctl delete",
      ])
    #expect(run.results.map(\.job) == Self.jobs)
    #expect(
      run.results.allSatisfy {
        if case .notRun(_, let reason) = $0 {
          reason.hasPrefix("xcodebuild could not run") && reason.contains("timedOut")
        } else {
          false
        }
      })
    #expect(run.buildLog?.contains("Compiling Stuck.swift") == true)
  }
}
