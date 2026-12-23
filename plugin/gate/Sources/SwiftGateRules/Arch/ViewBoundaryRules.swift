import SwiftSyntax

enum ViewBoundaryRules {
  static let dependency = SyntaxLintRule(
    id: "arch.view-dependency", summary: "a view reads a dependency",
    scope: LintScopes.productionFiles
  ) { unit, index, _ in
    guard
      index.imports.contains(where: {
        ["Dependencies", "ComposableArchitecture"].contains($0.path.first?.name.text)
      })
    else { return [] }
    return index.attributes.compactMap { attribute in
      guard
        ["Dependency", "Dependencies.Dependency", "ComposableArchitecture.Dependency"]
          .contains(attribute.attributeName.trimmedDescription),
        enclosingView(attribute, in: unit) != nil
      else { return nil }
      return unit.violation(
        atStartOf: attribute,
        message: "Read @Dependency in the reducer and send an action from the view.")
    }
  }

  static let store = SyntaxLintRule(
    id: "arch.view-store", summary: "a view constructs a TCA store",
    scope: LintScopes.productionFiles
  ) { unit, index, _ in
    guard index.imports.contains(where: { $0.path.first?.name.text == "ComposableArchitecture" })
    else { return [] }
    return index.calls.compactMap { call in
      guard call.arguments.first?.label?.text == "initialState", call.constructs("Store"),
        enclosingView(call, in: unit) != nil
      else { return nil }
      return unit.violation(
        atStartOf: call.calledExpression,
        message:
          "Pass a store into the view or scope a parent store. Create the root store in the app entry point."
      )
    }
  }

  /// Stop at the innermost type. App entry points, preview providers and nested helpers do
  /// not acquire a surrounding view's conformance.
  static func enclosingView(_ node: some SyntaxProtocol, in unit: SourceUnit) -> (
    any DeclGroupSyntax
  )? {
    var ancestor = node.parent
    while let current = ancestor {
      if current.as(MacroExpansionExprSyntax.self)?.macroName.text == "Preview"
        || current.as(MacroExpansionDeclSyntax.self)?.macroName.text == "Preview"
      {
        return nil
      }
      if let type = current.asProtocol(DeclGroupSyntax.self) {
        let isView = type.inheritanceClause?.inheritedTypes.contains {
          switch $0.type.trimmedDescription {
          case "SwiftUI.View": return true
          case "View":
            return unit.syntaxIndex.imports.contains { $0.path.first?.name.text == "SwiftUI" }
              && !unit.tree.statements.contains {
                $0.item.as(ProtocolDeclSyntax.self)?.name.text == "View"
              }
          default: return false
          }
        }
        return isView == true ? type : nil
      }
      ancestor = current.parent
    }
    return nil
  }
}

struct ViewNavigationRule: FileRule {
  let descriptor = RuleDescriptor(
    id: "arch.view-navigation", severity: .minor,
    summary: "navigation bound to the view's own @State")
  let scope = LintScopes.productionFiles

  func check(_ unit: SourceUnit, context: RuleContext) -> [RuleViolation] {
    unit.syntaxIndex.calls.compactMap { call in
      guard let argument = navigationBinding(call),
        let name = projectedProperty(argument.expression),
        let view = ViewBoundaryRules.enclosingView(call, in: unit),
        view.memberBlock.members.contains(where: { declaresState($0, named: name) })
      else { return nil }
      return unit.violation(
        atStartOf: argument.expression,
        message:
          "Navigation uses local @State '\(name)'. Consider StackState or @Presents in the reducer."
      )
    }
  }

  private func navigationBinding(_ call: FunctionCallExprSyntax) -> LabeledExprSyntax? {
    if call.calledName == "NavigationStack",
      call.calledMember == nil || call.callee?.base == "SwiftUI"
    {
      return call.arguments.first { $0.label?.text == "path" }
    }
    guard let method = call.calledMember?.declName.baseName.text,
      ["sheet", "alert", "popover", "navigationDestination"].contains(method)
    else { return nil }
    return call.arguments.first { $0.label?.text == "item" || $0.label?.text == "isPresented" }
  }

  private func projectedProperty(_ expression: ExprSyntax) -> String? {
    let reference: DeclReferenceExprSyntax?
    if let member = expression.as(MemberAccessExprSyntax.self) {
      guard member.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == "self" else {
        return nil
      }
      reference = member.declName
    } else {
      reference = expression.as(DeclReferenceExprSyntax.self)
    }
    guard let name = reference?.baseName.text, name.first == "$" else { return nil }
    return String(name.dropFirst())
  }

  private func declaresState(_ item: MemberBlockItemSyntax, named name: String) -> Bool {
    guard let variable = item.decl.as(VariableDeclSyntax.self),
      variable.attributes.contains(where: { element in
        guard let attribute = element.as(AttributeSyntax.self) else { return false }
        return ["State", "SwiftUI.State"].contains(attribute.attributeName.trimmedDescription)
      })
    else { return false }
    return variable.bindings.contains {
      $0.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == name
    }
  }
}
