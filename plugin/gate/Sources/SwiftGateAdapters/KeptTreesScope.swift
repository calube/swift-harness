/// Whether this process's `prove` and `mutate` keep their scratch trees, bound once by the CLI's
/// entry point, so a test's trees don't depend on the shell that ran it.
public enum KeptTreesScope {
  @TaskLocal public static var isOn = false
}
