import Testing

@testable import StegeCore

struct LatestValueCoalescerTests {
    @Test func aValueWithNothingInFlightIsSentAtOnce() {
        var coalescer = LatestValueCoalescer<Int, Float>()
        #expect(coalescer.submit(0.5, for: 1) == 0.5)
    }

    /// A drag sends a value per step while the first write is still waiting on
    /// the monitor. Only the last one matters, the monitor has to end on the
    /// level the slider stopped at.
    @Test func severalValuesDuringOneWriteSendOnlyTheLast() {
        var coalescer = LatestValueCoalescer<Int, Float>()
        _ = coalescer.submit(0.1, for: 1)
        #expect(coalescer.submit(0.2, for: 1) == nil)
        #expect(coalescer.submit(0.3, for: 1) == nil)
        #expect(coalescer.submit(0.4, for: 1) == nil)
        #expect(coalescer.finish(for: 1) == 0.4)
        #expect(coalescer.finish(for: 1) == nil)
    }

    @Test func twoDisplaysDoNotDropEachOthersValues() {
        var coalescer = LatestValueCoalescer<Int, Float>()
        _ = coalescer.submit(0.1, for: 1)
        _ = coalescer.submit(0.9, for: 2)
        #expect(coalescer.submit(0.2, for: 1) == nil)
        #expect(coalescer.submit(0.8, for: 2) == nil)
        #expect(coalescer.finish(for: 1) == 0.2)
        #expect(coalescer.finish(for: 2) == 0.8)
    }

    @Test func aValueSetAfterTheWriteFinishedIsSent() {
        var coalescer = LatestValueCoalescer<Int, Float>()
        _ = coalescer.submit(0.1, for: 1)
        #expect(coalescer.finish(for: 1) == nil)
        #expect(coalescer.submit(0.7, for: 1) == 0.7)
    }
}
