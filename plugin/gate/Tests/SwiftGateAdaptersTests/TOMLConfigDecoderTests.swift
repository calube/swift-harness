import Foundation
import SwiftGateAdapters
import SwiftGateDomain
import Testing

@Suite("TOMLConfigDecoder")
struct TOMLConfigDecoderTests {
  let decoder = TOMLConfigDecoder()

  static let minimal = """
    schema = 1
    xcode = "26.2"
    app_scheme = "App"
    packages = ["Packages/*"]

    [simulator]
    device = "iPhone 17"
    os = "26.2"

    """

  func issues(_ toml: String) -> [ConfigIssue] {
    do {
      _ = try decoder.decode(toml)
      return []
    } catch {
      guard case .invalid(let validation) = error else { return [] }
      return validation.issues
    }
  }

  @Test("full valid config decodes every section — catches a key silently dropped by decoding")
  func fullValidConfig() throws {
    let config = try decoder.decode(
      """
      schema = 1
      xcode = "26.2"
      app_scheme = "App"
      packages = ["Packages/*", "Engine"]

      [simulator]
      device = "iPhone 17"
      os = "26.2"
      max_concurrent = 3

      [pyramid]
      diff_coverage_min = 0.85
      max_flows = 2

      [[flows]]
      name = "checkout"
      reason = "revenue-critical; crosses 3 features"

      [[flows]]
      name = "onboarding"
      reason = "first-run gate"

      [mutation]
      max_mutants = 40
      max_workers = 2

      [budgets]
      t0 = 4
      t1 = 45
      t2 = 300
      stop_hook = 80

      [[modules]]
      name = "GameEngine"
      kind = "engine"
      reason = "60Hz fixed-timestep simulation; per-frame store overhead unjustified"

      [clients]
      vendor_modules = ["DatadogRUM", "FirebaseAnalytics"]

      [[modules]]
      name = "HealthCore"
      host_testable = false
      reason = "HealthKit types in public API; tests run on simulator"

      [judge]
      backend = "claude"
      model = "opus"
      advisory_threshold = 0.6
      block_threshold = 0.9
      """)

    let expected = try Config(
      xcode: "26.2", appScheme: "App", packages: ["Packages/*", "Engine"],
      simulator: SimulatorConfig(device: "iPhone 17", os: "26.2", maxConcurrent: 3),
      pyramid: PyramidConfig(diffCoverageMin: 0.85, maxFlows: 2),
      flows: [
        Flow(name: "checkout", reason: "revenue-critical; crosses 3 features"),
        Flow(name: "onboarding", reason: "first-run gate"),
      ],
      mutation: MutationConfig(maxMutants: 40, maxWorkers: 2),
      budgets: Budgets(
        t0: .seconds(4), t1: .seconds(45), t2: .seconds(300), t3: nil, stopHook: .seconds(80)),
      clients: ClientsConfig(vendorModules: ["DatadogRUM", "FirebaseAnalytics"]),
      modules: [
        ModuleOverride(
          name: "GameEngine", kind: .engine,
          reason: "60Hz fixed-timestep simulation; per-frame store overhead unjustified"),
        ModuleOverride(
          name: "HealthCore", hostTestable: false,
          reason: "HealthKit types in public API; tests run on simulator"),
      ],
      judge: .enabled(
        backend: .claude, thresholds: JudgeThresholds(advisory: 0.6, block: 0.9), model: "opus"))
    #expect(config == expected)
    #expect(config.kind(ofModule: "GameEngine") == .engine)
    #expect(config.kind(ofModule: "Checkout") == .feature)
    #expect(!config.isHostTestable(module: "HealthCore"))
  }

  @Test(
    "omitted optional sections take documented defaults — catches a missing section disabling a rule"
  )
  func defaults() throws {
    let config = try decoder.decode(Self.minimal)
    #expect(config.simulator.maxConcurrent == 2)
    #expect(config.pyramid == PyramidConfig(diffCoverageMin: 0.90, maxFlows: 10))
    #expect(config.mutation.maxMutants == 30)
    #expect(config.mutation.maxWorkers == nil)
    #expect(config.budgets == Budgets(t0: .seconds(5), t1: .seconds(60), stopHook: .seconds(90)))
    #expect(config.flows.isEmpty && config.modules.isEmpty)
    #expect(config.judge == .disabled)
  }

