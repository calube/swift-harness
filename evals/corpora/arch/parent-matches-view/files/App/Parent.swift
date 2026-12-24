import ComposableArchitecture

@Reducer struct Parent {
  enum Action { case child(ActionOf<Child>) }
  var body: some ReducerOf<Self> {
    Reduce { _, action in
      switch action {
      case .child(.view(.saveTapped)): return .none
      default: return .none
      }
    }
  }
}
