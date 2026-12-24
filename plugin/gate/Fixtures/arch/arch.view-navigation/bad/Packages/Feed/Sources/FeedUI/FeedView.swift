import ComposableArchitecture
import SwiftUI

struct FeedView: View {
  @State private var path: [Int] = []
  var body: some View { NavigationStack(path: $path) { Text("Feed") } }
}
