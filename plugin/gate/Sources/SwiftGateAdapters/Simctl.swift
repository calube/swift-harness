import Foundation
import SwiftGateDomain

public enum SimctlError: Error, Sendable, Equatable {
  case runner(ProcessRunnerError)
  /// `simctl` exited nonzero; `stderr` is its first two lines, which name the failure.
  case failed(command: String, status: ExitStatus, stderr: String)
  case unreadableOutput(command: String, detail: String)
  /// `simctl` ran past its deadline, which on a loaded machine is too short, not a hang.
  case timedOut(command: String, deadline: Duration)

  /// Simulator trouble is the machine's, never evidence about the code.
  public var verdict: Verdict { .blocked }

  public var message: String {
    switch self {
    case .runner(let error): "simctl could not run: \(error)"
    case .failed(let command, let status, let stderr):
      "simctl \(command) failed (\(status)): \(stderr)"
    case .unreadableOutput(let command, let detail):
      "simctl \(command) printed unexpected output: \(detail)"
    case .timedOut(let command, let deadline):
      "simctl \(command) did not finish within \(deadline.components.seconds) s; on a loaded "
        + "machine raise \(SimulatorConfig.simctlTimeoutKey) in .swiftgate.toml"
    }
  }
}

/// The `xcrun simctl` operations a simulator-tier run needs.
public protocol Simctl: Sendable {
  func devices() async throws(SimctlError) -> [SimulatorDevice]
  /// Returns the clone's UDID.
  func clone(_ udid: String, name: String) async throws(SimctlError) -> String
  /// Makes a fresh, shut-down device and returns its UDID.
  func create(name: String, deviceType: String, runtime: String) async throws(SimctlError)
    -> String
  /// Boots a device that is off and waits until it has finished booting. iOS then shows no "Ready
  /// for Apple Intelligence" banner, which would cover the top of the screen soon after a new
  /// device's first boot and take a test's taps.
  func boot(_ udid: String) async throws(SimctlError)
  func shutdown(_ udid: String) async throws(SimctlError)
  func delete(_ udid: String) async throws(SimctlError)
  func install(_ udid: String, appPath: String) async throws(SimctlError)
  /// Stops the app and removes it with its data; an app that isn't installed is no error.
  func uninstall(_ udid: String, bundleID: String) async throws(SimctlError)
  /// Removes every keychain item on the device, which uninstalling an app leaves.
  func resetKeychain(_ udid: String) async throws(SimctlError)
  /// Returns the launched process's PID.
  func launch(_ udid: String, bundleID: String, arguments: [String]) async throws(SimctlError)
    -> Int32
}

public struct LiveSimctl: Simctl {
  public struct Timeouts: Sendable {
    public var quick: Duration
    /// A cold boot of a fresh clone takes tens of seconds on a loaded machine.
    public var boot: Duration

    public init(quick: Duration = .seconds(60), boot: Duration = .seconds(300)) {
      self.quick = quick
      self.boot = boot
    }
  }

  private let runner: any ProcessRunner
  private let timeouts: Timeouts
  private let now: @Sendable () -> Date

  /// - Parameter now: the time ``boot(_:)`` gives iOS for when it last showed its Apple
  ///   Intelligence banner.
  public init(
    runner: any ProcessRunner, timeouts: Timeouts = Timeouts(),
    now: @escaping @Sendable () -> Date = {
      Date()  // swiftgate:allow det.date-init — the live clock, which tests replace
    }
  ) {
    self.runner = runner
    self.timeouts = timeouts
    self.now = now
  }

  public func devices() async throws(SimctlError) -> [SimulatorDevice] {
    let output = try await simctl(["list", "devices", "--json"], timeout: timeouts.quick)
    return try Self.parseDevices(output.stdout.bytes)
  }

  public func clone(_ udid: String, name: String) async throws(SimctlError) -> String {
    let output = try await simctl(["clone", udid, name], timeout: timeouts.quick)
    let clone = output.stdout.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard UUID(uuidString: clone) != nil else {
      throw .unreadableOutput(command: "clone", detail: "expected a UDID, got \"\(clone)\"")
    }
    return clone
  }

