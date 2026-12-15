import Foundation

/// Key-value coding on an object whose keys Stege does not own.
///
/// `value(forKey:)` and `setValue(_:forKey:)` raise `NSUndefinedKeyException`
/// for a key the object does not answer, and Swift cannot catch it, so one key
/// renamed by a later macOS would crash the app on every refresh. The private
/// `CoreBrightness` clients are read this way, so each access checks that the
/// object answers the accessor first and treats a missing key as absent.
enum GuardedKeyValue {
    /// The value for `key`, or nil when the object has no such accessor.
    ///
    /// Both spellings are accepted, `enabled` and `isEnabled`, the two forms
    /// key-value coding itself looks for.
    static func read(_ key: String, of object: NSObject) -> Any? {
        guard object.responds(to: Selector(key))
            || object.responds(to: Selector("is" + capitalized(key)))
        else { return nil }
        return object.value(forKey: key)
    }

    /// Whether the value was written. False for a key with no setter, which is
    /// what a read-only or missing property looks like.
    @discardableResult
    static func write(_ value: Any?, forKey key: String, on object: NSObject)
        -> Bool
    {
        guard object.responds(to: Selector("set" + capitalized(key) + ":"))
        else { return false }
        object.setValue(value, forKey: key)
        return true
    }

    private static func capitalized(_ key: String) -> String {
        key.prefix(1).uppercased() + key.dropFirst()
    }
}
