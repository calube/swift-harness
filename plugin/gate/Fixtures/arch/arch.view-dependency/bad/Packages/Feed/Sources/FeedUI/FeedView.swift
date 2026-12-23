import ComposableArchitecture
import SwiftUI

struct FeedView: View {
  @Dependency(\.date) var date
  var body: some View { Text("Feed") }
}
