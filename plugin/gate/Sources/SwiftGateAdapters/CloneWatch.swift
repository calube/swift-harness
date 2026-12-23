import Darwin
import Foundation

/// Deletes a clone whose owner ends without doing so, however it ends.
///
/// The owner can't be relied on: SIGKILL runs none of its code, and a signal it does handle ends
/// it before its own cleanup. The next sweep would find the clone, but until some later run it
/// stays booted, and a few of those slow the whole Mac down. So a small shell waits on a pipe only
/// the owner has open. The system closes the pipe with the owner, and the shell then shuts the
/// clone down and deletes it.
///
/// The shell belongs to neither the owner's process group nor its process tree, so whatever kills
/// those leaves it running.
public final class CloneWatch: Sendable {
  /// Starts a watch over the clone with this UDID; `nil` when none could be started, which leaves
  /// the clone to the next sweep.
  public typealias Start = @Sendable (_ udid: String) -> CloneWatch?

  /// The outer shell exits at once, so the inner one is nobody's child. A line on the pipe means
  /// the owner deleted the clone itself. A device that is still booting can refuse either command.
  ///
  /// Some shells give a background command an empty input before they apply its `<&0`, which would
  /// read as the owner being gone, so the pipe moves to descriptor 3 first.
  private static let script = """
    exec 3<&0
    (
      read -r released && exit 0
      for attempt in 1 2 3 4 5; do
        "$2" simctl shutdown "$1"
        "$2" simctl delete "$1" && exit 0
        sleep 2
      done
    ) <&3 3<&- &
    """

  private let pipe: Int32

  private init(pipe: Int32) {
    self.pipe = pipe
  }

  deinit {
    close(pipe)
  }

  /// - Parameter xcrun: runs `simctl`.
  public static func start(udid: String, xcrun: String = "/usr/bin/xcrun") -> CloneWatch? {
    var ends: [Int32] = [-1, -1]
    guard Darwin.pipe(&ends) == 0 else { return nil }
    // A child that inherited the write end would keep the watch waiting after the owner is gone.
    for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
    _ = fcntl(ends[1], F_SETNOSIGPIPE, 1)
    let started = spawn(arguments: ["sh", "-c", script, "sh", udid, xcrun], input: ends[0])
    close(ends[0])
    guard started else {
      close(ends[1])
      return nil
    }
    return CloneWatch(pipe: ends[1])
  }

  /// Ends the watch without touching the clone, which its owner has deleted.
  public func release() {
    _ = write(pipe, "\n", 1)
  }

  /// Runs the shell in a session of its own and waits for the outer one, which exits once it has
  /// started the watch.
  private static func spawn(arguments: [String], input: Int32) -> Bool {
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer {
      posix_spawn_file_actions_destroy(&actions)  // swiftgate:equivalent-mutant — memory only
    }
    posix_spawn_file_actions_adddup2(&actions, input, 0)
    posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_adddup2(&actions, 1, 2)

    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer {
      posix_spawnattr_destroy(&attributes)  // swiftgate:equivalent-mutant — frees memory only
    }
    posix_spawnattr_setflags(
      &attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

    let argv = arguments.map { strdup($0) } + [nil]
    defer {
      for pointer in argv { free(pointer) }  // swiftgate:equivalent-mutant — frees memory only
    }
    var pid: pid_t = 0
    guard posix_spawn(&pid, "/bin/sh", &actions, &attributes, argv, environ) == 0 else {
      return false
    }
    var status: Int32 = 0
    while waitpid(pid, &status, 0) == -1, errno == EINTR {}
    return status == 0
  }
}
