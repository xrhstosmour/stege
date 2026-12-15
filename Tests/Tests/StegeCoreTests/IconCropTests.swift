import CoreGraphics
import Testing

@testable import StegeCore

struct IconCropTests {
    private let canvas = CGSize(width: 128, height: 128)

    /// Measured on every application running on a macOS 26 machine: the
    /// opaque area of a 128 pixel icon spans about x 10 to 117 and y 11 to
    /// 119.
    @Test func aMacOS26TileIsCroppedToItsOpaqueArea() {
        let crop = IconCrop.square(
            canvas: canvas, opaque: CGRect(x: 10, y: 11, width: 107, height: 108))
        #expect(crop == CGRect(x: 9, y: 11, width: 108, height: 108))
    }

    /// Icons from older SDKs and Electron applications can fill the square
    /// already, and cropping them would cut into the artwork.
    @Test func anIconFillingItsSquareIsLeftWhole() {
        let crop = IconCrop.square(canvas: canvas, opaque: CGRect(origin: .zero, size: canvas))
        #expect(crop == CGRect(origin: .zero, size: canvas))
    }

    /// A wide shape gets a square around its longer side, so the crop never
    /// cuts into the content.
    @Test func aWideShapeGetsASquareAroundItsLongerSide() {
        let opaque = CGRect(x: 8, y: 40, width: 112, height: 40)
        let crop = IconCrop.square(canvas: canvas, opaque: opaque)
        #expect(crop == CGRect(x: 8, y: 4, width: 112, height: 112))
        #expect(crop.contains(opaque))
    }

    @Test func aTallShapeGetsASquareAroundItsLongerSide() {
        let opaque = CGRect(x: 50, y: 8, width: 30, height: 112)
        let crop = IconCrop.square(canvas: canvas, opaque: opaque)
        #expect(crop == CGRect(x: 9, y: 8, width: 112, height: 112))
        #expect(crop.contains(opaque))
    }

    /// Centring on a shape near an edge would push the square off the canvas,
    /// so it slides back in and still holds the whole shape.
    @Test func aShapeNearAnEdgeSlidesTheSquareBackInside() {
        let opaque = CGRect(x: 0, y: 70, width: 50, height: 56)
        let crop = IconCrop.square(canvas: canvas, opaque: opaque)
        #expect(crop == CGRect(x: 0, y: 70, width: 56, height: 56))
        #expect(crop.contains(opaque))
    }

    @Test func aShapeAgainstTheFarCornerStaysInsideTheCanvas() {
        let opaque = CGRect(x: 100, y: 100, width: 28, height: 28)
        let crop = IconCrop.square(canvas: canvas, opaque: opaque)
        #expect(crop == CGRect(x: 100, y: 100, width: 28, height: 28))
        #expect(CGRect(origin: .zero, size: canvas).contains(crop))
    }

    @Test func anEmptyImageKeepsTheWholeCanvas() {
        #expect(
            IconCrop.square(canvas: canvas, opaque: nil)
                == CGRect(origin: .zero, size: canvas))
        #expect(
            IconCrop.square(canvas: canvas, opaque: .zero)
                == CGRect(origin: .zero, size: canvas))
    }

    /// A stray pixel is noise, and blowing it up to fill the box would draw
    /// a smear.
    @Test func aNearlyEmptyImageKeepsTheWholeCanvas() {
        let crop = IconCrop.square(
            canvas: canvas, opaque: CGRect(x: 60, y: 60, width: 3, height: 2))
        #expect(crop == CGRect(origin: .zero, size: canvas))
    }
}
