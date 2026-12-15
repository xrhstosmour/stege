import Foundation

/// Reads a text file, changes it and writes it back, one edit at a time.
///
/// Every edit is a read, a change and a write of the whole file. Two of them
/// running at once both read the old text, and the second write then drops the
/// first one's change. The edits go through one serial queue, so each reads
/// what the previous one wrote.
///
/// That only helps a change that is worked out from the text it is handed. One
/// built beforehand from a copy of the file, such as the in-memory
/// configuration, still overwrites what an earlier edit wrote.
final class SerialFileEditor: @unchecked Sendable {
    private let queue = DispatchQueue(
        label: "stege.serial-file-editor", qos: .utility)

    /// Runs `transform` on the file's current text and writes the result.
    ///
    /// `completion` runs on the editing queue once the write finished or
    /// failed, so a caller that needs the main thread hops there itself.
    func edit(
        path: String,
        transform: @escaping (String) -> String,
        completion: @escaping (Error?) -> Void
    ) {
        queue.async {
            do {
                let current = try String(contentsOfFile: path, encoding: .utf8)
                // Atomically, because this is the user's own file and it is
                // rewritten whole. A failure part way through a direct write
                // leaves it truncated, and the file watcher would then reload
                // whatever fragment survived. Writing to a temporary file and
                // renaming means the file on disk is only ever the old one or
                // the new one.
                try transform(current).write(
                    toFile: path, atomically: true, encoding: .utf8)
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }
}
