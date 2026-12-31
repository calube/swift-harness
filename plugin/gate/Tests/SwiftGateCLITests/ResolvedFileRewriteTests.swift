import ArgumentParser
import Foundation
import SwiftGateAdapters
import SwiftGateDomain
import SwiftGateTestSupport
import Testing

@testable import SwiftGateCLI

/// A real dependency package (its own git repo, tagged `1.0.0`) and a real main package that
/// depends on it over `file://`, so `swift package resolve`/`swift build`/`swift test` do a real
/// resolve with no network. Mirrors ``TemporaryGitRepository`` (`LiveGitTests.swift`), duplicated
/// here because it runs the built `swiftgate` binary against these two repos, not `LiveGit` alone.
private struct ResolvedFileRewriteRepo {
  static let environment: [String: String] = [
    "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin",
    "HOME": TestTemporaryDirectory.sharedHome.path,
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
    "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com",
  ]

  static let config = """
    schema = 1
    xcode = "26.2"
    app_scheme = "MainPkg"
    packages = ["MainPkg"]

    [simulator]
    device = "iPhone 17"
    os = "26.2"
    """

  let dependencyRoot: URL
  let root: URL
  let runner = LiveProcessRunner(baseEnvironment: Self.environment)

  /// `Package.resolved`'s real, correctly-resolved content, kept so a test can restore it to
  /// prove the run changed it, or compare a run's output against it unchanged.
  private(set) var resolvedBeforeCorruption = ""

