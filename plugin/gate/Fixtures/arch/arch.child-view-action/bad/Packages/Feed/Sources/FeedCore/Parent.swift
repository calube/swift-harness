import ComposableArchitecture

@Reducer
struct Parent {
  enum Action { case feed(Feed.Action) }
  var body: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .feed(.view(.done)): return .none
      case .feed: return .none
      }
    }
  }
}
