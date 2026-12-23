/// The file one heavy build or test run at a time holds on a machine several sessions share, from
/// ``variable``. ``BuildJobs`` narrows one run; nothing but a lock keeps separate runs from
/// loading the machine together.
///
/// The lock is an exclusive `flock(2)` on the file, so `lockf -k <file> <command>` takes the same
/// one from a shell.
public struct MachineLock: Sendable, Equatable {
  /// The variable a caller sets to the file. `bin/swiftgate` reads it too, for its own build. A
  /// caller that already holds the lock clears it, or its child waits for the caller.
  public static let variable = "SWIFTGATE_MACHINE_LOCK"

  /// A value that isn't an absolute path. A relative one would name a different file, so a
  /// different lock, in each working directory.
  public struct Invalid: Error, Sendable, Equatable, CustomStringConvertible {
    public let value: String

    public init(value: String) { self.value = value }

    public var description: String {
      "\(MachineLock.variable) must be the absolute path of a file, not \"\(value)\""
    }
  }

  public let path: String

  /// `nil` when `path` isn't absolute, or names a directory.
  public init?(path: String) {
    guard path.hasPrefix("/"), !path.hasSuffix("/") else { return nil }
    self.path = path
  }

  /// The lock this process's heavy work takes; `nil` when the variable is unset or empty.
  ///
  /// A hook takes none, whatever the variable holds: it runs under Claude Code's timeout, so one
  /// waiting its turn would be killed and its check lost.
  ///
  /// - Parameter arguments: the command line after the executable.
  public static func read(arguments: [String], environment: [String: String])
    throws(Invalid) -> MachineLock?
  {
    guard arguments.first != "hook", let value = environment[variable], !value.isEmpty else {
      return nil
    }
    guard let lock = MachineLock(path: value) else { throw Invalid(value: value) }
    return lock
  }

  /// Whether a command compiles or tests, which is what loads the machine. A command that only
  /// asks a build tool a question isn't heavy, so it never waits.
  public static func covers(executable: String, arguments: [String]) -> Bool {
    let name = executable.split(separator: "/").last.map(String.init) ?? ""
    switch name {
    case "xcrun":
      guard let tool = arguments.first, tool != "xcrun" else { return false }
      return covers(executable: tool, arguments: Array(arguments.dropFirst()))
    case "swift":
      guard let subcommand = arguments.first, ["build", "test"].contains(subcommand) else {
        return false
      }
      return !arguments.contains { ["--show-bin-path", "--show-codecov-path"].contains($0) }
    case "xcodebuild":
      let actions: Set<String> = [
        "build", "build-for-testing", "test", "test-without-building", "analyze", "archive",
      ]
      return arguments.contains(where: actions.contains)
    default:
      return false
    }
  }
}
