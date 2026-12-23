import SwiftGateDomain
import Testing

@Suite("[prove] config")
struct ProveConfigTests {
  @Test(
    "a named folder claims itself and everything under it, with or without a closing slash, but not its parent or a longer-named neighbour — catches prove leaving a named contract at the change, or reverting files nobody named"
  )
  func namedFolderClaimsItsContents() {
    let named = [
      ProveConfig(productionPaths: ["shared/contracts"]),
      ProveConfig(productionPaths: ["shared/contracts/"]),
    ]
    let paths = [
      "shared/contracts", "shared/contracts/v2/roles.json", "shared", "shared/contracts-old/a.json",
    ]

    #expect(
      named.map { paths.filter($0.isProductionPath) }
        == Array(repeating: ["shared/contracts", "shared/contracts/v2/roles.json"], count: 2))
  }
}
