import ComposableArchitecture
import SwiftUI

struct FeedView: View {
  @Binding var path: [Int]
  var body: some View { NavigationStack(path: $path) { Text("Feed") } }
}
