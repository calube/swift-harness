import ComposableArchitecture
import CounterCore
import CounterUI
import SwiftUI

struct Panel: View {
  var body: some View {
    CounterView(store: Store(initialState: CounterFeature.State()) { CounterFeature() })
  }
}