  @Test("unknown keys at every level are errors — catches a typo like max_flow silently ignored")
  func unknownKeys() {
    let found = issues(
      Self.minimal + """
        max_flow = 3
        [pyramid]
        max_flow = 3
        [[modules]]
        name = "X"
        knd = "engine"
        """)
    #expect(
      found == [
        .unknownKey(path: "simulator.max_flow"),
        .unknownKey(path: "pyramid.max_flow"),
        .unknownKey(path: "modules[0].knd"),
      ])
  }

  @Test("unknown module kind is an error — catches kind = \"engin\" falling back to feature")
  func unknownKind() {
    let found = issues(
      Self.minimal + """
        [[modules]]
        name = "Physics"
        kind = "engin"
        reason = "fixed timestep"
        """)
    #expect(found == [.unknownModuleKind(path: "modules[0].kind", value: "engin")])
  }

  @Test("non-default kind without reason is an error — catches undeclared escapes from TCA")
  func nonDefaultKindWithoutReason() {
    let found = issues(
      Self.minimal + """
        [[modules]]
        name = "Renderer"
        kind = "render"
        [[modules]]
        name = "Shared"
        kind = "library"
        reason = "   "
        """)
    #expect(
      found == [
        .missingReason(
          path: "modules[0].reason", module: "Renderer", rule: .nonDefaultKind(.render)),
        .missingReason(
          path: "modules[1].reason", module: "Shared", rule: .nonDefaultKind(.library)),
      ])
  }

  @Test(
    "kind = \"test-support\" with a reason decodes to the test-support kind — catches test-double modules forced to pose as libraries"
  )
  func testSupportKind() throws {
    let config = try decoder.decode(
      Self.minimal + """
        [[modules]]
        name = "FeedClientTestSupport"
        kind = "test-support"
        reason = "fakes shared by feed tests"
        """)
    #expect(config.module(named: "FeedClientTestSupport")?.kind == .testSupport)
  }

  @Test(
    "kind = \"test-support\" without a reason is an error — catches modules leaving T1 coverage undeclared"
  )
  func testSupportKindWithoutReason() {
    let found = issues(
      Self.minimal + """
        [[modules]]
        name = "FeedClientTestSupport"
        kind = "test-support"
        """)
    #expect(
      found == [
        .missingReason(
          path: "modules[0].reason", module: "FeedClientTestSupport",
          rule: .nonDefaultKind(.testSupport))
      ])
  }

  @Test("host_testable = false without reason is an error — catches logic silently moved off T1")
  func notHostTestableWithoutReason() {
    let found = issues(
      Self.minimal + """
        [[modules]]
        name = "HealthCore"
        host_testable = false
        """)
    #expect(
      found == [
        .missingReason(path: "modules[0].reason", module: "HealthCore", rule: .notHostTestable)
      ])
  }

  @Test("more flows than max_flows is an error — catches the T3 closed list growing unchecked")
  func tooManyFlows() {
    let found = issues(
      Self.minimal + """
        [pyramid]
        max_flows = 1
        [[flows]]
        name = "checkout"
        reason = "revenue"
        [[flows]]
        name = "login"
        reason = "auth"
        """)
    #expect(found == [.tooManyFlows(count: 2, max: 1)])
  }

  @Test("every problem is reported at once — catches fix-one-rerun-find-the-next loops")
  func reportsAllIssues() {
    let found = issues(
      """
      schema = 2
      app_scheme = 7
      packages = ["Packages/*"]
      bogus = true

      [simulator]
      device = "iPhone 17"
      os = "26.2"
      max_concurrent = 0

      [pyramid]
      diff_coverage_min = 1.5

      [[modules]]
      name = "A"
      kind = "nope"

      [[modules]]
      name = "A"
      host_testable = "no"

      [judge]
      backend = "claude"
      advisory_threshold = 0.9
      block_threshold = 0.5
      """)
    #expect(
      found == [
        .unknownKey(path: "bogus"),
        .unsupportedSchema(found: 2),
        .missingKey(path: "xcode"),
        .wrongType(path: "app_scheme", expected: "string", found: "integer"),
        .unknownModuleKind(path: "modules[0].kind", value: "nope"),
        .wrongType(path: "modules[1].host_testable", expected: "boolean", found: "string"),
        .outOfRange(path: "simulator.max_concurrent", value: "0", allowed: ">= 1"),
        .outOfRange(path: "pyramid.diff_coverage_min", value: "1.5", allowed: "0...1"),
        .duplicateName(path: "modules[1].name", name: "A"),
        .judgeThresholdsInverted(advisory: 0.9, block: 0.5),
      ])
  }

  @Test(
    "simctl_timeout_seconds sets the simctl deadline inside 30...1800 and is an error outside it — catches a loaded machine stuck on a 60 s deadline, or a zero deadline that fails every call"
  )
  func simctlTimeoutRange() throws {
    func simulator(_ seconds: Int) -> String {
      Self.minimal.replacingOccurrences(
        of: "os = \"26.2\"\n", with: "os = \"26.2\"\nsimctl_timeout_seconds = \(seconds)\n")
    }
    #expect(try decoder.decode(Self.minimal).simulator.simctlTimeoutSeconds == 180)
    for accepted in [30, 600, 1800] {
      #expect(try decoder.decode(simulator(accepted)).simulator.simctlTimeoutSeconds == accepted)
    }
    for rejected in [0, 29, 1801] {
      #expect(
        issues(simulator(rejected)) == [
          .outOfRange(
            path: "simulator.simctl_timeout_seconds", value: "\(rejected)", allowed: "30...1800")
        ])
    }
  }

  @Test(
    "max_workers below one is an error — catches a config that would run mutants with no worker"
  )
  func maxWorkersRange() {
    let found = issues(
      Self.minimal + """
        [mutation]
        max_workers = 0
        """)
    #expect(found == [.outOfRange(path: "mutation.max_workers", value: "0", allowed: ">= 1")])
  }

  @Test(
    "a judge table with only backend, model and send_to decodes with thresholds 0.6 and 0.9 — catches a working judge config rejected for omitting the template's thresholds"
  )
  func judgeThresholdsDefault() throws {
    let config = try decoder.decode(
      Self.minimal + """
        [judge]
        backend = "jev"
        model = "jev-1.13.0"
        send_to = "api.typesafe.ai"
        """)
    #expect(
      config.judge
        == .enabled(
          backend: .jev, thresholds: JudgeThresholds(advisory: 0.6, block: 0.9),
          model: "jev-1.13.0"))
  }

  @Test(
    "an explicit threshold wins over its default, each key on its own — catches a default overwriting the value a person set"
  )
  func judgeExplicitThresholdWins() throws {
    let advisoryOnly = try decoder.decode(
      Self.minimal + "[judge]\nbackend = \"claude\"\nadvisory_threshold = 0.3\n")
    #expect(
      advisoryOnly.judge
        == .enabled(backend: .claude, thresholds: JudgeThresholds(advisory: 0.3, block: 0.9)))
    let blockOnly = try decoder.decode(
      Self.minimal + "[judge]\nbackend = \"claude\"\nblock_threshold = 0.95\n")
    #expect(
      blockOnly.judge
        == .enabled(backend: .claude, thresholds: JudgeThresholds(advisory: 0.6, block: 0.95)))
  }

  @Test(
    "an out-of-range or mistyped threshold still fails naming its key — catches a bad value silently replaced by the default"
  )
  func judgeBadThresholdStillFails() {
    #expect(
      issues(Self.minimal + "[judge]\nbackend = \"claude\"\nblock_threshold = 1.5\n") == [
        .outOfRange(path: "judge.block_threshold", value: "1.5", allowed: "0...1")
      ])
    #expect(
      issues(Self.minimal + "[judge]\nbackend = \"claude\"\nadvisory_threshold = \"high\"\n")
        == [.wrongType(path: "judge.advisory_threshold", expected: "number", found: "string")])
    #expect(
      issues(Self.minimal + "[judge]\nbackend = \"claude\"\nadvisory_threshold = 0.95\n") == [
        .judgeThresholdsInverted(advisory: 0.95, block: 0.9)
      ])
  }

  @Test("unknown judge backend is an error — catches test source sent to an unintended service")
  func unknownJudgeBackend() {
    let found = issues(
      Self.minimal + """
        [judge]
        backend = "gpt"
        advisory_threshold = 0.5
        block_threshold = 0.9
        """)
    #expect(found == [.unknownJudgeBackend(path: "judge.backend", value: "gpt")])
  }

  static func judge(_ lines: String...) -> String {
    minimal + "[judge]\nadvisory_threshold = 0.6\nblock_threshold = 0.9\n"
      + lines.joined(separator: "\n") + "\n"
  }

  @Test(
    "backend jev with no send_to fails naming judge.send_to and the line to add — catches a copied backend line sending code to a new host"
  )
  func jevNeedsSendTo() {
    let found = issues(Self.judge("backend = \"jev\""))

    #expect(
      found == [.judgeHostNotNamed(path: "judge.send_to", backend: .jev, host: "api.typesafe.ai")])
    #expect(found.first?.description.contains("add send_to = \"api.typesafe.ai\"") == true)
  }

  @Test(
    "backend jev with send_to naming any other host fails with the allowed host — catches a lookalike host passing a prefix, suffix or case-folded match"
  )
  func jevRejectsLookalikeHosts() {
    for host in [
      "api.typesafe.ai.example.com", "https://api.typesafe.ai", "API.typesafe.ai", "typesafe.ai",
      "api.typesafe.ai ", "evil-api.typesafe.ai",
    ] {
      let found = issues(Self.judge("backend = \"jev\"", "send_to = \"\(host)\""))
      #expect(
        found == [
          .judgeHostMismatch(
            path: "judge.send_to", value: host, backend: .jev, host: "api.typesafe.ai")
        ], "\(host)")
      #expect(found.first?.description.contains("(allowed: \"api.typesafe.ai\")") == true)
    }
  }

  @Test(
    "send_to with backend claude or none fails — catches a send_to key that silently means nothing"
  )
  func sendToWithoutJev() {
    #expect(
      issues(Self.judge("backend = \"claude\"", "send_to = \"api.typesafe.ai\""))
        == [.judgeHostUnused(path: "judge.send_to", backend: .claude)])
    #expect(
      issues(Self.judge("backend = \"none\"", "send_to = \"api.typesafe.ai\""))
        == [.judgeHostUnused(path: "judge.send_to", backend: nil)])
    for backend: JudgeBackend? in [.claude, nil] {
      let message = ConfigIssue.judgeHostUnused(path: "judge.send_to", backend: backend).description
      #expect(message.hasPrefix("judge.send_to: "))
      #expect(message.contains("remove"))
    }
  }

  @Test(
    "a send_to of the wrong type or beside an unknown backend reports only that first problem — catches one mistake reported twice"
  )
  func sendToReportsOnce() {
    #expect(
      issues(Self.judge("backend = \"jev\"", "send_to = 1"))
        == [.wrongType(path: "judge.send_to", expected: "string", found: "integer")])
    #expect(
      issues(Self.judge("backend = \"gpt\"", "send_to = \"api.typesafe.ai\""))
        == [.unknownJudgeBackend(path: "judge.backend", value: "gpt")])
  }

  @Test(
    "a jev model alias fails naming the alias and the default pin, and a versioned id passes — catches thresholds tuned on one model applied to another"
  )
  func jevModelMustBePinned() throws {
    for alias in ["jev-latest", "jev-preview", "jev", "jev-1", "jev-1.13.x", ""] {
      let found = issues(
        Self.judge("backend = \"jev\"", "send_to = \"api.typesafe.ai\"", "model = \"\(alias)\""))
      #expect(
        found == [
          .judgeModelNotPinned(path: "judge.model", value: alias, backend: .jev, pin: "jev-1.13.0")
        ], "\(alias)")
      #expect(found.first?.description.contains("\"\(alias)\"") == true)
      #expect(found.first?.description.contains("\"jev-1.13.0\"") == true)
    }
    let pinned = try decoder.decode(
      Self.judge("backend = \"jev\"", "send_to = \"api.typesafe.ai\"", "model = \"jev-1.12.0\""))
    #expect(
      pinned.judge
        == .enabled(
          backend: .jev, thresholds: JudgeThresholds(advisory: 0.6, block: 0.9),
          model: "jev-1.12.0"))
    let claudeAlias = try decoder.decode(Self.judge("backend = \"claude\"", "model = \"sonnet\""))
    #expect(
      claudeAlias.judge
        == .enabled(
          backend: .claude, thresholds: JudgeThresholds(advisory: 0.6, block: 0.9),
          model: "sonnet"))
  }

  @Test(
    "a valid jev table decodes with no model, which resolves to the jev-1.13.0 pin — catches the opt-in rejecting its own correct form"
  )
  func validJevTable() throws {
    let config = try decoder.decode(
      Self.judge("backend = \"jev\"", "send_to = \"api.typesafe.ai\""))

    #expect(
      config.judge
        == .enabled(
          backend: .jev, thresholds: JudgeThresholds(advisory: 0.6, block: 0.9), model: nil))
    #expect(JudgeBackend.jev.pinnedModel == "jev-1.13.0")
  }

  @Test(
    "a credential-like key in [judge] fails naming TYPESAFE_API_KEY and never echoing the value — catches an API key committed in config"
  )
  func judgeRejectsSecrets() {
    let sentinel = "sk-sentinel-4f1c"
    for key in ["api_key", "TYPESAFE_API_KEY", "token", "secret", "password", "apiKey"] {
      let found = issues(
        Self.judge("backend = \"jev\"", "send_to = \"api.typesafe.ai\"", "\(key) = \"\(sentinel)\"")
      )
      #expect(found == [.judgeSecretInConfig(path: "judge.\(key)")], "\(key)")
      let message = found.map(\.description).joined()
      #expect(message.contains("TYPESAFE_API_KEY"), "\(key)")
      #expect(!message.contains(sentinel))
    }
    #expect(
      issues(Self.judge("backend = \"jev\"", "send_to = \"api.typesafe.ai\"", "host = \"x\""))
        == [.unknownKey(path: "judge.host")])
  }

  @Test("TOML syntax error reports line and column — catches a parse failure reported as valid")
  func syntaxError() {
    #expect {
      _ = try decoder.decode("schema = 1\nxcode = \n")
    } throws: { error in
      guard case .syntax(let line, _, _) = error as? ConfigLoadError else { return false }
      return line == 2
    }
  }

  @Test("date-time values are rejected by type, not crashed on — catches unsupported TOML types")
  func dateTimeValue() {
    let found = issues(
      Self.minimal.replacingOccurrences(of: "\"26.2\"\napp", with: "2026-01-01\napp"))
    #expect(found == [.wrongType(path: "xcode", expected: "string", found: "local date")])
  }

  @Test(
    "exclude lists repository-relative directories kept out of whole-repository checks — catches fixtures of deliberate violations gating the repository"
  )
  func exclude() throws {
    let config = try decoder.decode(
      #"exclude = ["gate/Fixtures", "examples"]"# + "\n" + Self.minimal)
    #expect(config.exclude == ["gate/Fixtures", "examples"])
    #expect(try decoder.decode(Self.minimal).exclude == [])
  }

  @Test(
    "an absolute or escaping exclude path is rejected — catches an exclude that silently matches nothing or everything"
  )
  func excludeMustBeRelative() {
    let found = issues(#"exclude = ["/abs", "../up", " "]"# + "\n" + Self.minimal)
    #expect(found.map(\.path) == ["exclude[0]", "exclude[1]", "exclude[2]"])
  }

  @Test(
    "[prove] production_paths names files and folders, matched whole by path component, and is empty by default — catches a contract folder claiming its longer-named neighbour, or one written without its slash matching nothing"
  )
  func proveProductionPaths() throws {
    let prove = try decoder.decode(
      Self.minimal + """
        [prove]
        production_paths = ["contracts/", "api/schema.json", "server/fixtures"]
        """
    ).prove

    #expect(prove.productionPaths == ["contracts/", "api/schema.json", "server/fixtures"])
    let paths = [
      "contracts/v1/user.json", "api/schema.json", "server/fixtures/a.json",
      "contracts-old/user.json", "api/schema.json.bak", "app/contracts/user.json",
    ]
    #expect(
      paths.filter(prove.isProductionPath) == [
        "contracts/v1/user.json", "api/schema.json", "server/fixtures/a.json",
      ])
    let unset = try decoder.decode(Self.minimal).prove
    #expect(unset.productionPaths == [])
    #expect(!unset.isProductionPath("contracts/v1/user.json"))
  }

  @Test(
    "an absolute, escaping, dotted or blank production path and an unknown [prove] key are errors naming the key — catches a path that silently matches nothing, so prove never reverts the contract"
  )
  func proveProductionPathsMustBeRelative() {
    let found = issues(
      Self.minimal + """
        [prove]
        production_paths = ["/abs", "../up", "./contracts", " "]
        production_path = "contracts"
        """)
    #expect(
      found.map(\.path) == [
        "prove.production_path", "prove.production_paths[0]", "prove.production_paths[1]",
        "prove.production_paths[2]", "prove.production_paths[3]",
      ])
  }

  @Test(
    "plan bounds out of range are errors — catches a zero wave width or inverted size bounds reaching the scheduler"
  )
  func planBoundsRange() {
    let found = issues(
      Self.minimal + """
        [plan]
        max_parallel = 0
        est_lines_min = 50
        est_lines_max = 40
        max_modules_per_task = 0
        max_tests_per_task = 0
        worker_pack_token_budget = 0
        """)
    #expect(
      found == [
        .outOfRange(path: "plan.max_parallel", value: "0", allowed: ">= 1"),
        .outOfRange(path: "plan.est_lines_max", value: "40", allowed: ">= plan.est_lines_min"),
        .outOfRange(path: "plan.max_modules_per_task", value: "0", allowed: ">= 1"),
        .outOfRange(path: "plan.max_tests_per_task", value: "0", allowed: ">= 1"),
        .outOfRange(path: "plan.worker_pack_token_budget", value: "0", allowed: ">= 1"),
      ])
  }

  @Test(
    "docs budgets and sentence ceiling below one are errors — catches a budget that would fail every doc or none"
  )
  func docsBudgetsRange() {
    let found = issues(
      Self.minimal + """
        [docs]
        sentence_ceiling = 0

        [docs.budgets]
        router = 0
        topic = 0
        design = 0
        agents_md_lines = 0

        [docs.budgets.sections]
        decision = 0
        """)
    #expect(
      found == [
        .outOfRange(path: "docs.sentence_ceiling", value: "0", allowed: ">= 1"),
        .outOfRange(path: "docs.budgets.router", value: "0", allowed: ">= 1"),
        .outOfRange(path: "docs.budgets.topic", value: "0", allowed: ">= 1"),
        .outOfRange(path: "docs.budgets.design", value: "0", allowed: ">= 1"),
        .outOfRange(path: "docs.budgets.agents_md_lines", value: "0", allowed: ">= 1"),
        .outOfRange(path: "docs.budgets.sections.decision", value: "0", allowed: ">= 1"),
      ])
  }
}
