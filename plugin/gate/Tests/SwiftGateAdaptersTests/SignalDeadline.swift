/// Stream consumers must release the producer even when the event under test never arrives.
extension AsyncStream where Element: Sendable {
  func receivedBeforeTimeout(
    _ timeout: Duration = .seconds(30),
    matching predicate: @escaping @Sendable (Element) -> Bool = { _ in true }
  ) async -> Bool {
    await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        for await value in self where predicate(value) { return true }
        return false
      }
      group.addTask {
        do {
          try await ContinuousClock().sleep(for: timeout)
        } catch {
          return false
        }
        return false
      }
      defer { group.cancelAll() }
      return await group.next() ?? false
    }
  }
}
