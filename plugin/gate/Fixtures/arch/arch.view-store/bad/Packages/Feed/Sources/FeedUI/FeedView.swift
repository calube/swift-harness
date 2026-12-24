import ComposableArchitecture
import SwiftUI

struct FeedView: View {
  let store = Store(initialState: Feed.State()) { Feed() }
  var body: some View { Text("Feed") }
}

#Preview {
  FeedView(store: Store(initialState: Feed.State()) { Feed() })
}
