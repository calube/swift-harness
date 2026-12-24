import Foundation
import SwiftGateDomain

public enum XcodebuildError: Error, Sendable, Equatable {
  case runner(ProcessRunnerError)

  /// `xcodebuild` not running is the machine's problem, never evidence about the code.
  public var verdict: Verdict { .blocked }

  public var message: String {
    switch self {
    case .runner(let error): "xcodebuild could not run: \(error)"
    }
  }
}

/// A finished `xcodebuild test`. The exit status is kept only as a cross-check: the verdict comes
/// from the result bundle (spec §7.2 rule 3).
public struct XcodebuildTestRun: Sendable, Equatable {
  public let status: ExitStatus

  public init(status: ExitStatus) {
    self.status = status
  }
}

public protocol Xcodebuild: Sendable {
  /// Runs the request and writes its combined output to `logPath`.
  func test(_ request: XcodebuildTestRequest, logPath: String) async throws(XcodebuildError)
    -> XcodebuildTestRun
  /// Compiles what ``test(_:logPath:)`` will run, into the same DerivedData, and writes its combined
  /// output to `logPath`. The device doesn't need to be booted.
  func buildForTesting(_ request: XcodebuildTestRequest, logPath: String)
    async throws(XcodebuildError) -> ExitStatus
  /// Runs `xcodebuild build` and writes its combined output to `logPath`.
  func build(_ request: AppBuild.Request, logPath: String) async throws(XcodebuildError)
    -> ExitStatus
  /// `xcodebuild -version` output.
  func version() async throws(XcodebuildError) -> String
}

public struct LiveXcodebuild: Xcodebuild {
  private let runner: any ProcessRunner
  private let testTimeout: Duration
  private let buildJobs: BuildJobs?

  /// A cold package build plus a simulator test run takes minutes; a wedged one is killed well
  /// before a session gives up on it.
  ///
  /// - Parameter buildJobs: the most compile jobs a build runs; `nil` leaves Xcode's default of
  ///   one per core.
  public init(
    runner: any ProcessRunner, testTimeout: Duration = .seconds(45 * 60),
    buildJobs: BuildJobs? = BuildJobsScope.current
  ) {
    self.runner = runner
    self.testTimeout = testTimeout
    self.buildJobs = buildJobs
  }

  private func arguments(_ request: [String]) -> [String] {
    ["xcodebuild"] + request + (buildJobs?.xcodebuildArguments ?? [])
  }

  public func test(_ request: XcodebuildTestRequest, logPath: String)
    async throws(XcodebuildError) -> XcodebuildTestRun
  {
    XcodebuildTestRun(status: try await run(request, request.arguments, logPath: logPath))
  }

  public func buildForTesting(_ request: XcodebuildTestRequest, logPath: String)
    async throws(XcodebuildError) -> ExitStatus
  {
    try await run(request, request.buildArguments, logPath: logPath)
  }

  private func run(_ request: XcodebuildTestRequest, _ arguments: [String], logPath: String)
    async throws(XcodebuildError) -> ExitStatus
  {
    try await run(
      ProcessInvocation(
        executable: "/usr/bin/xcrun", arguments: self.arguments(arguments),
        environmentOverlay: request.environment.mapValues { Optional($0) },
        workingDirectory: request.workingDirectory, timeout: testTimeout), logPath: logPath)
  }

  public func build(_ request: AppBuild.Request, logPath: String)
    async throws(XcodebuildError) -> ExitStatus
  {
    try await run(
      ProcessInvocation(
        executable: "/usr/bin/xcrun", arguments: arguments(request.arguments),
        timeout: testTimeout), logPath: logPath)
  }

  private func run(_ invocation: ProcessInvocation, logPath: String)
    async throws(XcodebuildError) -> ExitStatus
  {
    let output: ProcessOutput
    do {
      output = try await runner.run(invocation)
    } catch {
      if case .timedOut(_, _, let stdout, let stderr) = error {
        writeLog(stdout: stdout, stderr: stderr, to: logPath)
      }
      throw .runner(error)
    }
    writeLog(stdout: output.stdout, stderr: output.stderr, to: logPath)
    return output.status
  }

  /// The log is a diagnostic; failing to write it must not change the verdict.
  private func writeLog(stdout: CapturedStream, stderr: CapturedStream, to logPath: String) {
    let log = stdout.text + "\n--- stderr ---\n" + stderr.text
    try? Data(log.utf8).write(to: URL(filePath: logPath))
  }

  public func version() async throws(XcodebuildError) -> String {
    do {
      let output = try await runner.run(
        ProcessInvocation(
          executable: "/usr/bin/xcrun", arguments: ["xcodebuild", "-version"],
          timeout: .seconds(60)))
      return output.status.isSuccess ? output.stdout.text : ""
    } catch {
      throw .runner(error)
    }
  }
}
