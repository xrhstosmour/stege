import Testing

@testable import StegeCore

struct ExecutablePermissionsTests {
    private let currentUserID: UInt32 = 501

    @Test func aRootOwnedBinaryOnlyRootCanWriteIsTrusted() {
        #expect(
            ExecutablePermissions.areTrusted(
                mode: 0o755, ownerID: 0, currentUserID: currentUserID))
    }

    @Test func aBinaryTheCurrentUserOwnsIsTrusted() {
        #expect(
            ExecutablePermissions.areTrusted(
                mode: 0o755, ownerID: currentUserID,
                currentUserID: currentUserID))
    }

    /// The case this was written for: the mode bits alone pass, but the owner
    /// is another local account, who can still rewrite the file.
    @Test func aBinaryAnotherAccountOwnsIsNotTrusted() {
        #expect(
            !ExecutablePermissions.areTrusted(
                mode: 0o755, ownerID: 502, currentUserID: currentUserID))
    }

    @Test(arguments: [0o775, 0o757, 0o777, 0o722])
    func aGroupOrWorldWritableBinaryIsNotTrustedEvenWhenRootOwns(mode: Int) {
        #expect(
            !ExecutablePermissions.areTrusted(
                mode: mode, ownerID: 0, currentUserID: currentUserID))
    }
}
