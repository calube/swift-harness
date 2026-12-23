import Foundation

/// Deletes a clone whose owner ends without doing so, however it ends. Not wired in yet.
public final class CloneWatch: Sendable {
  /// Starts a watch over the clone with this UDID; `nil` when none could be started, which leaves
  /// the clone to the next sweep.
  public typealias Start = @Sendable (_ udid: String) -> CloneWatch?

  /// - Parameter xcrun: runs `simctl`.
  public static func start(udid: String, xcrun: String = "/usr/bin/xcrun") -> CloneWatch? {
    CloneWatch()
  }

  /// Ends the watch without touching the clone, which its owner has deleted.
  public func release() {}
}
