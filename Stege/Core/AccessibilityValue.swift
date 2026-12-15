import ApplicationServices

/// Reads a position or a size out of what Accessibility returned for it.
///
/// An application can answer a position or size query with any type, and
/// `as! AXValue` on that traps and takes the whole bar down with it. The type
/// is checked first, so a window whose application answers oddly is skipped
/// instead.
enum AccessibilityValue {
    static func point(_ value: CFTypeRef?) -> CGPoint? {
        var point = CGPoint.zero
        guard let axValue = axValue(value),
            AXValueGetValue(axValue, .cgPoint, &point)
        else { return nil }
        return point
    }

    static func size(_ value: CFTypeRef?) -> CGSize? {
        var size = CGSize.zero
        guard let axValue = axValue(value),
            AXValueGetValue(axValue, .cgSize, &size)
        else { return nil }
        return size
    }

    private static func axValue(_ value: CFTypeRef?) -> AXValue? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        return (value as! AXValue)
    }
}
