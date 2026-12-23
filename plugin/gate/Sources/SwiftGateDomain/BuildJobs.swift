/// The most compile jobs this process's builds may run at once, from ``variable``. SwiftPM and
/// Xcode both start one job per core by default, so on a machine several runs share, each run
/// loads every core unless its caller gives it a share.
public struct BuildJobs: Sendable, Equatable {
  /// The variable a caller sets to the count. `bin/swiftgate` reads it too, for its own build.
  public static let variable = "SWIFTGATE_BUILD_JOBS"

  /// A value that isn't a count.
  public struct Invalid: Error, Sendable, Equatable, CustomStringConvertible {
    public let value: String

    public init(value: String) { self.value = value }

    public var description: String {
      "\(BuildJobs.variable) must be a whole number of jobs from 1 to 999, not \"\(value)\""
    }
  }

  /// At least 1.
  public let count: Int

  public init(count: Int) { self.count = max(1, count) }

  /// `nil` when the variable is unset or empty: the build tools choose.
  public static func read(environment: [String: String]) throws(Invalid) -> BuildJobs? {
    guard let value = environment[variable], !value.isEmpty else { return nil }
    guard value.utf8.count <= 3, value.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
      !value.hasPrefix("0"), let count = Int(value)
    else { throw Invalid(value: value) }
    return BuildJobs(count: count)
  }

  /// What a `swiftgate` process does about the variable before it runs its command.
  public enum Entry: Sendable, Equatable {
    /// Run, with builds bounded to the jobs; `nil` leaves the build tools' defaults.
    case run(BuildJobs?)
    /// Run at 1 job and say why. A hook exiting nonzero would block every tool call over a
    /// setting the agent can't change, and an unbounded build is what the caller asked to avoid.
    case runNarrowed(BuildJobs, Invalid)
    /// Run nothing: the caller asked for a limit this process can't honour.
    case refuse(Invalid)
  }

  /// - Parameter arguments: the command line after the executable.
  public static func entry(arguments: [String], environment: [String: String]) -> Entry {
    do throws(Invalid) {
      return .run(try read(environment: environment))
    } catch {
      return arguments.first == "hook" ? .runNarrowed(BuildJobs(count: 1), error) : .refuse(error)
    }
  }

  /// For `swift build` and `swift test`.
  public var swiftPMArguments: [String] { ["--jobs", "\(count)"] }

  /// For `swift test --parallel`, which otherwise runs a test process per core once it has built.
  public var testWorkerArguments: [String] { ["--num-workers", "\(count)"] }

  /// For `xcodebuild`.
  public var xcodebuildArguments: [String] { ["-jobs", "\(count)"] }
}
