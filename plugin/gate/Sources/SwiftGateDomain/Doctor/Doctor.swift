import Foundation

/// A dotted version compared numerically, missing components counting as zero (`26.2` ==
/// `26.2.0`, `1.9` < `1.24`).
public struct ToolVersion: Sendable, Comparable, CustomStringConvertible {
  public let text: String
  let components: [Int]

  public init(_ text: String) {
    self.text = text
    components = text.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
  }

  public var description: String { text }

  public static func == (lhs: ToolVersion, rhs: ToolVersion) -> Bool {
    compare(lhs, rhs) == 0
  }

  public static func < (lhs: ToolVersion, rhs: ToolVersion) -> Bool {
    compare(lhs, rhs) < 0
  }

  private static func compare(_ lhs: ToolVersion, _ rhs: ToolVersion) -> Int {
    for index in 0..<max(lhs.components.count, rhs.components.count) {
      let left = index < lhs.components.count ? lhs.components[index] : 0
      let right = index < rhs.components.count ? rhs.components[index] : 0
      if left != right { return left < right ? -1 : 1 }
    }
    return 0
  }
}

/// A probe that could not run; its message says why.
public struct ProbeFailure: Error, Sendable, Equatable, ExpressibleByStringLiteral {
  public let message: String

  public init(_ message: String) {
    self.message = message
  }

  public init(stringLiteral value: String) {
    self.init(value)
  }
}

/// Where `~/.local/bin/swiftgate` (the stable path hooks call, spec §4.1) points.
public enum ShimStatus: Sendable, Equatable {
  case current
  /// This binary was not started through the shim, so the expected target is unknown.
  case unverified
  case missing(path: String)
  case dangling(path: String, target: String)
  case elsewhere(path: String, target: String, expected: String)
}

/// Everything `doctor` judges, gathered by adapters.
public struct DoctorFacts: Sendable {
  public let config: Config
  /// `xcodebuild -version`; `nil` or empty when it could not run.
  public let xcodeVersionOutput: String?
  /// `swift --version`.
  public let swiftVersionOutput: String?
  public let devices: Result<[SimulatorDevice], ProbeFailure>
  /// Free bytes on the worktree's volume; `nil` when unreadable.
  public let freeBytes: Int64?
  public let shim: ShimStatus
  public let swiftLintInstalled: Bool
  public let packages: [PackageManifest]
  /// Package identity → resolved version, across the repository's `Package.resolved` files.
  public let resolvedVersions: [String: String]
  /// Architecture findings doctor repeats, such as MainActor default isolation in Core.
  public let architectureFindings: [Finding]
  /// Whether `mmdc`, the Mermaid CLI `design-lint` validates diagrams with, is on `PATH`.
  public let mermaidCLIInstalled: Bool
  /// The session's plugin record against the tree on disk; `nil` when not gathered.
  public let pluginSession: PluginSessionFacts?
  /// The names of the judge backends' key variables set to a non-empty value in doctor's
  /// environment, never their values; `nil` when not gathered.
  public let judgeKeysSet: Set<String>?
  /// `agent-device --version`, trimmed; `nil` when it could not run.
  public let agentDeviceVersion: String?
  /// The `agent-device` version simulator QA drives; `nil` when not gathered.
  public let agentDevicePin: ToolPin?

  public init(
    config: Config, xcodeVersionOutput: String?, swiftVersionOutput: String?,
    devices: Result<[SimulatorDevice], ProbeFailure>, freeBytes: Int64?, shim: ShimStatus,
    swiftLintInstalled: Bool, packages: [PackageManifest], resolvedVersions: [String: String],
    architectureFindings: [Finding], mermaidCLIInstalled: Bool,
    pluginSession: PluginSessionFacts? = nil, judgeKeysSet: Set<String>? = nil,
    agentDeviceVersion: String? = nil, agentDevicePin: ToolPin? = nil
  ) {
    self.config = config
    self.xcodeVersionOutput = xcodeVersionOutput
    self.swiftVersionOutput = swiftVersionOutput
    self.devices = devices
    self.freeBytes = freeBytes
    self.shim = shim
    self.swiftLintInstalled = swiftLintInstalled
    self.packages = packages
    self.resolvedVersions = resolvedVersions
    self.architectureFindings = architectureFindings
    self.mermaidCLIInstalled = mermaidCLIInstalled
    self.pluginSession = pluginSession
    self.judgeKeysSet = judgeKeysSet
    self.agentDeviceVersion = agentDeviceVersion
    self.agentDevicePin = agentDevicePin
  }
}

