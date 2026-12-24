import ComposableArchitecture
import SwiftUI

struct FeedView: View {
  let store: StoreOf<Feed>
  var body: some View { Text("Feed") }
}

#Preview {
  FeedView(store: Store(initialState: Feed.State()) { Feed() })
}
