import Testing

@testable import StegeCore

struct CalendarAccessTests {
    @Test(arguments: [
        (CalendarAccess.undetermined, false, false),
        (.denied, false, true),
        (.readWrite, true, false),
        (.writeOnly, true, true),
    ])
    func eachStateAllowsWhatItShould(
        access: CalendarAccess, canWrite: Bool, showsNotice: Bool
    ) {
        #expect(access.canWrite == canWrite)
        #expect(access.showsNotice == showsNotice)
    }
}