/// A tool version the harness requires, and the command that installs it.
public struct ToolPin: Sendable, Equatable {
  public let version: String
  public let installCommand: String

  public init(version: String, installCommand: String) {
    self.version = version
    self.installCommand = installCommand
  }
}

/// What a session recorded of its plugin at start, next to that plugin as it is now.
public struct PluginSessionFacts: Sendable, Equatable {
  /// The session doctor was asked about; `nil` means the newest record stands in for it.
  public let sessionID: String?
  /// The record judged; `nil` when there is none to judge.
  public let recorded: RecordedPluginSession?
  /// Record files that couldn't be read, with why.
  public let unreadable: [UnreadableSessionRecord]
  /// Where records live, for a message that names the source.
  public let directory: String

  public init(
    sessionID: String?, recorded: RecordedPluginSession?, unreadable: [UnreadableSessionRecord],
    directory: String
  ) {
    self.sessionID = sessionID
    self.recorded = recorded
    self.unreadable = unreadable
    self.directory = directory
  }
}

public struct RecordedPluginSession: Sendable, Equatable {
  public let record: SessionRecord
  /// The tree at the record's `pluginRoot` now.
  public let current: PluginTreeState

  public init(record: SessionRecord, current: PluginTreeState) {
    self.record = record
    self.current = current
  }
}

public enum PluginTreeState: Sendable, Equatable {
  case tree(version: String, hash: String)
  case rootMissing
  case unreadable(reason: String)
}

public struct UnreadableSessionRecord: Sendable, Equatable {
  public let path: String
  public let reason: String

  public init(path: String, reason: String) {
    self.path = path
    self.reason = reason
  }
}

public struct DoctorResult: Sendable, Equatable {
  public let verdict: Verdict
  public let findings: [Finding]

  public init(verdict: Verdict, findings: [Finding]) {
    self.verdict = verdict
    self.findings = findings
  }
}

/// What `doctor` judges in a brownfield clone, where the harness owns no Xcode pin, shim or
/// SwiftLint setup.
public struct BrownfieldDoctorFacts: Sendable {
  /// Free bytes on the worktree's volume; `nil` when unreadable.
  public let freeBytes: Int64?
  /// The session's plugin record against the tree on disk; `nil` when not gathered.
  public let pluginSession: PluginSessionFacts?

  public init(freeBytes: Int64?, pluginSession: PluginSessionFacts? = nil) {
    self.freeBytes = freeBytes
    self.pluginSession = pluginSession
  }
}

/// A toolchain upgrade that breaks a pinned dependency (spec §6.2 toolchain notes).
public struct UpgradeHazard: Sendable {
  public let xcode: ToolVersion
  public let swift: String
  /// Package identity → the minimum version that builds on that Xcode.
  public let requirements: [(identity: String, minimum: ToolVersion)]
  /// Package identity → a behavior change to audit when that package is in the graph.
  public let notes: [(identity: String, text: String)]
}

