import Darwin
import Foundation
import SwiftGateDomain

/// Why a clone could not be provided. Every case is the machine's problem.
public enum SimulatorCloneError: Error, Sendable, Equatable {
  case lock(FileLockError)
  case simctl(SimctlError)
  case selection(SimulatorSelectionError)

  public var verdict: Verdict { .blocked }
}

/// Spec §4.4: each simulator-tier run clones the pinned base device (or, when the base is booted,
/// creates a fresh device like it), uses it, and deletes it, holding one slot of a machine-wide
/// counting lock for the clone's whole lifetime so at most `simulator.max_concurrent` clones exist
/// at once across every session.
public struct SimulatorClones: Sendable {
  /// Releases `agent-device`'s stale claims on a device the orphan sweep just deleted.
  public typealias ClaimRelease = @Sendable (_ udid: String) async -> Void
  /// Frees what dead holders' leases still hold, run before each orphan sweep so a lease's
  /// session is closed while its device still exists.
  public typealias LeaseSweep = @Sendable () async -> Void
  /// Receives each non-gating note a lookup raises, such as `sim.base-ambiguous`.
  public typealias NoteSink = @Sendable (Finding) -> Void

  private let simctl: any Simctl
  /// `nil` for a build run's device, which takes no `sim` slot.
  private let lock: (any CountingLock)?
  private let config: SimulatorConfig
  private let ownerPID: Int32
  private let isAlive: @Sendable (Int32) -> Bool
  private let makeToken: @Sendable () -> String
  private let lockTimeout: Duration
  private let releaseClaims: ClaimRelease?
  private let sweepLeases: LeaseSweep?
  private let notes: NoteSink?
  private let watch: CloneWatch.Start?

  /// - Parameter releaseClaims: run for each orphan the sweep deletes; `nil` leaves claims alone.
  /// - Parameter sweepLeases: run before each orphan sweep; `nil` leaves leases alone.
  /// - Parameter notes: receives the base lookup's note; `nil` drops it.
  /// - Parameter watch: watches each clone while it may be booted, so it goes even when this
  ///   process is killed; `nil` leaves a killed process's clone to the next sweep.
  public init(
    simctl: any Simctl, lock: (any CountingLock)?, config: SimulatorConfig,
    ownerPID: Int32 = getpid(),
    isAlive: @escaping @Sendable (Int32) -> Bool = SimulatorClones.processIsAlive,
    makeToken: @escaping @Sendable () -> String = SimulatorClones.randomToken,
    lockTimeout: Duration = .seconds(30 * 60), releaseClaims: ClaimRelease? = nil,
    sweepLeases: LeaseSweep? = nil, notes: NoteSink? = nil, watch: CloneWatch.Start? = nil
  ) {
    self.simctl = simctl
    self.lock = lock
    self.config = config
    self.ownerPID = ownerPID
    self.isAlive = isAlive
    self.makeToken = makeToken
    self.lockTimeout = lockTimeout
    self.releaseClaims = releaseClaims
    self.sweepLeases = sweepLeases
    self.notes = notes
    self.watch = watch
  }

  /// The production wiring: `xcrun simctl` and the machine-wide `sim` lock.
  /// - Parameter holding: the `sim hold` run id the clone is for; a build run's hold takes no
  ///   slot (``slotLock(holding:capacity:directory:)``).
  public static func live(
    config: SimulatorConfig, runner: any ProcessRunner, holding runID: String? = nil,
    releaseClaims: ClaimRelease? = nil, sweepLeases: LeaseSweep? = nil
  ) -> SimulatorClones {
    SimulatorClones(
      simctl: LiveSimctl(
        runner: runner,
        timeouts: LiveSimctl.Timeouts(quick: .seconds(config.simctlTimeoutSeconds))),
      lock: slotLock(holding: runID, capacity: config.maxConcurrent), config: config,
      releaseClaims: releaseClaims, sweepLeases: sweepLeases,
      watch: { CloneWatch.start(udid: $0) })
  }

  /// The `sim` slot a clone for `runID` takes.
  public static func slotLock(
    holding runID: String?, capacity: Int,
    directory: URL = FileCountingLock.defaultDirectory()
  ) -> (any CountingLock)? {
    // 1 per build run, so already bounded: it must not fill the slots its own qa runs and gates
    // need for their clones.
    if let runID, BuildRunDevice.isHoldRunID(runID) { return nil }
    return FileCountingLock(directory: directory, name: "sim", capacity: capacity)
  }

  public static let randomToken: @Sendable () -> String = {
    let id = UUID()  // swiftgate:allow det.uuid-init — clone names need only be unique
    return String(id.uuidString.prefix(8)).lowercased()
  }

  /// `EPERM` means the process exists but belongs to another user: alive.
  public static let processIsAlive: @Sendable (Int32) -> Bool = { pid in
    pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
  }

