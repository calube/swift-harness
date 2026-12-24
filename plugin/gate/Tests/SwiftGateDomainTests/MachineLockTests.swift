import SwiftGateDomain
import Testing

@Suite("machine lock")
struct MachineLockTests {
  @Test(
    "an absolute path in the variable is the lock, and an unset or empty one is none — catches a caller's lock ignored"
  )
  func reads() throws {
    let path = "/Users/Shared/heavy.lock"
    #expect(
      try MachineLock.read(
        arguments: ["check", "--tier", "push"], environment: [MachineLock.variable: path])?.path
        == path)
    #expect(try MachineLock.read(arguments: ["check"], environment: [:]) == nil)
    #expect(
      try MachineLock.read(arguments: ["check"], environment: [MachineLock.variable: ""]) == nil)
  }

  @Test(
    "a value that isn't an absolute file path is refused by name — catches each directory locking a file of its own",
    arguments: ["heavy.lock", "./heavy.lock", "~/heavy.lock", " /tmp/a", "/tmp/", "/"])
  func invalid(value: String) {
    let error = #expect(throws: MachineLock.Invalid.self) {
      try MachineLock.read(arguments: ["check"], environment: [MachineLock.variable: value])
    }
    #expect(error?.description.contains(MachineLock.variable) == true)
    #expect(error?.description.contains("\"\(value)\"") == true)
  }

  @Test(
    "builds share the lock only when asked — catches every session on a machine building at once by default, or CI's builds still queueing"
  )
  func readsBuilds() throws {
    func builds(_ value: String?) throws -> MachineLock.Hold? {
      try MachineLock.read(
        arguments: ["check"],
        environment: [MachineLock.variable: "/tmp/heavy.lock"].merging(
          value.map { [MachineLock.buildsVariable: $0] } ?? [:]
        ) { $1 })?.builds
    }
    #expect(try builds(nil) == .exclusive)
    #expect(try builds("") == .exclusive)
    #expect(try builds("shared") == .shared)
    let error = #expect(throws: MachineLock.Invalid.self) { try builds("Shared") }
    #expect(error?.description.contains(MachineLock.buildsVariable) == true)
    #expect(error?.description.contains("\"Shared\"") == true)
  }

  @Test(
    "with shared builds, only a simulator test run takes the machine alone — catches a flow test timing out beside a build, or two builds queueing",
    arguments: [
      ("swift", ["build"], MachineLock.Hold.shared), ("swift", ["test"], .shared),
      ("xcodebuild", ["build-for-testing"], .shared), ("xcrun", ["xcodebuild", "build"], .shared),
      ("xcodebuild", ["-scheme", "App", "test"], .exclusive),
      ("/usr/bin/xcrun", ["xcodebuild", "test-without-building"], .exclusive),
      ("swift", ["package", "describe"], nil),
    ])
  func holds(executable: String, arguments: [String], shared: MachineLock.Hold?) throws {
    let sharing = try #require(MachineLock(path: "/tmp/heavy.lock", builds: .shared))
    #expect(sharing.hold(executable: executable, arguments: arguments) == shared)
    let alone = try #require(MachineLock(path: "/tmp/heavy.lock"))
    #expect(
      alone.hold(executable: executable, arguments: arguments) == (shared == nil ? nil : .exclusive)
    )
  }

  @Test(
    "a hook takes no lock, even from a bad value — catches a hook killed by its timeout while it waits, or a setting that blocks every tool call",
    arguments: ["/tmp/heavy.lock", "heavy.lock"])
  func hooksTakeNone(value: String) throws {
    #expect(
      try MachineLock.read(
        arguments: ["hook", "stop"], environment: [MachineLock.variable: value]) == nil)
  }

  @Test(
    "compiling and testing are heavy — catches a build that skips the lock",
    arguments: [
      ("swift", ["build", "--build-tests"]), ("/usr/bin/swift", ["test", "--parallel"]),
      ("/usr/bin/xcrun", ["xcodebuild", "-scheme", "App", "build"]),
      ("xcodebuild", ["build-for-testing"]), ("xcodebuild", ["test", "-scheme", "App"]),
      ("xcodebuild", ["test-without-building"]), ("xcodebuild", ["analyze"]),
      ("xcodebuild", ["archive"]), ("xcrun", ["swift", "build"]),
    ])
  func heavy(executable: String, arguments: [String]) {
    #expect(MachineLock.covers(executable: executable, arguments: arguments))
  }

  @Test(
    "a question to a build tool, or another tool, is not heavy — catches a quick command queued behind a build",
    arguments: [
      ("swift", ["package", "describe"]), ("swift", ["format", "lint", "build"]), ("swift", []),
      ("swift", ["build", "--show-bin-path"]), ("swift", ["test", "--show-codecov-path"]),
      ("/usr/bin/xcrun", ["xcodebuild", "-version"]), ("xcodebuild", ["-list", "-json"]),
      ("/usr/bin/xcrun", ["simctl", "list"]), ("xcrun", []),
      ("xcrun", ["xcrun", "swift", "build"]),
      ("git", ["build"]), ("", ["build"]),
    ])
  func light(executable: String, arguments: [String]) {
    #expect(!MachineLock.covers(executable: executable, arguments: arguments))
  }
}
