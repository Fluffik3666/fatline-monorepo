import XCTest
@testable import Fatline

/// A sharper copy of a picture keeps a pinch where it was when it's the same shape (`PictureShape`).
final class PictureShapeTests: XCTestCase {
    func testASharperCopyRoundedApartIsTheSameShape() {
        XCTAssertTrue(PictureShape.same(1400.0 / 933, 3072.0 / 2048))
    }

    func testALongPanoramaCopyIsTheSameShape() {
        // 4000 × 200 and 1280 × 64.17: 20.0 and 19.948, 0.052 apart, under 1% of 20.
        XCTAssertTrue(PictureShape.same(20.0, 19.948))
        XCTAssertTrue(PictureShape.same(1.0 / 20.0, 1.0 / 19.948), "a tall one too")
    }

    func testAnotherPictureIsNotTheSameShape() {
        XCTAssertFalse(PictureShape.same(1.5, 1.0))
        XCTAssertFalse(PictureShape.same(0.05, 0.055), "a tall picture 10% wider is another shape, though 0.005 apart")
    }
}
