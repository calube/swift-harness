/// Whether `prove` and `mutate` build in scratch trees that outlive the run, from ``variable``.
/// SwiftPM rebuilds everything at a new path, so a throwaway tree compiles every dependency from
/// nothing. Off unless the caller asks: each kept tree holds a whole build on disk, which only
/// pays off in a checkout that is used again.
public enum KeptTrees {
  public static let variable = "SWIFTGATE_KEEP_TREES"

  /// Only `1` turns it on. Any other value leaves throwaway trees, which are slower, never wrong.
  public static func isOn(environment: [String: String]) -> Bool { environment[variable] == "1" }
}