  /// Frees dead holders' leases, then deletes harness clones whose owning process has died,
  /// returning their UDIDs. One clone that cannot be deleted (another session may be deleting it
  /// too) never stops the rest.
  @discardableResult
  public func sweepOrphans() async throws(SimulatorCloneError) -> [String] {
    await sweepLeases?()
    let devices: [SimulatorDevice]
    do {
      devices = try await simctl.devices()
    } catch {
      throw .simctl(error)
    }
    return await sweep(SimulatorSelection.orphans(in: devices, isAlive: isAlive))
  }

  /// Runs `body` against a booted clone of the base device, then shuts the clone down and deletes
  /// it whether `body` returns, throws, or is cancelled. `beforeBoot` gets the clone while it is
  /// still off, for work that needs only its UDID; when it throws, the clone never boots.
  ///
  /// Throws ``SimulatorCloneError`` when no clone could be provided, or whatever `beforeBoot` or
  /// `body` threw.
  public func withClone<T: Sendable>(
    beforeBoot: @Sendable (SimulatorDevice) async throws -> Void = { _ in },
    _ body: @Sendable (SimulatorDevice) async throws -> T
  ) async throws -> T {
    let lease: LockLease?
    do {
      lease = try await lock?.acquire(timeout: lockTimeout)
    } catch {
      throw SimulatorCloneError.lock(error)
    }
    defer { lease?.release() }

    let clone = try await makeClone()
    let watch = self.watch?(clone.udid)
    let result: Result<T, any Error>
    do {
      try await beforeBoot(clone)
      try await simctlCall { () async throws(SimctlError) in try await simctl.boot(clone.udid) }
      result = .success(try await body(clone))
    } catch {
      result = .failure(error)
    }
    // Dropped unreleased, the watch tries again on a clone that couldn't be deleted.
    if await discardSucceeded(clone.udid) { watch?.release() }
    return try result.get()
  }

  private func makeClone() async throws(SimulatorCloneError) -> SimulatorDevice {
    await sweepLeases?()
    let devices = try await simctlCall { () async throws(SimctlError) in try await simctl.devices()
    }
    await sweep(SimulatorSelection.orphans(in: devices, isAlive: isAlive))
    let base: SimulatorDevice
    do {
      base = try SimulatorSelection.baseDevice(in: devices, config: config)
    } catch {
      throw .selection(error)
    }
    if let note = SimulatorSelection.baseAmbiguityNote(in: devices, config: config) {
      notes?(note)
    }
    let provision: SimulatorProvision
    do {
      provision = try SimulatorSelection.provision(from: base)
    } catch {
      throw .selection(error)
    }
    // A created device carries the same owner-PID name as a clone, so the same sweep finds it.
    let name = SimulatorCloneName.make(ownerPID: ownerPID, token: makeToken())
    let udid = try await simctlCall { () async throws(SimctlError) in
      switch provision {
      case .clone(let baseUDID): try await simctl.clone(baseUDID, name: name)
      case .create(let deviceType, let runtime):
        try await simctl.create(name: name, deviceType: deviceType, runtime: runtime)
      }
    }
    return SimulatorDevice(
      udid: udid, name: name, runtimeIdentifier: base.runtimeIdentifier, state: "Shutdown",
      isAvailable: true)
  }

  @discardableResult
  private func sweep(_ orphans: [SimulatorDevice]) async -> [String] {
    var deleted: [String] = []
    for orphan in orphans where await discardSucceeded(orphan.udid) {
      deleted.append(orphan.udid)
      await releaseClaims?(orphan.udid)
    }
    return deleted
  }

  /// A clone that survives this (the machine is wedged) is still named for this process, so the
  /// first sweep after this process exits deletes it.
  ///
  /// Runs in a fresh task so a cancelled caller still cleans up: the process runner would
  /// otherwise refuse to launch `simctl` for an already-cancelled task.
  private func discardSucceeded(_ udid: String) async -> Bool {
    let simctl = self.simctl
    return await Task {
      // `simctl delete` refuses a booted device; shutting down one that is not booted fails
      // harmlessly.
      try? await simctl.shutdown(udid)
      do {
        try await simctl.delete(udid)
        return true
      } catch {
        return false
      }
    }.value
  }

  private func simctlCall<T>(_ call: () async throws(SimctlError) -> T)
    async throws(SimulatorCloneError) -> T
  {
    do {
      return try await call()
    } catch {
      throw .simctl(error)
    }
  }
}

extension SimulatorClones {
  /// Runs `agent-device device release --stale --udid <udid>` on each device the sweep deletes,
  /// so `agent-device`'s claims don't outlive it. An `agent-device` that can't be launched holds
  /// no claims to release and is skipped; any other failure is passed to `failed`.
  public static func agentDeviceClaimRelease(
    _ agentDevice: any AgentDevice, failed: @escaping @Sendable (String) -> Void
  ) -> ClaimRelease {
    { udid in
      do throws(AgentDeviceError) {
        try await agentDevice.releaseStale(udid: udid)
      } catch {
        if case .runner(_, .launchFailed) = error { return }
        failed("agent-device claims on \(udid): \(error.message)")
      }
    }
  }
}