/// `swiftgate doctor`: is this machine able to produce evidence, and is the repository set up so
/// the toolchain can build it? Machine problems are BLOCKED, repository problems RED, advisories
/// never change the verdict.
public enum Doctor {
  public static let xcodePinRuleID = "doctor.xcode-pin"
  public static let toolchainRuleID = "doctor.toolchain"
  public static let simulatorRuleID = "doctor.simulator-runtime"
  public static let diskRuleID = "doctor.disk"
  public static let shimRuleID = "doctor.shim"
  public static let swiftLintRuleID = "doctor.swiftlint"
  public static let mermaidCLIRuleID = "doctor.mmdc"
  public static let issueReportingRuleID = "doctor.issue-reporting"
  public static let upgradeHazardRuleID = "doctor.upgrade-hazard"
  public static let profileRuleID = "doctor.profile"
  public static let pluginChangedRuleID = "doctor.plugin-changed"
  public static let sessionRecordRuleID = "doctor.session-record"
  /// `[judge] backend` names a backend whose key variable isn't set.
  public static let judgeKeyRuleID = "doctor.judge-key"
  /// `agent-device` is missing or isn't the pinned version.
  public static let agentDeviceRuleID = "doctor.agent-device"

  /// A committed `.swiftgate.toml` and a common-dir `config.toml` in 1 clone.
  public static let configConflictRuleID = BrownfieldRuleID.doctorConfigConflict.rawValue

  /// One simulator run's DerivedData plus result bundle runs to several GiB; below this a run is
  /// likely to fail part-way.
  public static let minimumFreeBytes: Int64 = 20 * 1024 * 1024 * 1024

  /// The split `swift-issue-reporting` 2.x package applies from Swift 6.4; before it, Point-Free's
  /// manifests take `IssueReporting` from `xctest-dynamic-overlay` and a direct dependency fails
  /// with a conflicting-target error.
  static let issueReportingSplit = ToolVersion("6.4")

  public static let hazards: [UpgradeHazard] = [
    UpgradeHazard(
      xcode: ToolVersion("26.4"), swift: "6.3",
      requirements: [
        ("swift-composable-architecture", ToolVersion("1.24")),
        ("swift-sharing", ToolVersion("2.8.0")),
      ],
      notes: [
        ("swift-sharing", "rejects writable key paths to @Shared state (TCA #3899/#3900)")
      ]),
    UpgradeHazard(
      xcode: ToolVersion("27"), swift: "6.4",
      requirements: [("swift-composable-architecture", ToolVersion("1.26"))], notes: []),
  ]

  /// `26.2` from `Xcode 26.2\nBuild version 17C48`.
  public static func xcodeVersion(from output: String) -> String? {
    guard let first = output.split(whereSeparator: \.isNewline).first,
      first.hasPrefix("Xcode ")
    else { return nil }
    let version = first.dropFirst("Xcode ".count).trimmingCharacters(in: .whitespaces)
    return version.isEmpty ? nil : version
  }

  /// A pin of `26.2` accepts `26.2` and `26.2.1`, not `26.4`.
  public static func matchesPin(installed: String, pin: String) -> Bool {
    installed == pin || installed.hasPrefix(pin + ".")
  }

  /// `6.2` from `… Apple Swift version 6.2 (swiftlang-…)`.
  public static func swiftVersion(from output: String) -> ToolVersion? {
    guard let range = output.range(of: "Swift version ") else { return nil }
    let version = output[range.upperBound...].prefix { $0.isNumber || $0 == "." }
    return version.isEmpty ? nil : ToolVersion(String(version))
  }

