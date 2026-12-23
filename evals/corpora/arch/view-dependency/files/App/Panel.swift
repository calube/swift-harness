import Dependencies
import SwiftUI

struct Panel: View {
  @Dependency(\.date) var date
  var body: some View { Text(date.now, style: .time) }
}
