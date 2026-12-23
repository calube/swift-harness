import Foundation
import SwiftGateDomain

/// Copies the folder an app writes its own evidence to (logs, action and network traces), named by
/// `[qa] app_files` relative to the app's data container, out of the simulator and into a run.
public struct AppFilesCollector: Sendable {
  /// The folder's name in a flow row's evidence.
  public static let directory = ""

  /// - Parameter folder: relative to the app's data container.
  public init(folder: String, runner: any ProcessRunner) {}

  /// The collector `worktree`'s `.swiftgate.toml` asks for.
  public static func configured(worktree: URL, runner: any ProcessRunner) -> AppFilesCollector? {
    nil
  }

  /// Copies the folder as it is now to `destination`. Returns why it couldn't.
  public func copy(udid: String, bundleID: String, to destination: URL) async -> String? { nil }
}
