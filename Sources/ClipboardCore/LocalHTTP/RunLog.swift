import Foundation

/// The last runs (newest last), with long-poll waiting for `/status?wait`.
public actor RunLog {
    public static let capacity = 50

    private var records: [RunRecord]
    private var nextID: Int
    private var waiters: [UUID: (since: Int, continuation: CheckedContinuation<RunRecord?, Never>)] = [:]
    private let onChange: @Sendable ([RunRecord]) -> Void

    /// `onChange` gets the full list after every new record (for persistence and UI).
    public init(records: [RunRecord] = [], onChange: @escaping @Sendable ([RunRecord]) -> Void = { _ in }) {
        self.records = Array(records.suffix(RunLog.capacity))
        self.nextID = (records.map(\.id).max() ?? 0) + 1
        self.onChange = onChange
    }

    public func all() -> [RunRecord] { records }

    public func latest() -> RunRecord? { records.last }

    public func latestID() -> Int { records.last?.id ?? 0 }

    @discardableResult
    public func record(kind: RunRecord.Kind, status: String, mode: BridgeMode? = nil, items: Int = 0, bytes: Int64 = 0,
                       utis: [String] = [], ms: Int = 0, message: String? = nil, at: Date = Date()) -> RunRecord {
        let run = RunRecord(id: nextID, kind: kind, at: at, status: status, mode: mode, items: items, bytes: bytes,
                            utis: utis, ms: ms, message: message)
        nextID += 1
        records.append(run)
        if records.count > RunLog.capacity { records.removeFirst(records.count - RunLog.capacity) }
        onChange(records)
        for (key, waiter) in waiters where run.id > waiter.since {
            waiters[key] = nil
            waiter.continuation.resume(returning: run)
        }
        return run
    }

    /// Returns the newest run with id > `since`, waiting up to `timeout` for one. Nil when none arrived.
    public func wait(newerThan since: Int, timeout: Duration) async -> RunRecord? {
        if let last = records.last, last.id > since { return last }
        if timeout <= .zero { return nil }
        let key = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.expire(key)
        }
        let result = await withCheckedContinuation { (c: CheckedContinuation<RunRecord?, Never>) in
            waiters[key] = (since, c)
        }
        timer.cancel()
        return result
    }

    private func expire(_ key: UUID) {
        if let w = waiters.removeValue(forKey: key) { w.continuation.resume(returning: nil) }
    }
}
