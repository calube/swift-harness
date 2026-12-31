import SwiftGateDomain
import Testing

@Suite struct KeptTreesTests {
  @Test(
    "only SWIFTGATE_KEEP_TREES=1 keeps the scratch trees — catches a developer's checkout filling its disk with builds nobody asked to keep",
    arguments: [
      (["SWIFTGATE_KEEP_TREES": "1"], true), (["SWIFTGATE_KEEP_TREES": "0"], false),
      (["SWIFTGATE_KEEP_TREES": ""], false), (["SWIFTGATE_KEEP_TREES": "true"], false),
      ([:], false),
    ])
  func onlyOneTurnsItOn(environment: [String: String], isOn: Bool) {
    #expect(KeptTrees.isOn(environment: environment) == isOn)
  }
}
