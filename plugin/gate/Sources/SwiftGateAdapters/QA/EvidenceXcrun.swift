import Foundation

/// Why 1 kind of evidence wasn't saved.
struct EvidenceUnsaved: Error {
  let reason: String
}

/// The `xcrun` calls that read evidence off a simulator.
struct EvidenceXcrun: Sendable {
  let runner: any ProcessRunner

  /// The absolute path of the app's data container on the Mac.
  func dataContainer(udid: String, bundleID: String) async -> Result<String, EvidenceUnsaved> {
    switch await run(["simctl", "get_app_container", udid, bundleID, "data"]) {
    case .success(let output):
      let path = output.stdout.text.trimmingCharacters(in: .whitespacesAndNewlines)
      return path.isEmpty
        ? .failure(EvidenceUnsaved(reason: "get_app_container printed no path")) : .success(path)
    case .failure(let why):
      return .failure(EvidenceUnsaved(reason: "get_app_container: \(why.reason)"))
    }
  }

  func run(_ arguments: [String]) async -> Result<ProcessOutput, EvidenceUnsaved> {
    let output: ProcessOutput
    do {
      output = try await runner.run(
        ProcessInvocation(executable: "xcrun", arguments: arguments, timeout: .seconds(120)))
    } catch {
      return .failure(EvidenceUnsaved(reason: "\(error)"))
    }
    guard output.status.isSuccess else {
      let stderr = output.stderr.text.split(whereSeparator: \.isNewline).prefix(2)
      return .failure(
        EvidenceUnsaved(reason: "\(output.status): \(stderr.joined(separator: " "))"))
    }
    return .success(output)
  }
}

enum EvidenceCopy {
  /// Copies a file or a folder, replacing what is there.
  static func replace(_ source: URL, to destination: URL) throws {
    let files = FileManager.default
    if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }
    try files.copyItem(at: source, to: destination)
  }
}
