/// The file one heavy build or test run at a time holds on a machine several sessions share, from
/// ``variable``. ``BuildJobs`` narrows one run; nothing but a lock keeps separate runs from
/// loading the machine together.
///
/// The lock is a `flock(2)` on the file, so `lockf -k <file> <command>` takes the same one from a
/// shell. It is exclusive unless ``buildsVariable`` lets builds share it.
public struct MachineLock: Sendable, Equatable {
  /// The variable a caller sets to the file. `bin/swiftgate` reads it too, for its own build. A
  /// caller that already holds the lock clears it, or its child waits for the caller.
  public static let variable = "SWIFTGATE_MACHINE_LOCK"

  /// `shared` lets builds of separate runs go side by side, while a simulator test run still has
  /// the machine to itself. For a machine whose number of runs is capped some other way.
  public static let buildsVariable = "SWIFTGATE_MACHINE_LOCK_BUILDS"

  /// How a command holds the lock.
  public enum Hold: Sendable, Equatable {
    /// Beside other shared holds, never beside an exclusive one.
    case shared
    case exclusive
  }

  /// A value one of the variables can't take.
  public enum Invalid: Error, Sendable, Equatable, CustomStringConvertible {
    /// Not an absolute path. A relative one would name a different file, so a different lock, in
    /// each working directory.
    case path(String)
    /// Not `shared`.
    case builds(String)

    public var description: String {
      switch self {
      case .path(let value):
        "\(MachineLock.variable) must be the absolute path of a file, not \"\(value)\""
      case .builds(let value):
        "\(MachineLock.buildsVariable) must be \"shared\" or empty, not \"\(value)\""
      }
    }
  }

  public let path: String
  /// How a build holds the lock.
  public let builds: Hold

  /// `nil` when `path` isn't absolute, or names a directory.
  public init?(path: String, builds: Hold = .exclusive) {
    guard path.hasPrefix("/"), !path.hasSuffix("/") else { return nil }
    self.path = path
    self.builds = builds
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
    let builds: Hold
    switch environment[buildsVariable] ?? "" {
    case "": builds = .exclusive
    case "shared": builds = .shared
    case let other: throw .builds(other)
    }
    guard let lock = MachineLock(path: value, builds: builds) else { throw .path(value) }
    return lock
  }

  /// How a command holds this lock; `nil` when it isn't heavy.
  ///
  /// Only a simulator test run is timed by its own waits for the app, so only that one needs the
  /// machine to itself. `swift test` compiles too, and counts as a build.
  public func hold(executable: String, arguments: [String]) -> Hold? {
    guard Self.covers(executable: executable, arguments: arguments) else { return nil }
    let command = Self.command(executable: executable, arguments: arguments)
    let testsOnSimulator =
      command.name == "xcodebuild"
      && command.arguments.contains { ["test", "test-without-building"].contains($0) }
    return testsOnSimulator ? .exclusive : builds
  }

  /// Whether a command compiles or tests, which is what loads the machine. A command that only
  /// asks a build tool a question isn't heavy, so it never waits.
  public static func covers(executable: String, arguments: [String]) -> Bool {
    let (name, arguments) = command(executable: executable, arguments: arguments)
    switch name {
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

  /// The tool a command runs, by name, looking through one `xcrun`.
  private static func command(
    executable: String, arguments: [String]
  ) -> (name: String, arguments: [String]) {
    let name = executable.split(separator: "/").last.map(String.init) ?? ""
    guard name == "xcrun", let tool = arguments.first else { return (name, arguments) }
    let toolName = tool.split(separator: "/").last.map(String.init) ?? ""
    return (toolName, Array(arguments.dropFirst()))
  }
}