  init() async throws {
    let base = TestTemporaryDirectory.root
      .appending(
        path: "swiftgate-resolved-rewrite-\(UUID().uuidString)", directoryHint: .isDirectory
      )
      .resolvingSymlinksInPath()
    dependencyRoot = base.appending(path: "DepPkg", directoryHint: .isDirectory)
    root = base.appending(path: "MainPkg", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dependencyRoot, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    try await git(dependencyRoot, "init", "-q", "-b", "main")
    try await git(dependencyRoot, "config", "commit.gpgsign", "false")
    try write(
      dependencyRoot, "Package.swift",
      """
      // swift-tools-version:5.9
      import PackageDescription
      let package = Package(
        name: "DepPkg",
        products: [.library(name: "DepPkg", targets: ["DepPkg"])],
        targets: [.target(name: "DepPkg")]
      )
      """)
    try write(
      dependencyRoot, "Sources/DepPkg/DepPkg.swift",
      #"public func depHello() -> String { "hello from dep" }"# + "\n")
    try await commit(dependencyRoot, "v1")
    try await git(dependencyRoot, "tag", "1.0.0")

    try await git(root, "init", "-q", "-b", "main")
    try await git(root, "config", "commit.gpgsign", "false")
    try write(root, ConfigLoader.fileName, Self.config)
    try write(
      root, "MainPkg/Package.swift",
      """
      // swift-tools-version:5.9
      import PackageDescription
      let package = Package(
        name: "MainPkg",
        dependencies: [.package(url: "file://\(dependencyRoot.path)", exact: "1.0.0")],
        targets: [
          .target(name: "MainPkg", dependencies: [.product(name: "DepPkg", package: "DepPkg")]),
          .testTarget(name: "MainPkgTests", dependencies: ["MainPkg"]),
        ]
      )
      """)
    try write(
      root, "MainPkg/Sources/MainPkg/MainPkg.swift",
      """
      import DepPkg
      public func greeting() -> String { depHello() }
      """)
    try write(
      root, "MainPkg/Tests/MainPkgTests/MainPkgTests.swift",
      """
      import Testing
      @testable import MainPkg

      @Test func dependencyResolves() { #expect(MainPkg.greeting() == "hello from dep") }
      """)
    try await run(root, ["package", "resolve"], in: root.appending(path: "MainPkg"), tool: "swift")
    resolvedBeforeCorruption = try String(
      contentsOf: resolvedFile, encoding: .utf8)
    try await commit(root, "baseline, resolved")
  }

  func remove() {
    TestTemporaryDirectory.remove(dependencyRoot.deletingLastPathComponent())
  }

  var resolvedFile: URL { root.appending(path: "MainPkg/Package.resolved") }

  /// Rewrites the committed `Package.resolved` so its dependency's revision doesn't exist, keeping
  /// its version so the pin still looks satisfiable by version alone, and commits it: the exact
  /// shape of the defect (a committed lockfile naming a missing revision).
  func commitUnresolvablePin() async throws {
    let resolved = try String(contentsOf: resolvedFile, encoding: .utf8)
    let revision = try #require(
      try Regex(#""revision" : "([0-9a-f]{40})""#).firstMatch(in: resolved)?[1].substring)
    let corrupted = resolved.replacingOccurrences(
      of: String(revision), with: String(repeating: "d", count: 40))
    try Data(corrupted.utf8).write(to: resolvedFile)
    try await commit(root, "commit with an unresolvable pin")
  }

  /// Tags `1.0.1` in the dependency and moves the manifest to it, so the next resolve writes another
  /// pin.
  func requireNewerDependency() async throws {
    try write(
      dependencyRoot, "Sources/DepPkg/DepPkg.swift",
      #"public func depHello() -> String { "hello again" }"#)
    try await commit(dependencyRoot, "v1.0.1")
    try await git(dependencyRoot, "tag", "1.0.1")
    try editManifest(replacing: #"exact: "1.0.0""#, with: #"exact: "1.0.1""#)
  }

  /// Leaves the `Package.resolved` a resolve writes for this manifest plus one more package, as when
  /// Xcode resolves an app together with the local packages it uses. The manifest is put back.
  func resolveWithAnotherPackage() async throws {
    let extra = dependencyRoot.deletingLastPathComponent()
      .appending(path: "ExtraPkg", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
    try await git(extra, "init", "-q", "-b", "main")
    try await git(extra, "config", "commit.gpgsign", "false")
    try write(
      extra, "Package.swift",
      """
      // swift-tools-version:5.9
      import PackageDescription
      let package = Package(
        name: "ExtraPkg",
        products: [.library(name: "ExtraPkg", targets: ["ExtraPkg"])],
        targets: [.target(name: "ExtraPkg")]
      )
      """)
    try write(extra, "Sources/ExtraPkg/ExtraPkg.swift", "public let extra = 1")
    try await commit(extra, "v1")
    try await git(extra, "tag", "1.0.0")
    let url = root.appending(path: "MainPkg/Package.swift")
    let manifest = try String(contentsOf: url, encoding: .utf8)
    try editManifest(
      replacing: "dependencies: [.package(",
      with: #"dependencies: [.package(url: "file://\#(extra.path)", exact: "1.0.0"), .package("#)
    try editManifest(
      replacing: #"[.product(name: "DepPkg", package: "DepPkg")]"#,
      with:
        #"[.product(name: "DepPkg", package: "DepPkg"), .product(name: "ExtraPkg", package: "ExtraPkg")]"#
    )
    try await resolve()
    try Data(manifest.utf8).write(to: url)
  }

  func editManifest(replacing old: String, with new: String) throws {
    let url = root.appending(path: "MainPkg/Package.swift")
    let text = try String(contentsOf: url, encoding: .utf8)
    try #require(text.contains(old))
    try Data(text.replacingOccurrences(of: old, with: new).utf8).write(to: url)
  }

  func resolve() async throws {
    try await run(root, ["package", "resolve"], in: root.appending(path: "MainPkg"), tool: "swift")
  }

  /// Runs a gate whose only step is `body`, and answers whether it ended GREEN.
  func gatePasses(_ body: () async throws -> Void) async throws -> Bool {
    do {
      try await GateRun.execute(
        root: root, format: .json, command: "check push",
        git: LiveGit(runner: runner, repositoryRoot: root.path)
      ) { _ in
        try await body()
        return GateRunParts(tiers: [
          try TierResult(tier: .t1, verdict: .green, durationMilliseconds: 1, testCounts: nil)
        ])
      }
      return true
    } catch is ExitCode {
      return false
    }
  }

  func write(_ base: URL, _ path: String, _ content: String) throws {
    let url = base.appending(path: path)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data((content + "\n").utf8).write(to: url)
  }

  func git(_ base: URL, _ arguments: String...) async throws { try await run(base, arguments) }

  func run(_ base: URL, _ arguments: [String], in directory: URL? = nil, tool: String = "git")
    async throws
  {
    let output = try await runner.run(
      ProcessInvocation(
        executable: tool, arguments: arguments, workingDirectory: (directory ?? base).path,
        timeout: .seconds(600)))
    guard output.status.isSuccess else {
      struct Failure: Error { let message: String }
      throw Failure(message: "\(tool) \(arguments): \(output.stderr.text)\n\(output.stdout.text)")
    }
  }

  func commit(_ base: URL, _ message: String) async throws {
    try await git(base, "add", "-A")
    try await git(base, "commit", "-q", "-m", message)
  }

  /// Runs the built `swiftgate test --tier t1 --json` here, as an agent would, with
  /// `LLVM_PROFILE_FILE` set so coverage from this test run lands in a temp dir, never this
  /// checkout.
  func runTestTierBinary() async throws -> RunReport {
    let binary = Fixture.gateDirectory.appending(path: ".build/debug/swiftgate").path
    let output = try await runner.run(
      ProcessInvocation(
        executable: binary, arguments: ["test", "--tier", "t1", "--json"],
        environmentOverlay: [
          "LLVM_PROFILE_FILE": root.appending(path: "swiftgate-%p.profraw").path
        ],
        workingDirectory: root.path, timeout: .seconds(600)))
    return try RunReportJSON.decode(output.stdout.bytes)
  }
}

@Suite("a committed Package.resolved naming a missing revision")
struct ResolvedFileRewriteTests {
  @Test(
    "test --tier t1 never ends GREEN on an unresolvable pin and never rewrites the committed Package.resolved, but a package with no dependencies and no Package.resolved at all still runs GREEN — catches SwiftPM silently re-resolving and passing, and --only-use-versions-from-resolved-file blocking a package with nothing to resolve"
  )
  func unresolvablePinNeverEndsGreen() async throws {
    let repo = try await ResolvedFileRewriteRepo()
    defer { repo.remove() }
    try await repo.commitUnresolvablePin()
    let corrupted = try String(contentsOf: repo.resolvedFile, encoding: .utf8)
    #expect(corrupted != repo.resolvedBeforeCorruption)
    // Loads this fixture's own .swiftgate.toml for real, in-process, confirming the corrupted pin
    // sits in a package swiftgate can otherwise resolve to (`swift package describe` alone doesn't
    // trip the defect, only a build or test does) before handing off to the real binary below.
    switch await ConfiguredRepository.load(
      root: repo.root, swiftPM: ScopeResolution.liveSwiftPM(root: repo.root), command: "test")
    {
    case .loaded(let configured): #expect(configured.config.packages == ["MainPkg"])
    case .failed(let outcome): Issue.record("fixture config didn't load: \(outcome)")
    }

    let report = try await repo.runTestTierBinary()

    #expect(report.verdict != .green)
    #expect(!report.findings.isEmpty, "an unresolvable pin must name a finding, not end quietly")
    let onDisk = try String(contentsOf: repo.resolvedFile, encoding: .utf8)
    #expect(
      onDisk == corrupted,
      "swiftgate must never rewrite a committed Package.resolved, the same edit a hook denies by hand"
    )

    // A second, unrelated package: --only-use-versions-from-resolved-file must reject only a
    // manifest the committed pins don't cover, never a package with nothing to resolve at all.
    let noDeps = try await Self.runNoDependenciesPackage()
    #expect(noDeps.report.verdict == .green)
    #expect(
      !noDeps.resolvedFileAppeared,
      "a package with nothing to resolve should never gain a Package.resolved just by testing it")
  }

  @Test(
    "a resolve that only drops a pin the package doesn't use, and the originHash with it, passes the gate — catches a run going RED on the file Xcode wrote"
  )
  func droppedUnusedPinPasses() async throws {
    let repo = try await ResolvedFileRewriteRepo()
    defer { repo.remove() }
    try await repo.resolveWithAnotherPackage()
    let started = try String(contentsOf: repo.resolvedFile, encoding: .utf8)

    #expect(try await repo.gatePasses { try await repo.resolve() })

    let after = try String(contentsOf: repo.resolvedFile, encoding: .utf8)
    #expect(started.contains("extrapkg"))
    #expect(after == repo.resolvedBeforeCorruption, "the resolve must have rewritten the file")
  }

  @Test(
    "a resolve that moves a pin to another version fails the gate — catches a run testing against versions nobody committed"
  )
  func movedPinFails() async throws {
    let repo = try await ResolvedFileRewriteRepo()
    defer { repo.remove() }
    try await repo.requireNewerDependency()

    #expect(try await repo.gatePasses { try await repo.resolve() } == false)

    let after = try String(contentsOf: repo.resolvedFile, encoding: .utf8)
    #expect(after.contains("1.0.1"), "the resolve must have moved the pin")
  }

  enum Rewrite: CaseIterable {
    case addedPin, otherRevision, otherLocation, unreadable, deleted
  }

  @Test(
    "a run that adds a pin, moves one while keeping its version, or leaves no readable file fails the gate — catches comparing versions alone, and an unreadable file counting as unchanged",
    arguments: Rewrite.allCases)
  func otherRewritesFail(_ rewrite: Rewrite) async throws {
    let repo = try await ResolvedFileRewriteRepo()
    defer { repo.remove() }
    let committed = repo.resolvedBeforeCorruption
    if rewrite == .addedPin { try await repo.resolveWithAnotherPackage() }
    let withAnother = try String(contentsOf: repo.resolvedFile, encoding: .utf8)
    try Data(committed.utf8).write(to: repo.resolvedFile)
    let revision = try #require(
      try Regex(#""revision" : "([0-9a-f]{40})""#).firstMatch(in: committed)?[1].substring)

    let passed = try await repo.gatePasses {
      let rewritten: String
      switch rewrite {
      case .addedPin: rewritten = withAnother
      case .otherRevision:
        rewritten = committed.replacingOccurrences(
          of: String(revision), with: String(repeating: "d", count: 40))
      case .otherLocation: rewritten = committed.replacingOccurrences(of: "/DepPkg", with: "/Fork")
      case .unreadable: rewritten = "{"
      case .deleted: return try FileManager.default.removeItem(at: repo.resolvedFile)
      }
      try #require(rewritten != committed)
      try Data(rewritten.utf8).write(to: repo.resolvedFile)
    }

    #expect(passed == false)
  }

  /// A real package with no dependencies and no `Package.resolved`, run through `test --tier t1`.
  private static func runNoDependenciesPackage() async throws -> (
    report: RunReport, resolvedFileAppeared: Bool
  ) {
    let root = TestTemporaryDirectory.root
      .appending(
        path: "swiftgate-no-deps-\(UUID().uuidString)", directoryHint: .isDirectory
      )
      .resolvingSymlinksInPath()
    let runner = LiveProcessRunner(baseEnvironment: ResolvedFileRewriteRepo.environment)
    func write(_ path: String, _ content: String) throws {
      let url = root.appending(path: path)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data((content + "\n").utf8).write(to: url)
    }
    try write(
      ConfigLoader.fileName,
      """
      schema = 1
      xcode = "26.2"
      app_scheme = "NoDeps"
      packages = ["NoDeps"]

      [simulator]
      device = "iPhone 17"
      os = "26.2"
      """)
    try write(
      "NoDeps/Package.swift",
      """
      // swift-tools-version: 6.2
      import PackageDescription
      let package = Package(
        name: "NoDeps",
        targets: [
          .target(name: "NoDeps"),
          .testTarget(name: "NoDepsTests", dependencies: ["NoDeps"]),
        ]
      )
      """)
    try write(
      "NoDeps/Sources/NoDeps/NoDeps.swift", #"public func hello() -> String { "hi" }"#)
    try write(
      "NoDeps/Tests/NoDepsTests/NoDepsTests.swift",
      """
      import Testing
      @testable import NoDeps

      @Test func works() { #expect(NoDeps.hello() == "hi") }
      """)
    let resolvedFile = root.appending(path: "NoDeps/Package.resolved")

    let binary = Fixture.gateDirectory.appending(path: ".build/debug/swiftgate").path
    let output = try await runner.run(
      ProcessInvocation(
        executable: binary, arguments: ["test", "--tier", "t1", "--json"],
        environmentOverlay: [
          "LLVM_PROFILE_FILE": root.appending(path: "swiftgate-%p.profraw").path
        ],
        workingDirectory: root.path, timeout: .seconds(600)))
    let report = try RunReportJSON.decode(output.stdout.bytes)
    let resolvedFileAppeared = FileManager.default.fileExists(atPath: resolvedFile.path)
    TestTemporaryDirectory.remove(root)
    return (report, resolvedFileAppeared)
  }
}
