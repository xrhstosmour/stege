import Foundation
import Testing

@testable import StegeCore

/// Stands in for a private client with one writable and one read-only key.
private final class Client: NSObject {
    @objc dynamic var enabled = false
    @objc var available: Bool { true }
}

/// Answers `enabled` only through an `isEnabled` getter, the other spelling
/// key-value coding accepts.
private final class IsPrefixedClient: NSObject {
    @objc(isEnabled) var enabled = true
}

struct GuardedKeyValueTests {
    @Test func aPresentKeyReadsAndWrites() {
        let client = Client()
        #expect(GuardedKeyValue.read("enabled", of: client) as? Bool == false)
        #expect(GuardedKeyValue.write(true, forKey: "enabled", on: client))
        #expect(GuardedKeyValue.read("enabled", of: client) as? Bool == true)
    }

    /// Without the guard this raises `NSUndefinedKeyException`, which Swift
    /// cannot catch, so the whole test process would die rather than fail.
    @Test func aMissingKeyReadsAsNilAndRefusesTheWrite() {
        let client = Client()
        #expect(GuardedKeyValue.read("renamed", of: client) == nil)
        #expect(!GuardedKeyValue.write(true, forKey: "renamed", on: client))
    }

    @Test func aKeyAnsweredOnlyAsIsPrefixedStillReads() {
        let client = IsPrefixedClient()
        let plain = NSSelectorFromString("enabled")
        #expect(!client.responds(to: plain))
        #expect(GuardedKeyValue.read("enabled", of: client) as? Bool == true)
    }

    @Test func aReadOnlyKeyReadsButRefusesTheWrite() {
        let client = Client()
        #expect(GuardedKeyValue.read("available", of: client) as? Bool == true)
        #expect(!GuardedKeyValue.write(false, forKey: "available", on: client))
        #expect(GuardedKeyValue.read("available", of: client) as? Bool == true)
    }
}
