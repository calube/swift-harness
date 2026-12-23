import Foundation
import SwiftGateAdapters
import SwiftGateDomain
import SwiftGateTestSupport
import Testing

/// A stand-in for `xcrun` that writes down each call.
struct StandInXcrun {
  let path: String
  private let calls: URL

  /// - Parameter refusals: how many `delete` calls fail before one succeeds.
  init(refusals: Int = 0) throws {
    let folder = TestTemporaryDirectory.root.appending(
      path: "swiftgate-xcrun-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    calls = folder.appending(path: "calls")
    let tool = folder.appending(path: "xcrun")
    path = tool.path
    let script = """
      #!/bin/sh
      echo "$*" >> "\(calls.path)"
      [ "$2" != delete ] || [ "$(grep -c delete "\(calls.path)")" -gt \(refusals) ]
      """
    try Data(script.utf8).write(to: tool)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
  }

  var lines: [String] {
    let text = (try? String(contentsOf: calls, encoding: .utf8)) ?? ""
    return text.split(separator: "\n").map(String.init)
  }

  /// The calls once there are `count`, or after 20 s whatever there is.
  func lines(reaching count: Int) async -> [String] {
    let deadline = ContinuousClock.now.advanced(by: .seconds(20))
    while lines.count < count, ContinuousClock.now < deadline { await Task.yield() }
    return lines
  }
}

/// Dropping a watch closes its pipe, as the system does when the watch's owner is killed.
@Suite("CloneWatch")
struct CloneWatchTests {
  @Test(
    "an owner that ends without releasing has its clone shut down and deleted — catches a killed run leaving a simulator booted"
  )
  func ownerGone() async throws {
    let tool = try StandInXcrun()
    var watch = CloneWatch.start(udid: "CLONE", xcrun: tool.path)
    try #require(watch != nil)
    #expect(tool.lines.isEmpty)
    watch = nil
    #expect(await tool.lines(reaching: 2) == ["simctl shutdown CLONE", "simctl delete CLONE"])
  }

  @Test(
    "a released watch ends without a call — catches a watch deleting a clone its owner already did"
  )
  func released() async throws {
    let tool = try StandInXcrun()
    var watch = CloneWatch.start(udid: "MINE", xcrun: tool.path)
    try #require(watch != nil)
    watch?.release()
    watch = nil
    // A second watch, dropped later, has made its calls: the first would have made its own by now.
    _ = CloneWatch.start(udid: "OTHER", xcrun: tool.path)
    #expect(await tool.lines(reaching: 2) == ["simctl shutdown OTHER", "simctl delete OTHER"])
  }

  @Test(
    "a clone that refuses to go is asked again — catches a clone killed while booting left behind"
  )
  func refused() async throws {
    let tool = try StandInXcrun(refusals: 1)
    _ = CloneWatch.start(udid: "CLONE", xcrun: tool.path)
    #expect(
      await tool.lines(reaching: 4) == [
        "simctl shutdown CLONE", "simctl delete CLONE", "simctl shutdown CLONE",
        "simctl delete CLONE",
      ])
  }

  @Test(
    "a command the owner started doesn't hold the watch back — catches a clone kept booted by an orphaned child"
  )
  func childOutlivesOwner() async throws {
    let tool = try StandInXcrun()
    var watch = CloneWatch.start(udid: "CLONE", xcrun: tool.path)
    try #require(watch != nil)
    let child = Process()
    child.executableURL = URL(filePath: "/bin/sleep")
    child.arguments = ["60"]
    try child.run()
    defer { child.terminate() }
    watch = nil
    #expect(await tool.lines(reaching: 2).count == 2)
    #expect(child.isRunning)
  }

  @Test(
    "the watch is no child of its owner — catches a kill of the owner's process tree taking the watch along"
  )
  func notAChild() async throws {
    let tool = try StandInXcrun()
    let udid = "CLONE-\(UUID().uuidString)"
    let watch = CloneWatch.start(udid: udid, xcrun: tool.path)
    try #require(watch != nil)
    let listing = try await LiveProcessRunner().run(
      ProcessInvocation(
        executable: "/bin/ps", arguments: ["-axww", "-o", "ppid=,pgid=,command="],
        timeout: .seconds(30)))
    let shells = listing.stdout.text.split(separator: "\n").filter { $0.contains(udid) }
    let ids = try #require(shells.first).split(separator: " ").prefix(2).compactMap { Int32($0) }
    #expect(shells.count == 1)
    #expect(ids.count == 2 && ids[0] != getpid() && ids[1] != getpgrp())
    watch?.release()
  }
}
