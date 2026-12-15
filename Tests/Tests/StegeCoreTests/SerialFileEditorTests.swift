import Foundation
import Testing

@testable import StegeCore

struct SerialFileEditorTests {
    /// Two hides made before the reload from the first write has refreshed the
    /// in-memory list, so the widget still holds the empty list the file had.
    /// Serialising the edits is not enough then, if each one overwrites the key
    /// with a value built from that list. The value has to come from the text.
    @Test func twoHidesBeforeTheReloadBothLand() throws {
        let path = NSTemporaryDirectory() + "stege-editor-\(UUID().uuidString).toml"
        try "[widgets.default.reveal]\nhidden = []\n"
            .write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }

        let editor = SerialFileEditor()
        let group = DispatchGroup()
        for entry in ["com.example.first", "com.example.second"] {
            group.enter()
            editor.edit(
                path: path,
                transform: {
                    TOMLWriter.setting(
                        $0, key: RevealFilter.hiddenKey,
                        rawValue: { RevealFilter.hidden(adding: entry, to: $0) })
                },
                completion: { _ in group.leave() })
        }
        group.wait()

        let text = try String(contentsOfFile: path, encoding: .utf8)
        #expect(
            TOMLReader.strings(in: text, key: RevealFilter.hiddenKey)
                == ["com.example.first", "com.example.second"])
    }

    @Test func aMissingFileReportsAnErrorAndRunsNoTransform() {
        let path = NSTemporaryDirectory() + "stege-missing-\(UUID().uuidString).txt"
        let group = DispatchGroup()
        let outcome = Outcome()
        group.enter()
        SerialFileEditor().edit(
            path: path,
            transform: { outcome.markTransformed(); return $0 },
            completion: { outcome.set($0); group.leave() })
        group.wait()
        #expect(outcome.error != nil)
        #expect(!outcome.transformed)
    }
}

private final class Outcome: @unchecked Sendable {
    private let lock = NSLock()
    private var storedError: Error?
    private var storedTransformed = false
    var error: Error? { lock.withLock { storedError } }
    var transformed: Bool { lock.withLock { storedTransformed } }
    func set(_ error: Error?) { lock.withLock { storedError = error } }
    func markTransformed() { lock.withLock { storedTransformed = true } }
}