  public static func evaluate(_ facts: DoctorFacts) -> DoctorResult {
    var check = DoctorJudgement()
    let configFile = Config.fileName
    let pin = facts.config.xcode

    switch facts.xcodeVersionOutput.flatMap(xcodeVersion(from:)) {
    case nil:
      check.block(
        xcodePinRuleID, configFile,
        "xcodebuild -version could not be read; is Xcode installed and selected (xcode-select -p)?")
    case let installed? where !matchesPin(installed: installed, pin: pin):
      check.block(
        xcodePinRuleID, configFile,
        "Xcode \(installed) is selected but \(configFile) pins \(pin); select Xcode \(pin) "
          + "(xcode-select -s) or move the pin deliberately")
    default: break
    }

    let toolchain = facts.swiftVersionOutput.flatMap(swiftVersion(from:))
    if toolchain == nil {
      check.block(toolchainRuleID, ".", "swift --version could not be read")
    }

    switch facts.devices {
    case .failure(let failure):
      check.block(simulatorRuleID, configFile, "simulators could not be listed: \(failure.message)")
    case .success(let devices):
      do throws(SimulatorSelectionError) {
        _ = try SimulatorSelection.baseDevice(in: devices, config: facts.config.simulator)
      } catch {
        check.block(simulatorRuleID, configFile, error.message)
      }
      if let note = SimulatorSelection.baseAmbiguityNote(
        in: devices, config: facts.config.simulator)
      {
        check.findings.append(note)
      }
    }

    check.disk(facts.freeBytes)

    switch facts.shim {
    case .current, .unverified: break
    case .missing(let path):
      check.warn(shimRuleID, .minor, "\(path) is missing; hooks call it. Re-run the bootstrap")
    case .dangling(let path, let target):
      check.warn(shimRuleID, .minor, "\(path) points at \(target), which does not exist")
    case .elsewhere(let path, let target, let expected):
      check.warn(
        shimRuleID, .minor,
        "\(path) points at \(target), not this harness (\(expected)); hooks run a different gate")
    }

    if !facts.swiftLintInstalled {
      check.warn(
        swiftLintRuleID, .nit, "SwiftLint is not installed; it is optional and style-only")
    }

    if !facts.mermaidCLIInstalled {
      check.warn(
        mermaidCLIRuleID, .nit,
        "mmdc (the Mermaid CLI) is not on PATH, so design-lint can't validate diagram syntax; "
          + "install it with `npm install -g @mermaid-js/mermaid-cli`")
    }

    if let toolchain, toolchain < issueReportingSplit {
      for package in facts.packages
      where package.remoteDependencies.contains("swift-issue-reporting") {
        check.fail(
          issueReportingRuleID, package.manifestPath,
          "\(package.name) depends on swift-issue-reporting directly; on Swift \(toolchain) "
            + "that conflicts with xctest-dynamic-overlay's IssueReporting. Remove it until "
            + "Swift \(issueReportingSplit)")
      }
    }

    check.findings += facts.architectureFindings

    if let session = facts.pluginSession {
      check.findings += pluginSessionFindings(session)
    }

    if let set = facts.judgeKeysSet, case .enabled(let backend, _, _) = facts.config.judge,
      let variable = backend.keyVariable, !set.contains(variable)
    {
      check.fail(
        judgeKeyRuleID, configFile,
        "[judge] backend = \"\(backend.rawValue)\" needs \(variable), which isn't set here, so "
          + "the judge can't ask \(backend.rawValue): at ready its blocking questions go to claude "
          + "and the advisory ones go unasked. Claude Code runs the gate in a non-interactive "
          + "shell, so export \(variable) where one reads it (~/.zshenv, not ~/.zshrc), or set it "
          + "under \"env\" in Claude Code's settings.json, then start a fresh session")
    }

    if let pin = facts.agentDevicePin {
      check.agentDevice(
        installed: facts.agentDeviceVersion, pin: pin, required: runsSimulatorQA(facts.config))
    }

    if let profile = facts.config.profile, facts.config.buildPresets[profile] == nil {
      let defined = facts.config.buildPresets.keys.sorted()
      check.fail(
        profileRuleID, configFile,
        "[harness] profile \"\(profile)\" names no [build.presets.\(profile)] table (defined: "
          + (defined.isEmpty ? "none" : defined.joined(separator: ", "))
          + "); add that preset or name a defined one")
    }

    for hazard in hazards where ToolVersion(pin) < hazard.xcode {
      for (identity, minimum) in hazard.requirements {
        guard let resolved = facts.resolvedVersions[identity],
          ToolVersion(resolved) < minimum
        else { continue }
        check.warn(
          upgradeHazardRuleID, .minor,
          "upgrading to Xcode \(hazard.xcode) (Swift \(hazard.swift)) needs \(identity) ≥ "
            + "\(minimum) (resolved \(resolved))")
      }
      for (identity, text) in hazard.notes where facts.resolvedVersions[identity] != nil {
        check.warn(
          upgradeHazardRuleID, .nit, "Xcode \(hazard.xcode) \(text); audit before upgrading")
      }
    }
    return check.result
  }