  public func create(name: String, deviceType: String, runtime: String)
    async throws(SimctlError) -> String
  {
    let output = try await simctl(["create", name, deviceType, runtime], timeout: timeouts.quick)
    let created = output.stdout.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard UUID(uuidString: created) != nil else {
      throw .unreadableOutput(command: "create", detail: "expected a UDID, got \"\(created)\"")
    }
    return created
  }

  public func boot(_ udid: String) async throws(SimctlError) {
    // iOS may post the banner before `bootstatus` returns, so the date is set before that wait.
    _ = try await simctl(["boot", udid], timeout: timeouts.boot)
    let shown = now().formatted(
      .iso8601.year().month().day().dateTimeSeparator(.space)
        .time(includingFractionalSeconds: false))
    _ = try await simctl(
      [
        "spawn", udid, "defaults", "write", "com.apple.generativeexperiences.corefollowup",
        "DateOfLastAppleIntelligenceReadinessCFU", "-date", "\(shown) +0000",
      ], timeout: timeouts.boot)
    _ = try await simctl(["bootstatus", udid, "-b"], timeout: timeouts.boot)
  }

  public func shutdown(_ udid: String) async throws(SimctlError) {
    _ = try await simctl(["shutdown", udid], timeout: timeouts.quick)
  }

  public func delete(_ udid: String) async throws(SimctlError) {
    _ = try await simctl(["delete", udid], timeout: timeouts.quick)
  }

  public func install(_ udid: String, appPath: String) async throws(SimctlError) {
    _ = try await simctl(["install", udid, appPath], timeout: timeouts.boot)
  }

  public func uninstall(_ udid: String, bundleID: String) async throws(SimctlError) {
    _ = try await simctl(["uninstall", udid, bundleID], timeout: timeouts.quick)
  }

  public func resetKeychain(_ udid: String) async throws(SimctlError) {
    _ = try await simctl(["keychain", udid, "reset"], timeout: timeouts.quick)
  }

  public func launch(_ udid: String, bundleID: String, arguments: [String])
    async throws(SimctlError) -> Int32
  {
    let output = try await simctl(
      ["launch", udid, bundleID] + arguments, timeout: timeouts.quick)
    // `<bundle id>: <pid>`
    let text = output.stdout.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard
      let pid = text.split(separator: ":").last.flatMap({
        Int32($0.trimmingCharacters(in: .whitespaces))
      })
    else {
      throw .unreadableOutput(
        command: "launch", detail: "expected \"<bundle id>: <pid>\", got \"\(text)\"")
    }
    return pid
  }

  private func simctl(_ arguments: [String], timeout: Duration) async throws(SimctlError)
    -> ProcessOutput
  {
    let output: ProcessOutput
    do {
      output = try await runner.run(
        ProcessInvocation(
          executable: "/usr/bin/xcrun", arguments: ["simctl"] + arguments, timeout: timeout))
    } catch .timedOut {
      throw .timedOut(command: arguments.first ?? "", deadline: timeout)
    } catch {
      throw .runner(error)
    }
    guard output.status.isSuccess else {
      let summary = output.stderr.text.split(whereSeparator: \.isNewline).prefix(2)
        .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
      throw .failed(command: arguments.first ?? "", status: output.status, stderr: summary)
    }
    return output
  }

  static func parseDevices(_ data: Data) throws(SimctlError) -> [SimulatorDevice] {
    struct List: Decodable { let devices: [String: [Device]] }
    struct Device: Decodable {
      let udid: String
      let name: String
      let state: String
      let isAvailable: Bool?
      let deviceTypeIdentifier: String?
    }
    let list: List
    do {
      list = try JSONDecoder().decode(List.self, from: data)
    } catch {
      throw .unreadableOutput(command: "list", detail: "\(error)")
    }
    return list.devices.sorted { $0.key < $1.key }.flatMap { runtime, devices in
      devices.map {
        SimulatorDevice(
          udid: $0.udid, name: $0.name, runtimeIdentifier: runtime, state: $0.state,
          isAvailable: $0.isAvailable ?? false, deviceTypeIdentifier: $0.deviceTypeIdentifier)
      }
    }
  }
}
