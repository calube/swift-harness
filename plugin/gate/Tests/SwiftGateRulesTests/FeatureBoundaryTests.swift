import Foundation
import SwiftGateDomain
import SwiftGateRules
import Testing

@Suite("Feature boundaries in swiftgate arch")
struct FeatureBoundaryTests {
  private static func run(_ text: String, path: String = "App/Feed.swift") throws -> RuleRunResult {
    try RuleEngine(rules: RuleCatalog.arch).run(
      [SourceInput(path: path, text: text)],
      context: RuleContext(scopes: ArchSourceRulesTests.scopes))
  }

  private static let view = #"""
    #if DEBUG
    import SwiftUI
    import ComposableArchitecture
    struct Panel: SwiftUI.View {
      @Dependency(\.clock) var clock
      @State private var path: [Int] = []
      let store = Store(initialState: Feed.State()) { Feed() }
      var body: some View {
        NavigationStack(path: $path) { Text("Feed") }
      }
    }
    #endif
    """#

  private static let reducer = #"""
    import ComposableArchitecture
    @Reducer struct Parent {
      enum Action { case feed(Feed.Action), view(View), result(Result) }
      var body: some ReducerOf<Self> {
        Reduce { state, event in
          switch event {
          case .feed(.view(.reload)): return .none
          case let .feed(.view(value)): return .none
          case .feed(.delegate(.done)), .feed, .view(.view(.reload)), .result(.view(.reload)):
            return .send(.feed(.view(.reload)))
          }
        }
      }
    }
    """#

  @Test("Debug views need explicit exceptions — catches a build flag masking view logic")
  func debugView() throws {
    let findings = try Self.run(Self.view).findings
    #expect(
      findings.map(\.ruleID) == ["arch.view-dependency", "arch.view-store", "arch.view-navigation"])
    #expect(findings.compactMap(\.line) == [5, 7, 9])
    #expect(findings.map(\.severity) == [.major, .major, .minor])
    #expect(try Self.run(Self.view, path: "Tests/FeedCoreTests/Panel.swift").findings.isEmpty)
  }

  @Test(
    "Only a view's own operations count — catches matching preview, entry, helper and lookalike code"
  )
  func viewOwnership() throws {
    let result = try Self.run(
      #"""
      import SwiftUI
      import ComposableArchitecture
      @main struct Entry: App {
        let store = Store(initialState: Feed.State()) { Feed() }
      }
      #Preview { Panel(store: Store(initialState: Feed.State()) { Feed() }) }
      struct Host: PreviewProvider {
        static var previews: some View { Panel(store: Store(initialState: Feed.State()) { Feed() }) }
      }
      struct Panel: View {
        struct Helper { @Dependency(\.clock) var clock }
        let other = Cache.Store(initialState: 0)
        let note = "Store(initialState:)"
        @Other.Dependency var value
        #Preview { Panel(store: Store(initialState: Feed.State()) { Feed() }) }
        var body: some View {
          Panel(store: ComposableArchitecture.Store.init(initialState: Feed.State()) { Feed() })
        }
      }
      """#)
    #expect(result.findings.map(\.ruleID) == ["arch.view-store"])
    #expect(result.findings.compactMap(\.line) == [17])
  }

  @Test("A nested Store shadows only unqualified construction — catches blocking a local cache")
  func nestedStore() throws {
    let result = try Self.run(
      """
      import SwiftUI
      import ComposableArchitecture
      struct Panel: View {
        struct Store { let initialState: Int }
        let cache = Store(initialState: 0)
        let typed: Store = .init(initialState: 0)
        let store = ComposableArchitecture.Store(initialState: Feed.State()) { Feed() }
        var body: some View { Text("Feed") }
      }
      """)
    #expect(result.findings.map(\.ruleID) == ["arch.view-store"])
    #expect(result.findings.compactMap(\.line) == [7])
  }

  @Test("A file-private Store shadows both initializer forms — catches blocking local caches")
  func filePrivateStore() throws {
    let result = try Self.run(
      """
      import SwiftUI
      import ComposableArchitecture
      private struct Store { let initialState: Int }
      struct Panel: View {
        private let cache = Store(initialState: 0)
        private let typed: Store = .init(initialState: 0)
        let store = ComposableArchitecture.Store(initialState: Feed.State()) { Feed() }
        let live: ComposableArchitecture.Store<Feed.State, Feed.Action> =
          .init(initialState: Feed.State()) { Feed() }
        var body: some View { Text("Feed") }
      }
      """)
    #expect(result.findings.map(\.ruleID) == ["arch.view-store", "arch.view-store"])
    #expect(result.findings.compactMap(\.line) == [7, 9])
  }

  @Test(
    "Only visible declarations shadow Store — catches blocking sibling and function-local types")
  func lexicalStore() throws {
    let result = try Self.run(
      """
      import SwiftUI
      import ComposableArchitecture
      enum Feature {
        struct Panel: View {
          let cache = Store(initialState: 0)
          let typed: Store = .init(initialState: 0)
          let live = ComposableArchitecture.Store(initialState: Feed.State()) { Feed() }
        }
        struct Store { let initialState: Int }
      }
      struct Other: View {
        func make() {
          struct Store { let initialState: Int }
          let _ = Store(initialState: 0)
          let _: Store = .init(initialState: 0)
          let _: ComposableArchitecture.Store<Feed.State, Feed.Action> =
            .init(initialState: Feed.State()) { Feed() }
        }
        let live = Store(initialState: Feed.State()) { Feed() }
      }
      """)
    #expect(result.findings.compactMap(\.line) == [7, 17, 19])
    #expect(Set(result.findings.map(\.ruleID)) == ["arch.view-store"])
  }

  @Test("Local view and wrapper names stay local — catches treating a shadowed name as an import")
  func lexicalViewAndDependency() throws {
    let result = try Self.run(
      #"""
      import SwiftUI
      import ComposableArchitecture
      @propertyWrapper struct Dependency { var wrappedValue: Int }
      enum Tools {
        protocol View {}
        struct Inspector: View {
          @Dependencies.Dependency(\.date) var date
          let store = Store(initialState: Feed.State()) { Feed() }
        }
        struct Live: SwiftUI.View {
          @Dependency var count = 0
          @ComposableArchitecture.Dependency(\.date) var date
          let store = Store(initialState: Feed.State()) { Feed() }
        }
      }
      struct Outside: View {
        @Dependencies.Dependency(\.date) var date
      }
      """#)
    #expect(result.findings.compactMap(\.line) == [12, 13, 17])
    #expect(
      result.findings.map(\.ruleID) == [
        "arch.view-dependency", "arch.view-store", "arch.view-dependency",
      ])
  }

  @Test("Preview hosts may construct stores — catches stopping at the host before its preview")
  func previewHosts() throws {
    let result = try Self.run(
      """
      import SwiftUI
      import ComposableArchitecture
      #Preview {
        struct PreviewContent: View {
          let store = Store(initialState: Feed.State()) { Feed() }
        }
        return PreviewContent()
      }
      struct Panel: View, SwiftUI.PreviewProvider {
        static var previews: some View {
          struct Host: View {
            let store = Store(initialState: Feed.State()) { Feed() }
          }
          return Host()
        }
        var body: some View {
          struct Host: View {
            let store = Store(initialState: Feed.State()) { Feed() }
          }
          return Host()
        }
      }
      """)
    #expect(result.findings.compactMap(\.line) == [18])
    #expect(result.findings.map(\.ruleID) == ["arch.view-store"])
  }

  @Test("A binding parameter hides only the bare projection — catches a sheet on a caller's flag")
  func bindingParameter() throws {
    let result = try Self.run(
      """
      import SwiftUI
      struct Panel: View {
        @State var show = false
        func overlay(@Binding _ show: Bool) -> some View {
          Text("Feed")
            .sheet(isPresented: $show) {}
            .sheet(isPresented: self.$show) {}
        }
        var body: some View { Text("Feed").sheet(isPresented: $show) {} }
      }
      """)
    #expect(result.findings.compactMap(\.line) == [7, 9])
    #expect(result.findings.map(\.severity) == [.minor, .minor])
  }

  @Test("TCA ActionOf can name its module — catches missing a qualified child action")
  func qualifiedChild() throws {
    let qualified = Self.reducer.replacingOccurrences(
      of: "Feed.Action", with: "ComposableArchitecture.ActionOf<Feed>")
    let unrelated = qualified.replacingOccurrences(
      of: "ComposableArchitecture.ActionOf", with: "Other.ActionOf")
    #expect(try Self.run(qualified).findings.compactMap(\.line) == [7, 8])
    #expect(try Self.run(unrelated).findings.isEmpty)
  }

  @Test("Only the preview witness is exempt — catches ignoring a provider's production body")
  func previewWitness() throws {
    let result = try Self.run(
      """
      import SwiftUI
      import ComposableArchitecture
      struct Panel: View, PreviewProvider {
        static var previews: some View {
          FeedView(store: Store(initialState: Feed.State()) { Feed() })
        }
        var body: some View {
          FeedView(store: Store(initialState: Feed.State()) { Feed() })
        }
      }
      struct LivePanel: View {
        static var previews: some View {
          FeedView(store: Store(initialState: Feed.State()) { Feed() })
        }
        var body: some View { Self.previews }
      }
      """)
    #expect(result.findings.map(\.ruleID) == ["arch.view-store", "arch.view-store"])
    #expect(result.findings.compactMap(\.line) == [8, 13])
  }

  @Test("Contextual initializers use their own binding type — catches missing a typed TCA store")
  func typedStore() throws {
    let result = try Self.run(
      """
      import SwiftUI
      import ComposableArchitecture
      struct Panel: View {
        let cache: Cache.Store = .init(initialState: 0)
        let other: Cache = .init(initialState: 0)
        let store: ComposableArchitecture.Store<Feed.State, Feed.Action> =
          .init(initialState: Feed.State()) { Feed() }
        let live: Store<Feed.State, Feed.Action> = .init(initialState: Feed.State()) { Feed() }
        var body: some View { Text("Feed") }
      }
      """)
    #expect(result.findings.map(\.ruleID) == ["arch.view-store", "arch.view-store"])
    #expect(result.findings.compactMap(\.line) == [7, 8])
  }

  @Test("Only SwiftUI views own these boundaries — catches unrelated View protocols in TCA files")
  func unrelatedView() throws {
    let result = try Self.run(
      #"""
      import ComposableArchitecture
      import SwiftUI
      protocol View {}
      struct Inspector: View {
        @Dependency(\.date) var date
        let store = Store(initialState: Feed.State()) { Feed() }
      }
      struct FeedView: SwiftUI.View {
        @Dependencies.Dependency(\.date) var date
      }
      """#)
    #expect(result.findings.map(\.ruleID) == ["arch.view-dependency"])
    #expect(result.findings.compactMap(\.line) == [9])
  }

  @Test(
    "Only direct bindings to the same view's state count — catches confusing scoped stores or bindings with local navigation"
  )
  func navigation() throws {
    let result = try Self.run(
      #"""
      import SwiftUI
      struct Other: View { @State var path = [Int]() }
      struct Panel: View {
        @Binding var path: [Int]
        @SwiftUI.State private var flag = false
        @State var selection: Item?
        var body: some View {
          NavigationStack(path: $path) { Text("Feed") }
            .sheet(item: $selection) { _ in EmptyView() }
            .alert("Retry", isPresented: self.$flag) {}
            .popover(isPresented: $flag) {}
            .navigationDestination(isPresented: $flag) {}
            .sheet(item: $store.scope(\.selection, action: \.selection)) {}
            .sheet(isPresented: $other.flag) {}
        }
      }
      """#)
    #expect(result.findings.compactMap(\.line) == [9, 10, 11, 12])
    #expect(Set(result.findings.map(\.ruleID)) == ["arch.view-navigation"])
  }

  @Test(
    "Only a reducer switching on its child action gets a note — catches flagging delegates, sends and unrelated switches"
  )
  func childActions() throws {
    let findings = try Self.run(Self.reducer).findings
    #expect(findings.map(\.ruleID) == ["arch.child-view-action", "arch.child-view-action"])
    #expect(findings.compactMap(\.line) == [7, 8])
    #expect(findings.map(\.severity) == [.minor, .minor])
    let unrelated = Self.reducer.replacingOccurrences(of: "switch event", with: "switch state")
    #expect(try Self.run(unrelated).findings.isEmpty)
  }

  @Test(
    "Each boundary needs a reason on the finding line — catches ignored or overbroad waivers",
    arguments: [
      "arch.view-dependency", "arch.view-store", "arch.view-navigation", "arch.child-view-action",
    ])
  func waivers(id: String) throws {
    let source = id == "arch.child-view-action" ? Self.reducer : Self.view
    let initial = try Self.run(source)
    let line = try #require(initial.findings.first { $0.ruleID == id }?.line)
    var lines = source.split(separator: "\n").map(String.init)
    lines[line - 1] += " // swiftgate:allow \(id)"
    let bare = try Self.run(lines.joined(separator: "\n"))
    #expect(bare.findings.contains { $0.ruleID == RuleEngine.allowMissingReasonRuleID })
    #expect(bare.findings.contains { $0.ruleID == id && $0.line == line })
    lines[line - 1] += " — isolated diagnostics panel"
    let waived = try Self.run(lines.joined(separator: "\n"))
    #expect(waived.allowances.map(\.ruleID) == [id])
    #expect(waived.findings == initial.findings.filter { $0.line != line })
  }
}
