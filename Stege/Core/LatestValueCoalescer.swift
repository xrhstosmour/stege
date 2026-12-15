/// Keeps only the newest value per key while a write for that key is running.
///
/// A slider drag produces a value per step, and a write to a monitor waits on
/// its I2C reply, so the steps arrive faster than they can be sent. Sending
/// every one queues stale levels behind the current one and the monitor ends
/// on whichever lands last. Here a value is sent at once only when nothing for
/// its key is in flight. Otherwise it replaces whatever was waiting, and
/// `finish` hands back that newest value to send next, so a fast drag sends a
/// few writes and the last one is always the level the slider stopped at.
/// Keys are independent, so one display never drops another's value.
///
/// A plain value with no queue or lock of its own, the caller owns the
/// synchronization.
struct LatestValueCoalescer<Key: Hashable, Value> {
    private var inFlight: Set<Key> = []
    private var pending: [Key: Value] = [:]

    /// The value to send now, or nil when it was kept for `finish`.
    mutating func submit(_ value: Value, for key: Key) -> Value? {
        guard inFlight.insert(key).inserted else {
            pending[key] = value
            return nil
        }
        return value
    }

    /// Called when the write for `key` is done. The newest waiting value,
    /// which stays in flight, or nil when nothing waited.
    mutating func finish(for key: Key) -> Value? {
        guard let next = pending.removeValue(forKey: key) else {
            inFlight.remove(key)
            return nil
        }
        return next
    }
}
