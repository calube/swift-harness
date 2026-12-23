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
