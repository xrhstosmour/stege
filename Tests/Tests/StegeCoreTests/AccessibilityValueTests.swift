import ApplicationServices
import Testing

@testable import StegeCore

struct AccessibilityValueTests {
    @Test func readsAPointFromAPointValue() {
        var point = CGPoint(x: 12, y: 34)
        let value = AXValueCreate(.cgPoint, &point)
        #expect(AccessibilityValue.point(value) == CGPoint(x: 12, y: 34))
    }

    @Test func readsASizeFromASizeValue() {
        var size = CGSize(width: 640, height: 480)
        let value = AXValueCreate(.cgSize, &size)
        #expect(AccessibilityValue.size(value) == CGSize(width: 640, height: 480))
    }

    @Test func rejectsAValueThatIsNotAnAXValue() {
        let value: CFTypeRef = "not a value" as CFString
        #expect(AccessibilityValue.point(value) == nil)
        #expect(AccessibilityValue.size(value) == nil)
    }

    @Test func rejectsAMissingValue() {
        #expect(AccessibilityValue.point(nil) == nil)
        #expect(AccessibilityValue.size(nil) == nil)
    }
}
