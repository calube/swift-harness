import Foundation
import SwiftGateAdapters
import SwiftGateDomain

/// A backstop around every gate run: a hook denies an agent from hand-editing a committed
/// `Package.resolved` (`guard.package-resolved`), so a gate run that rewrites one itself — a
/// SwiftPM or xcodebuild resolve falling back off the committed pins — must never pass quietly.
/// This reads every `Package.resolved` before the run and compares its pins after. A rewrite that
/// moves no pin passes: a package's file resolved as part of an app holds the app's own pins too,
/// and a resolve of the package alone takes them out again. The per-invocation
/// `--only-use-versions-from-resolved-file` / `-onlyUsePackageVersionsFromResolvedFile` flags are
/// the primary defense, so a finding here means they missed a path.
enum ResolvedFileGuard {
  static let rewrittenRuleID = "swiftgate.resolved-file-rewritten"

  /// The content of each `Package.resolved` under `root` in the working tree
  /// (`RepositoryFiles.list` already skips hidden directories, so never `.build/checkouts/*`'s
  /// own copies). A file that can't be read is left out: before the run that trades a rare missed
  /// backstop for never blocking a run the flags alone already protect, after it the file counts as
  /// deleted.
  static func snapshot(root: URL) -> [String: Data] {
    let paths = RepositoryFiles.list(root: root, under: "") { $0.hasSuffix("Package.resolved") }
    return Dictionary(
      paths.compactMap { path in
        (try? Data(contentsOf: root.appending(path: path))).map { (path, $0) }
      }, uniquingKeysWith: { first, _ in first })
  }

  /// A major finding naming every `Package.resolved` in which this run added or moved a pin, or
  /// that it deleted or left unreadable; `nil` when there is none.
  static func finding(before: [String: Data], after: [String: Data])
    throws(ReportContractViolation) -> Finding?
  {
    let changed = before.filter { path, content in
      guard let now = after[path] else { return true }
      return now != content && ResolvedPins.moved(from: content, to: now)
    }.keys.sorted()
    guard !changed.isEmpty else { return nil }
    return try Finding(
      ruleID: rewrittenRuleID, severity: .major, file: changed[0], line: nil,
      message:
        "this run rewrote \(changed.joined(separator: ", ")): a gate may only build and test "
        + "against the committed pins, never edit them itself (the same edit is denied by hand, "
        + "rule guard.package-resolved)",
      failureScenario: "Package.resolved commits a revision missing from the remote")
  }
}
