import Foundation

/// Runs a command and returns what it printed, giving up after a timeout.
///
/// `aerospace` and `yabai` are asked a question every second, and either can
/// hang when its server is wedged. A call that never returned kept the
/// refresh in flight for good, so the workspace pills froze until Stege was
/// restarted. A hung command is now terminated and reported as a failure the
/// callers already treat as "no answer".
enum SubprocessRunner {
    enum Failure: Error {
        case timedOut
    }

    static let defaultTimeout: TimeInterval = 5

    /// How long a terminated command gets to exit before it is killed.
    private static let terminationGrace: TimeInterval = 1

    /// Collects what the reader thread drained, which another thread reads.
    private final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private var storedData = Data()
        var data: Data { lock.withLock { storedData } }
        func store(_ data: Data) { lock.withLock { storedData = data } }
    }

    /// Throws `Failure.timedOut` when the command, or the output it leaves
    /// open, outlives `timeout`. Any error from launching it is rethrown.
    static func run(
        executablePath: String, arguments: [String],
        timeout: TimeInterval = defaultTimeout
    ) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()

        // Drained while the command runs. `aerospace list-windows` can print
        // more than the 64 KB a pipe holds, and a command blocked writing to a
        // full pipe never exits, so waiting first and reading after deadlocks.
        let output = Output()
        let drained = DispatchSemaphore(value: 0)
        let reader = pipe.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async {
            output.store(reader.readDataToEndOfFile())
            drained.signal()
        }

        guard exited.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            if exited.wait(timeout: .now() + terminationGrace) == .timedOut {
                // `SIGTERM` is ignorable, a command stuck in the kernel may
                // never act on it.
                kill(process.processIdentifier, SIGKILL)
            }
            throw Failure.timedOut
        }
        // A child the command left behind can keep the pipe open after the
        // command itself exited, so this wait is bounded too.
        guard drained.wait(timeout: .now() + terminationGrace) == .success else {
            throw Failure.timedOut
        }
        return output.data
    }
}
