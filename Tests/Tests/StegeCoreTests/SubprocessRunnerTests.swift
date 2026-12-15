import Foundation
import Testing

@testable import StegeCore

struct SubprocessRunnerTests {
    /// The bug this exists for: a window manager call that never returns.
    /// The command sleeps far longer than the timeout, so returning inside a
    /// few seconds is only possible if the runner killed it.
    @Test func aHungCommandIsTerminatedAtTheTimeout() {
        let start = Date()
        #expect(throws: SubprocessRunner.Failure.timedOut) {
            try SubprocessRunner.run(
                executablePath: "/bin/sleep", arguments: ["30"], timeout: 0.3)
        }
        #expect(Date().timeIntervalSince(start) < 5)
    }

    /// `aerospace list-windows` JSON can pass the 64 KB pipe buffer. A runner
    /// that waited for the exit before reading would block the command on a
    /// full pipe and then time out, so a complete result proves the output is
    /// drained while the process runs.
    @Test func outputLargerThanThePipeBufferIsReturnedWhole() throws {
        let data = try SubprocessRunner.run(
            executablePath: "/usr/bin/head",
            arguments: ["-c", "300000", "/dev/zero"], timeout: 10)
        #expect(data.count == 300_000)
    }
}
