import Foundation
import SwiftGateAdapters
import SwiftGateTestSupport
import Testing

@Suite("app files")
struct AppFilesCollectorTests {
  static let config = """
    schema = 1
    xcode = "26.2"
    app_scheme = "App"
    packages = ["Packages/*"]
    [simulator]
    device = "iPhone 17"
    os = "26.2"

    """

  static func copy(_ collector: AppFilesCollector, to destination: URL) async -> String? {
    await collector.copy(udid: "MADE-1", bundleID: "com.example.SampleApp", to: destination)
  }

  static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

  @Test(
    "the named folder is copied whole, nested files included, over an older copy, with nothing else from the container — catches a stale file read as this run's, or the app's whole store copied"
  )
  func copiesTheFolder() async throws {
    let root = try TestTemporaryDirectory.make("app-files")
    defer { TestTemporaryDirectory.remove(root) }
    let app = try CapturedAppFiles(home: root.appending(path: "home"))
    try app.write("log.ndjson", "line\n")
    try app.write("metrickit/one.json", "{}")
    try Data("secret".utf8).write(to: app.container.appending(path: "store.sqlite"))
    let destination = root.appending(path: "out", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    try Data("old".utf8).write(to: destination.appending(path: "stale.ndjson"))

    #expect(await Self.copy(app.collector, to: destination) == nil)

    let copied = try FileManager.default.subpathsOfDirectory(atPath: destination.path).sorted()
    #expect(copied == ["log.ndjson", "metrickit", "metrickit/one.json"])
    let log = try String(contentsOf: destination.appending(path: "log.ndjson"), encoding: .utf8)
    #expect(log == "line\n")
  }

  @Test(
    "a folder the app never made, a file in its place, and a simctl that fails each say why and leave no copy — catches a gap reported as saved"
  )
  func namesTheGap() async throws {
    let root = try TestTemporaryDirectory.make("app-files")
    defer { TestTemporaryDirectory.remove(root) }
    let app = try CapturedAppFiles(home: root.appending(path: "home"))
    let destination = root.appending(path: "out", directoryHint: .isDirectory)

    let missing = try #require(await Self.copy(app.collector, to: destination))
    #expect(missing.contains("has no \(CapturedAppFiles.folder)"), "\(missing)")

    try Data().write(to: app.container.appending(path: "flat"))
    let file = try #require(
      await Self.copy(AppFilesCollector(folder: "flat", runner: app.runner), to: destination))
    #expect(file.contains("flat in the app's data container is a file"), "\(file)")

    let broken = FakeProcessRunner { _ in
      ProcessOutput(status: .exited(1), stderr: "No such device\n")
    }
    let failed = try #require(
      await Self.copy(
        AppFilesCollector(folder: CapturedAppFiles.folder, runner: broken), to: destination))
    #expect(failed.contains("get_app_container") && failed.contains("No such device"), "\(failed)")
    #expect(!Self.exists(destination))
  }

  @Test(
    "a worktree's config gives a collector for the folder it names and none without the key, and a config that doesn't load gives 1 whose copy says so — catches the key ignored, or a broken config read as unset"
  )
  func readsTheConfig() async throws {
    let root = try TestTemporaryDirectory.make("app-files")
    defer { TestTemporaryDirectory.remove(root) }
    let app = try CapturedAppFiles(home: root.appending(path: "home"))
    try app.write("log.ndjson", "line\n")
    let destination = root.appending(path: "out", directoryHint: .isDirectory)
    func configured(_ toml: String) throws -> AppFilesCollector? {
      try Data(toml.utf8).write(to: root.appending(path: ".swiftgate.toml"))
      return .configured(worktree: root, runner: app.runner)
    }

    #expect(try configured(Self.config) == nil)

    let set = try #require(
      try configured(Self.config + "[qa]\napp_files = \"\(CapturedAppFiles.folder)\"\n"))
    #expect(await Self.copy(set, to: destination) == nil)
    #expect(Self.exists(destination.appending(path: "log.ndjson")))

    let broken = try #require(try configured("schema = "))
    let why = try #require(await Self.copy(broken, to: destination))
    #expect(why.contains("the config doesn't load"), "\(why)")
  }
}
