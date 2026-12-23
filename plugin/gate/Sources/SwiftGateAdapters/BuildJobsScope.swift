import SwiftGateDomain

/// The limit on this process's builds, bound once by the CLI's entry point, so every build
/// adapter it makes honours it without each caller passing it along. Not read from the
/// environment by the adapters themselves: a test's expected argv must not depend on the shell
/// that ran it.
public enum BuildJobsScope {
  @TaskLocal public static var current: BuildJobs?
}
