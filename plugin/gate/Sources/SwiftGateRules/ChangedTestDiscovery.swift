import SwiftGateDomain
import SwiftSyntax

/// Finds the tests a change adds or edits: test functions whose declaration, attributes included,
/// spans an added line and isn't in the base word for word. Added lines alone don't prove an edit:
/// when a new test ends like the one above it, git starts the hunk inside the older test.
public enum ChangedTestDiscovery {
  /// - Parameters:
  ///   - target: the test target (module) `unit` belongs to.
  ///   - base: the file's text before the change; `nil` when the base has no such file.
  public static func tests(
    in unit: SourceUnit, target: String, added: AddedLines, base: String?
  ) -> [ChangedTest] {
    let touched = TestFunction.all(in: unit).filter { test in
      let lines = unit.lines(of: test.decl)
      return added.ranges.contains { $0.overlaps(lines) }
    }
    guard !touched.isEmpty else { return [] }
    let unchanged = base.map { declarations(in: $0, path: unit.path) } ?? []
    return touched.compactMap { test in
      guard !unchanged.contains(Declaration(test)) else { return nil }
      let lines = unit.lines(of: test.decl)
      switch test.framework {
      case .swiftTesting:
        return ChangedTest(
          framework: .swiftTesting, target: target, suites: suitePath(of: test.decl),
          function: signature(of: test.decl), file: unit.path, line: lines.lowerBound,
          lastLine: lines.upperBound, displayName: test.testAttribute.flatMap(displayName(of:)))
      case .xcTest:
        guard let type = test.enclosingType else { return nil }
        return ChangedTest(
          framework: .xcTest, target: target,
          suites: [String(type.split(separator: ".").last ?? Substring(type))],
          function: test.name, file: unit.path, line: lines.lowerBound,
          lastLine: lines.upperBound)
      }
    }
  }

  /// A test as its file writes it: where it's declared and its text, attributes included. The same
  /// text in another suite is another test.
  private struct Declaration: Hashable {
    let suites: [String]
    let text: String

    init(_ test: TestFunction) {
      suites = suitePath(of: test.decl)
      text = test.decl.trimmedDescription
    }
  }

  private static func declarations(in text: String, path: String) -> Set<Declaration> {
    let unit = SourceUnit(input: SourceInput(path: path, text: text), scope: nil)
    return Set(TestFunction.all(in: unit).map(Declaration.init))
  }

  /// Whether `unit` declares at least 1 test: a file emptied to its imports holds none, so no run
  /// can select anything from it.
  public static func declaresTests(in unit: SourceUnit) -> Bool {
    !TestFunction.all(in: unit).isEmpty
  }

  /// `name(label:_:)`, the form Swift Testing ids use.
  static func signature(of decl: FunctionDeclSyntax) -> String {
    let labels = decl.signature.parameterClause.parameters.map { "\($0.firstName.text):" }
    return "\(decl.name.text)(\(labels.joined()))"
  }

  /// Enclosing type names, outermost first; an extension contributes its extended type's
  /// components (`extension Outer.Inner` → `Outer`, `Inner`).
  static func suitePath(of decl: FunctionDeclSyntax) -> [String] {
    var path: [String] = []
    var node = decl.parent
    while let current = node {
      if current.is(FunctionDeclSyntax.self) || current.is(ClosureExprSyntax.self) { return [] }
      if let type = current.as(StructDeclSyntax.self) {
        path.insert(type.name.text, at: 0)
      } else if let type = current.as(ClassDeclSyntax.self) {
        path.insert(type.name.text, at: 0)
      } else if let type = current.as(EnumDeclSyntax.self) {
        path.insert(type.name.text, at: 0)
      } else if let type = current.as(ActorDeclSyntax.self) {
        path.insert(type.name.text, at: 0)
      } else if let type = current.as(ExtensionDeclSyntax.self) {
        path.insert(
          contentsOf: type.extendedType.trimmedDescription.split(separator: ".").map(String.init),
          at: 0)
      }
      node = current.parent
    }
    return path
  }

  /// The attribute's first unlabelled string literal: `@Test("name", …)`.
  static func displayName(of attribute: AttributeSyntax) -> String? {
    guard case .argumentList(let arguments) = attribute.arguments,
      let first = arguments.first, first.label == nil,
      let literal = first.expression.as(StringLiteralExprSyntax.self)
    else { return nil }
    return literal.segments.compactMap { $0.as(StringSegmentSyntax.self)?.content.text }.joined()
  }
}
