import Foundation
import SwiftGateDomain

/// Copies the folder an app writes its own evidence to (logs, action and network traces), named by
/// `[qa] app_files` relative to the app's data container, out of the simulator and into a run.
public struct AppFilesCollector: Sendable {
  /// The folder's name in a flow row's evidence.
  public static let directory = "app-files"

  private let folder: Result<String, EvidenceUnsaved>
  private let runner: any ProcessRunner

  /// - Parameter folder: relative to the app's data container.
  public init(folder: String, runner: any ProcessRunner) {
    self.init(folder: .success(folder), runner: runner)
  }

  private init(folder: Result<String, EvidenceUnsaved>, runner: any ProcessRunner) {
    self.folder = folder
    self.runner = runner
  }

  /// The collector `worktree`'s `.swiftgate.toml` asks for; `nil` when it sets no `[qa] app_files`
  /// or the clone is brownfield, whose config has no such key. A config that doesn't load gives a
  /// collector whose every copy fails saying so, since the key may be set in it.
  public static func configured(worktree: URL, runner: any ProcessRunner) -> AppFilesCollector? {
    do {
      guard case .owned(let config)? = try ConfigLoader().loadProfile(repositoryRoot: worktree),
        let folder = config.qa.appFiles
      else { return nil }
      return AppFilesCollector(folder: folder, runner: runner)
    } catch {
      return AppFilesCollector(
        folder: .failure(EvidenceUnsaved(reason: "the config doesn't load: \(error)")),
        runner: runner)
    }
  }

  /// Copies the folder as it is now to `destination`, replacing what is there. Returns why it
  /// couldn't, leaving nothing at `destination`; `nil` once it is copied.
  public func copy(udid: String, bundleID: String, to destination: URL) async -> String? {
    let name: String
    switch folder {
    case .success(let configured): name = configured
    case .failure(let why): return why.reason
    }
    let container: String
    switch await EvidenceXcrun(runner: runner).dataContainer(udid: udid, bundleID: bundleID) {
    case .success(let path): container = path
    case .failure(let why): return why.reason
    }
    let source = URL(filePath: container, directoryHint: .isDirectory)
      .appending(path: name, directoryHint: .isDirectory)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
      return "the app's data container has no \(name), so the app wrote no files there"
    }
    guard isDirectory.boolValue else { return "\(name) in the app's data container is a file" }
    do {
      try EvidenceCopy.replace(source, to: destination)
      return nil
    } catch {
      try? FileManager.default.removeItem(at: destination)
      return "copying \(name): \(error)"
    }
  }
}
