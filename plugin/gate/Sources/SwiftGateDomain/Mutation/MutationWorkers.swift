/// How many scratch worktrees run mutants at once. Each worker pays one cold build of every
/// package it tests, and a cold build of a package over TCA takes minutes of CPU and gigabytes of
/// memory, so more workers than a few costs more in builds than it saves in parallel test runs.
public enum MutationWorkers {
  public static let defaultCeiling = 4

  /// - Parameters:
  ///   - configured: `--jobs` or `[mutation] max_workers`; replaces the default formula.
  ///   - mutants: mutants that will run; no worker is started without one to take.
  ///   - buildJobs: the limit on the whole run's compile jobs. Every worker builds at once with at
  ///     least 1 job, so it bounds a configured count too.
  public static func count(
    configured: Int?, cores: Int, mutants: Int, buildJobs: BuildJobs? = nil
  ) -> Int {
    let width = width(cores: cores, buildJobs: buildJobs)
    let wanted = configured ?? min(width - 1, (mutants + 1) / 2, defaultCeiling)
    return max(1, min(wanted, mutants, buildJobs?.count ?? wanted))
  }

  /// Compile jobs for each of `workers`, so together they stay within the cores and `buildJobs`.
  public static func jobsEach(workers: Int, cores: Int, buildJobs: BuildJobs? = nil) -> Int {
    max(1, width(cores: cores, buildJobs: buildJobs) / max(1, workers))
  }

  private static func width(cores: Int, buildJobs: BuildJobs?) -> Int {
    min(cores, buildJobs?.count ?? cores)
  }
}
