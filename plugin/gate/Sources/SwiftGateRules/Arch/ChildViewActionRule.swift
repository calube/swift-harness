import SwiftSyntax

/// The parent can have nested actions of its own. Require a child action payload and a
/// pattern on the action parameter of Reduce, not just a pair of nested calls.
struct ChildViewActionRule: FileRule {
  let descriptor = RuleDescriptor(
    id: "arch.child-view-action", severity: .minor,
    summary: "a parent reducer matches a child's view action")
  let scope = LintScopes.productionFiles

  func check(_ unit: SourceUnit, context: RuleContext) -> [RuleViolation] {
    var findings: [RuleViolation] = []
    for call in unit.syntaxIndex.calls where call.constructs("Reduce") {
      guard let closure = call.trailingClosure, let action = actionParameter(closure),
        let parent = enclosingReducer(call)
      else { continue }
      let children = childCases(parent)
      guard !children.isEmpty else { continue }
      for statement in closure.statements {
        guard
          let selection = statement.item.as(ExpressionStmtSyntax.self)?.expression
            .as(SwitchExprSyntax.self),
          selection.subject.as(DeclReferenceExprSyntax.self)?.baseName.text == action
        else { continue }
        for branch in selection.cases {
          guard let label = branch.as(SwitchCaseSyntax.self)?.label.as(SwitchCaseLabelSyntax.self)
          else { continue }
          for item in label.caseItems where matchesView(item.pattern, children: children) {
            findings.append(
              unit.violation(
                atStartOf: item.pattern,
                message:
                  "Match a child's delegate action so its view events can change independently."))
          }
        }
      }
    }
    return findings
  }

  private func actionParameter(_ closure: ClosureExprSyntax) -> String? {
    switch closure.signature?.parameterClause {
    case .simpleInput(let parameters) where parameters.count == 2:
      return parameters.last?.name.text
    case .parameterClause(let clause) where clause.parameters.count == 2:
      return clause.parameters.last?.firstName.text
    default: return nil
    }
  }

  private func enclosingReducer(_ call: FunctionCallExprSyntax) -> StructDeclSyntax? {
    var ancestor = call.parent
    while let node = ancestor {
      if node.isProtocol(DeclGroupSyntax.self) {
        guard let type = node.as(StructDeclSyntax.self),
          type.attributes.contains(where: { element in
            guard let attribute = element.as(AttributeSyntax.self) else { return false }
            return ["Reducer", "ComposableArchitecture.Reducer"].contains(
              attribute.attributeName.trimmedDescription)
          })
        else { return nil }
        return type
      }
      ancestor = node.parent
    }
    return nil
  }

  private func childCases(_ parent: StructDeclSyntax) -> Set<String> {
    var names = Set<String>()
    for member in parent.memberBlock.members {
      guard let action = member.decl.as(EnumDeclSyntax.self), action.name.text == "Action"
      else { continue }
      for item in action.memberBlock.members {
        guard let cases = item.decl.as(EnumCaseDeclSyntax.self) else { continue }
        for element in cases.elements {
          guard let parameters = element.parameterClause?.parameters, parameters.count == 1,
            let type = parameters.first?.type,
            isChildAction(type)
          else { continue }
          names.insert(element.name.text)
        }
      }
    }
    return names
  }

  private func isChildAction(_ type: TypeSyntax) -> Bool {
    guard let member = type.as(MemberTypeSyntax.self) else {
      return type.as(IdentifierTypeSyntax.self)?.name.text == "ActionOf"
    }
    return member.name.text == "Action"
      || (member.name.text == "ActionOf"
        && member.baseType.as(IdentifierTypeSyntax.self)?.name.text == "ComposableArchitecture")
  }

  private func matchesView(_ pattern: PatternSyntax, children: Set<String>) -> Bool {
    let unwrapped = pattern.as(ValueBindingPatternSyntax.self)?.pattern ?? pattern
    guard
      let call = unwrapped.as(ExpressionPatternSyntax.self)?.expression.as(
        FunctionCallExprSyntax.self),
      let member = call.calledMember, member.base == nil,
      children.contains(member.declName.baseName.text),
      call.arguments.count == 1, let argument = call.arguments.first?.expression
    else { return false }
    let inner = argument.as(FunctionCallExprSyntax.self)?.calledExpression ?? argument
    guard let view = inner.as(MemberAccessExprSyntax.self) else { return false }
    return view.base == nil && view.declName.baseName.text == "view"
  }
}
