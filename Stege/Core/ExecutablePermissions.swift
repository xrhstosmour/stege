import Foundation

/// Whether a binary's file attributes make it safe to run.
///
/// Kept apart from `TrustedExecutable`, which reads the attributes from disk,
/// so the rule can be tested without a file owned by another account.
enum ExecutablePermissions {
    /// A binary is safe only when nobody but root or the current user can
    /// replace it. Neither group nor world may write it, and its owner has to
    /// be one of those two, because the owner can always change the mode and
    /// overwrite the file, whatever the mode bits say.
    static func areTrusted(mode: Int, ownerID: UInt32, currentUserID: UInt32)
        -> Bool
    {
        let groupOrWorldWritable = 0o022
        return mode & groupOrWorldWritable == 0
            && (ownerID == 0 || ownerID == currentUserID)
    }
}