  /// Both configs in 1 clone: the profile is ambiguous, so nothing else is judged.
  public static func configConflict(committed: String, common: String) -> DoctorResult {
    var check = DoctorJudgement()
    check.fail(
      configConflictRuleID, committed,
      "\(committed) and \(common) both exist, so this clone's profile is ambiguous: keep the "
        + "committed config for an owned repository, or delete it to run the brownfield profile")
    return check.result
  }

  /// A brownfield clone: the disk and the plugin session only. The Xcode pin, shim, SwiftLint,
  /// simulator and package checks judge a repository set up for the harness, which this isn't.
  public static func evaluateBrownfield(_ facts: BrownfieldDoctorFacts) -> DoctorResult {
    var check = DoctorJudgement()
    check.disk(facts.freeBytes)
    if let session = facts.pluginSession {
      check.findings += pluginSessionFindings(session)
    }
    return check.result
  }

  /// Whether the session still runs the plugin text on disk: a running session keeps the skills
  /// and agent prompts it loaded at start, so a plugin change reaches only new sessions.
  public static func pluginSessionFindings(_ facts: PluginSessionFacts) -> [Finding] {
    var check = DoctorJudgement()
    for record in facts.unreadable {
      check.fail(
        sessionRecordRuleID, record.path,
        "session record \(record.path) can't be read (\(record.reason)), so doctor can't tell "
          + "whether the plugin changed after that session started; delete it and start a "
          + "fresh session")
    }
    guard let recorded = facts.recorded else {
      if facts.unreadable.isEmpty {
        let whose = facts.sessionID.map { "for session \($0) " } ?? ""
        check.warn(
          sessionRecordRuleID, .nit,
          "no session record \(whose)under \(facts.directory), so doctor can't tell whether the "
            + "plugin changed after this session started; the SessionStart hook writes one")
      }
      return check.findings
    }
    let record = recorded.record
    let loadedVersion: String
    let loadedHash: String
    switch record.tree {
    case .read(let version, let hash): (loadedVersion, loadedHash) = (version, hash)
    case .unreadable(let reason):
      check.warn(
        sessionRecordRuleID, .nit,
        "session \(record.sessionId) started while the plugin at \(record.pluginRoot) couldn't "
          + "be read (\(reason)), so doctor can't tell whether the plugin changed since; a fresh "
          + "session records it")
      return check.findings
    }
    let root = record.pluginRoot
    let restart = "the plugin changed after this session started; start a fresh session"
    let loaded =
      "session \(record.sessionId) loaded version \(loadedVersion), tree "
      + loadedHash
    switch recorded.current {
    case .tree(let version, let hash) where hash != loadedHash:
      check.fail(
        pluginChangedRuleID, root,
        "\(restart) (\(loaded); \(root) now holds version \(version), tree \(hash))")
    case .tree: break
    case .rootMissing:
      check.fail(pluginChangedRuleID, root, "\(restart) (\(loaded); \(root) no longer exists)")
    case .unreadable(let reason):
      check.fail(
        pluginChangedRuleID, root, "\(restart) (\(loaded); \(root) can't be hashed: \(reason))")
    }
    return check.findings
  }

  /// A preset that drives changed screens, or a declared scenario, means `sim up` will run here.
  static func runsSimulatorQA(_ config: Config) -> Bool {
    !config.scenarios.isEmpty || config.buildPresets.values.contains { $0.simQA == .changed }
  }

  fileprivate static func gibibytes(_ bytes: Int64) -> String {
    String(bytes / (1024 * 1024 * 1024))
  }
}

