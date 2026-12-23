import SwiftGateDomain
import Testing

@Suite("build jobs")
struct BuildJobsTests {
  @Test(
    "a count in the variable is the limit, and an unset or empty one is none — catches a caller's limit ignored",
    arguments: [("1", 1), ("6", 6), ("16", 16), ("999", 999)])
  func counts(value: String, expected: Int) throws {
    #expect(
      try BuildJobs.read(environment: [BuildJobs.variable: value]) == BuildJobs(count: expected))
    #expect(try BuildJobs.read(environment: [:]) == nil)
    #expect(try BuildJobs.read(environment: [BuildJobs.variable: ""]) == nil)
  }

  @Test(
    "a value that isn't a whole count is refused by name — catches a typo read as no limit, so every core is loaded",
    arguments: ["0", "00", "04", "-2", "+3", "1.5", "50%", " 4", "all", "1000", "٣"])
  func invalid(value: String) {
    let environment = [BuildJobs.variable: value]

    let error = #expect(throws: BuildJobs.Invalid.self) {
      try BuildJobs.read(environment: environment)
    }

    #expect(error?.description.contains(BuildJobs.variable) == true)
    #expect(error?.description.contains("\"\(value)\"") == true)
    #expect(
      BuildJobs.entry(arguments: ["check", "--tier", "push"], environment: environment)
        == .refuse(BuildJobs.Invalid(value: value)))
  }

  @Test(
    "a hook with an invalid count runs at 1 job instead of being refused — catches a bad setting blocking every tool call, or a Stop gate building on every core"
  )
  func hookIsNeverRefused() {
    #expect(
      BuildJobs.entry(arguments: ["hook", "stop"], environment: [BuildJobs.variable: "all"])
        == .runNarrowed(BuildJobs(count: 1), BuildJobs.Invalid(value: "all")))
    #expect(
      BuildJobs.entry(arguments: ["hook", "stop"], environment: [BuildJobs.variable: "4"])
        == .run(BuildJobs(count: 4)))
  }
}
