import SwiftUI

struct Panel: View {
  @State var showing = false
  var body: some View {
    Text("Feed").sheet(isPresented: $showing) { Text("Detail") }
  }
}
