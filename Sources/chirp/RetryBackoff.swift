/// Failed requests retry promptly, then back off to at most one retry per minute.
struct RetryBackoff {
    private var delay: Double = 5
    mutating func nextDelay() -> Double {
        let current = delay
        delay = min(delay * 2, 60)
        return current
    }
    mutating func reset() { delay = 5 }
}

/// Ignore the monitor's initial snapshot and repeated "satisfied" notifications.
struct NetworkRecovery {
    private var previous: Bool?
    mutating func restored(available: Bool) -> Bool {
        defer { previous = available }
        return available && previous == false
    }
}
