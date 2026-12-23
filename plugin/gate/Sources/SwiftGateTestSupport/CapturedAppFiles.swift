import Foundation
import SwiftGateAdapters

/// An app's data container where the captured `simctl get_app_container` names it, with the folder
/// `[qa] app_files` points at empty until a test writes to it.
public struct CapturedAppFiles: Sendable {
  public static let folder = "Library/Application Support/Diagnostics"

  public let runner: FakeProcessRunner
  /// The app's data container.
  public let container: URL

  public var collector: AppFilesCollector {
    AppFilesCollector(folder: Self.folder, runner: runner)
  }

  /// - Parameter home: stands in for the captured path's `/HOME`.
  public init(home: URL) throws {
    let printed = try Fixture.text("AgentDevice/record/app-container.stdout")
      .replacingOccurrences(of: "/HOME", with: home.path)
    container = URL(
      filePath: printed.trimmingCharacters(in: .whitespacesAndNewlines),
      directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
    runner = FakeProcessRunner { invocation in
      Array(invocation.arguments.prefix(2)) == ["simctl", "get_app_container"]
        ? ProcessOutput(status: .exited(0), stdout: printed)
        : ProcessOutput(status: .exited(2), stderr: "unscripted: \(invocation.arguments)\n")
    }
  }

  /// Writes `text` to `path` inside the folder.
  public func write(_ path: String, _ text: String) throws {
    let file = container.appending(path: "\(Self.folder)/\(path)")
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: file)
  }
}
