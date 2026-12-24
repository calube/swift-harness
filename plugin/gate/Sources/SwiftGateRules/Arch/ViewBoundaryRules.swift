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
      let name = attribute.attributeName.trimmedDescription
      guard
        ["Dependency", "Dependencies.Dependency", "ComposableArchitecture.Dependency"].contains(
          name),
        name != "Dependency" || !shadows(name, at: attribute),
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
      guard call.arguments.first?.label?.text == "initialState",
        enclosingView(call, in: unit) != nil, constructsStore(call), !inPreviews(call)
      else { return nil }
      return unit.violation(
        atStartOf: call.calledExpression,
        message:
          "Pass a store into the view or scope a parent store. Create the root store in the app entry point."
      )
    }
  }

  /// Only direct declarations in an enclosing scope can hide an imported type.
  private static func shadows(_ name: String, at node: some SyntaxProtocol) -> Bool {
    func declaresType(_ decl: some SyntaxProtocol) -> Bool {
      (decl.isProtocol(DeclGroupSyntax.self) || decl.is(TypeAliasDeclSyntax.self))
        && decl.asProtocol(NamedDeclSyntax.self)?.name.text == name
    }

    for scope in sequence(first: Syntax(node), next: \.parent) {
      if let items = scope.as(CodeBlockItemListSyntax.self),
        items.contains(where: { declaresType($0.item) })
      {
        return true
      }
      if let members = scope.as(MemberBlockItemListSyntax.self),
        members.contains(where: { declaresType($0.decl) })
      {
        return true
      }
    }
    return false
  }

  private static func constructsStore(_ call: FunctionCallExprSyntax) -> Bool {
    if let member = call.calledMember, member.declName.baseName.text == "init", member.base == nil {
      // Only a direct initializer inherits the binding's type. Nested calls have their own context.
      guard let clause = call.parent?.as(InitializerClauseSyntax.self),
        let type = clause.parent?.as(PatternBindingSyntax.self)?.typeAnnotation?.type
      else { return false }
      if let qualified = type.as(MemberTypeSyntax.self) {
        return qualified.name.text == "Store"
          && qualified.baseType.as(IdentifierTypeSyntax.self)?.name.text == "ComposableArchitecture"
      }
      guard type.as(IdentifierTypeSyntax.self)?.name.text == "Store" else { return false }
    } else {
      guard call.constructs("Store") else { return false }
      let callee = call.calledName == "init" ? call.calledMember?.base : call.calledExpression
      let type = callee?.as(GenericSpecializationExprSyntax.self)?.expression ?? callee
      if let qualified = type?.as(MemberAccessExprSyntax.self) {
        return qualified.base?.as(DeclReferenceExprSyntax.self)?.baseName.text
          == "ComposableArchitecture"
      }
    }
    return !shadows("Store", at: call)
  }

  /// A preview can declare its own host view between the store and the preview boundary.
  private static func inPreviews(_ call: FunctionCallExprSyntax) -> Bool {
    for node in sequence(first: Syntax(call), next: \.parent) {
      if isPreviewMacro(node) { return true }
      guard let binding = node.as(PatternBindingSyntax.self),
        binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == "previews",
        let variable = binding.parent?.parent?.as(VariableDeclSyntax.self),
        variable.modifiers.contains(where: { $0.name.tokenKind == .keyword(.static) }),
        let owner = sequence(first: node, next: \.parent)
          .first(where: { $0.isProtocol(DeclGroupSyntax.self) })?.asProtocol(DeclGroupSyntax.self)
      else { continue }
      if owner.inheritanceClause?.inheritedTypes.contains(where: {
        ["PreviewProvider", "SwiftUI.PreviewProvider"].contains($0.type.trimmedDescription)
      }) == true {
        return true
      }
    }
    return false
  }

  private static func isPreviewMacro(_ node: Syntax) -> Bool {
    node.as(MacroExpansionExprSyntax.self)?.macroName.text == "Preview"
      || node.as(MacroExpansionDeclSyntax.self)?.macroName.text == "Preview"
  }

  /// Stop at the innermost type. App entry points, preview providers and nested helpers do
  /// not acquire a surrounding view's conformance.
  static func enclosingView(_ node: some SyntaxProtocol, in unit: SourceUnit) -> (
    any DeclGroupSyntax
  )? {
    var ancestor = node.parent
    while let current = ancestor {
      if isPreviewMacro(current) { return nil }
      if let type = current.asProtocol(DeclGroupSyntax.self) {
        let isView = type.inheritanceClause?.inheritedTypes.contains {
          switch $0.type.trimmedDescription {
          case "SwiftUI.View": return true
          case "View":
            return unit.syntaxIndex.imports.contains { $0.path.first?.name.text == "SwiftUI" }
              && !shadows("View", at: current)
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
    let property = String(name.dropFirst())
    if expression.is(DeclReferenceExprSyntax.self), isBindingParameter(property, at: expression) {
      return nil
    }
    return property
  }

  private func isBindingParameter(_ name: String, at expression: ExprSyntax) -> Bool {
    for node in sequence(first: Syntax(expression), next: \.parent) {
      if node.isProtocol(DeclGroupSyntax.self) { break }
      guard let function = node.as(FunctionDeclSyntax.self) else { continue }
      for parameter in function.signature.parameterClause.parameters
      where (parameter.secondName ?? parameter.firstName).text == name {
        return parameter.attributes.contains {
          guard let attribute = $0.as(AttributeSyntax.self) else { return false }
          return ["Binding", "SwiftUI.Binding"].contains(attribute.attributeName.trimmedDescription)
        }
      }
    }
    return false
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
