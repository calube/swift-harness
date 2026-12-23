import Foundation
import SwiftGateAdapters
import SwiftGateDomain
import SwiftGateTestSupport
import Testing

@testable import SwiftGateCLI

/// A throwaway repository with an API contract at its toplevel and an app project under `app/`
/// whose Swift package reads that contract through a test-support module. Its 2nd commit tightens
/// the contract and adds the helper and the test that hold the package's models to it, while the
/// models themselves don't change.
private struct ContractRepository {
  static let testSupport = "app/Models/Sources/ModelsTestSupport/Contract.swift"

  let toplevel: URL
  let base: String

  var project: URL { toplevel.appending(path: "app", directoryHint: .isDirectory) }

  init() async throws {
    toplevel = TestTemporaryDirectory.root
      .appending(path: "prove-contract-\(UUID().uuidString)", directoryHint: .isDirectory)
      .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: toplevel, withIntermediateDirectories: true)
    try await Self.git(["init", "-q", "-b", "main"], in: toplevel)
    base = try await Self.commit(Self.before, in: toplevel)
    try await Self.commit(Self.change, in: toplevel)
  }

  func remove() { TestTemporaryDirectory.remove(toplevel) }

  private static let before = [
    "contracts/roles.json": #"["owner"]"#,
    "app/\(ConfigLoader.fileName)": """
    schema = 1
    xcode = "26.2"
    app_scheme = "App"
    packages = ["Models"]

    [simulator]
    device = "iPhone 17"
    os = "26.2"

    [[modules]]
    name = "Models"
    kind = "library"
    reason = "plain models"

    [[modules]]
    name = "ModelsTestSupport"
    kind = "test-support"
    reason = "reads the contract for tests"

    [prove]
    production_paths = ["contracts/"]
    """,
    "app/Models/Package.swift": """
    // swift-tools-version: 6.0
    import PackageDescription

    let package = Package(
      name: "Models",
      platforms: [.macOS(.v14)],
      targets: [
        .target(name: "Models"),
        .target(name: "ModelsTestSupport"),
        .testTarget(name: "ModelsTests", dependencies: ["Models", "ModelsTestSupport"]),
      ]
    )
    """,
    "app/Models/Sources/Models/Role.swift": """
    public enum Role: String, CaseIterable {
      case owner, member
    }
    """,
    testSupport: "public enum Contract {}\n",
    "app/Models/Tests/ModelsTests/RoleTests.swift": """
    import Models
    import Testing

    @Test func ownerIsFirst() {
      #expect(Role.allCases.first == .owner)
    }
    """,
  ]

  private static let change = [
    "contracts/roles.json": #"["owner", "member"]"#,
    testSupport: """
    import Foundation

    public enum Contract {
      public static func roles() throws -> [String] {
        var toplevel = URL(filePath: #filePath)
        for _ in 0..<5 { toplevel.deleteLastPathComponent() }
        return try JSONDecoder().decode(
          [String].self, from: Data(contentsOf: toplevel.appending(path: "contracts/roles.json")))
      }
    }
    """,
    "app/Models/Tests/ModelsTests/ContractTests.swift": """
    import Models
    import ModelsTestSupport
    import Testing

    @Test func rolesMatchTheContract() throws {
      #expect(try Contract.roles() == Role.allCases.map(\\.rawValue))
    }
    """,
  ]

  @discardableResult
  private static func git(_ arguments: [String], in directory: URL) async throws -> String {
    let output = try await LiveProcessRunner(
      baseEnvironment: [
        "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin", "HOME": directory.path,
        "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com",
      ]
    ).run(
      ProcessInvocation(
        executable: "git", arguments: arguments, workingDirectory: directory.path,
        timeout: .seconds(60)))
    try #require(output.status.isSuccess, "git \(arguments): \(output.stderr.text)")
    return output.stdout.text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Writes `files` and commits them; returns the commit.
  @discardableResult
  private static func commit(_ files: [String: String], in toplevel: URL) async throws -> String {
    for (path, text) in files {
      let file = toplevel.appending(path: path)
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: file)
    }
    try await git(["add", "--"] + files.keys.sorted(), in: toplevel)
    try await git(["commit", "-q", "-m", "commit"], in: toplevel)
    return try await git(["rev-parse", "HEAD"], in: toplevel)
  }
}

@Suite("prove on a contract test")
struct ProveContractTests {
  @Test(
    "a new test holding unchanged models to a tightened contract above the project is proven at the merge base: it compiles with its helper and fails on an assertion against the old contract — catches contract tests that no change can land at the ready tier"
  )
  func contractTestIsProven() async throws {
    let contract = try await ContractRepository()
    defer { contract.remove() }
    let root = contract.project
    let environment = ChangedTestChecks.Environment.live(root: root)
    let outcome = await ConfiguredRepository.load(
      root: root, swiftPM: environment.swiftPM, command: "prove")
    guard case .loaded(let repository) = outcome else {
      Issue.record("the project didn't load: \(outcome)")
      return
    }

    let judgement = await ChangedTestChecks.prove(
      environment, graph: repository.graph, config: repository.config.prove, base: contract.base,
      context: GateRun.Context(runID: "r", directory: root.appending(path: ".harness/runs/r")))

    #expect(judgement.verdict == .green, "\(judgement.findings)")
    #expect(
      judgement.findings.map(\.message).contains {
        $0.hasPrefix("prove: 1 of 1 new or changed host tests fail on an assertion")
      }, "\(judgement.findings)")
  }
}
