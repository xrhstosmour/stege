import Foundation

/// What Stege may do with the calendar store, with the four states EventKit
/// reports reduced to the ones a view has to tell apart.
///
/// `writeOnly` is its own case because macOS 14 added it: it can add events
/// but not read any, so it is neither "denied" nor "full". Treating it as
/// either would hide the add button from someone who can use it, or tell
/// someone who chose it that access is off.
enum CalendarAccess: Equatable {
    /// Nothing asked yet. The system prompt is about to appear or is on
    /// screen, so no view says anything about it.
    case undetermined
    /// Refused by the user, or blocked by a profile.
    case denied
    case readWrite
    case writeOnly

    var canWrite: Bool { self == .readWrite || self == .writeOnly }

    /// Whether the popup explains why it cannot list events. Not
    /// `.undetermined`, which would show it behind the permission prompt on a
    /// first run. `.writeOnly` is included because an empty list there reads
    /// as a free day when events exist that Stege is not allowed to read.
    var showsNotice: Bool { self == .denied || self == .writeOnly }
}