private struct DoctorJudgement {
  var findings: [Finding] = []
  var blocked = false

  var result: DoctorResult {
    let verdict: Verdict =
      findings.contains { $0.severity.failsGate } ? .red : blocked ? .blocked : .green
    return DoctorResult(verdict: verdict, findings: findings)
  }

  mutating func block(_ rule: String, _ file: String, _ message: String) {
    blocked = true
    append(rule, .minor, file, message)
  }

  mutating func disk(_ freeBytes: Int64?) {
    switch freeBytes {
    case nil: block(Doctor.diskRuleID, ".", "free disk space could not be read")
    case let free? where free < Doctor.minimumFreeBytes:
      block(
        Doctor.diskRuleID, ".",
        "\(Doctor.gibibytes(free)) GiB free, below the \(Doctor.gibibytes(Doctor.minimumFreeBytes)) "
          + "GiB a simulator run needs; run `swiftgate gc` or free space")
    default: break
    }
  }

  /// `required` makes a missing or unpinned CLI BLOCKED; otherwise it is a nit.
  mutating func agentDevice(installed: String?, pin: ToolPin, required: Bool) {
    let found = installed?.trimmingCharacters(in: .whitespacesAndNewlines)
    if found == pin.version { return }
    let problem =
      switch found {
      case nil, "": "agent-device could not be run (is it installed and on PATH?)"
      case let version?: "agent-device \(version) is installed but the harness pins \(pin.version)"
      }
    let fix = "install the pin with `\(pin.installCommand)`"
    if required {
      block(
        Doctor.agentDeviceRuleID, Config.fileName,
        "\(problem); simulator QA drives it, so `sim up` would stop here. \(fix)")
    } else {
      warn(
        Doctor.agentDeviceRuleID, .nit,
        "\(problem); nothing here runs simulator QA yet, but it will need it: \(fix)")
    }
  }

  mutating func fail(_ rule: String, _ file: String, _ message: String) {
    append(rule, .major, file, message)
  }

  mutating func warn(_ rule: String, _ severity: Severity, _ message: String) {
    append(rule, severity, ".", message)
  }

  private mutating func append(
    _ rule: String, _ severity: Severity, _ file: String, _ message: String
  ) {
    // Rule ids, files and messages are never empty, so the report contract cannot reject these.
    if let finding = try? Finding(
      ruleID: rule, severity: severity, file: file, line: nil, message: message,
      failureScenario: nil)
    {
      findings.append(finding)
    }
  }
}

/// `Package.resolved` (versions 2 and 3).
public enum ResolvedPins {
  private struct File: Decodable { let pins: [Pin] }

  private struct Pin: Decodable, Hashable {
    struct State: Decodable, Hashable {
      let branch: String?
      let revision: String?
      let version: String?
    }
    let identity: String
    let kind: String?
    let location: String?
    let state: State
  }

  /// Identity → version for pins resolved to a version.
  public static func parse(_ data: Data) throws(PackageManifestError) -> [String: String] {
    var versions: [String: String] = [:]
    for pin in try pins(data) {
      if let version = pin.state.version { versions[pin.identity] = version }
    }
    return versions
  }

  /// Whether `after` pins a package that `before` didn't pin at exactly that place and revision. A
  /// pin that is gone doesn't count: SwiftPM drops one the package's own graph doesn't use, and a
  /// package it does use comes back as a pin. Neither does the `originHash`, which names the
  /// manifests a resolve started from, not what it resolved. `true` when either can't be read.
  public static func moved(from before: Data, to after: Data) -> Bool {
    guard let before = try? pins(before), let after = try? pins(after) else { return true }
    return !Set(after).isSubset(of: before)
  }

  private static func pins(_ data: Data) throws(PackageManifestError) -> [Pin] {
    do {
      return try JSONDecoder().decode(File.self, from: data).pins
    } catch {
      throw .malformedDescription("Package.resolved: \(error)")
    }
  }
}
