import XCTest
@testable import Fatline

/// A story's picture zooms about the fingers, between 1× and 4×, and never shows its edge.
final class StoryPinchTests: XCTestCase {
    private let size = CGSize(width: 402, height: 874)

    func testScaleStaysBetweenOneAndFour() {
        let center = CGPoint(x: 201, y: 437)
        XCTAssertEqual(StoryPinchMath.zoom(anchor: center, location: center, scale: 0.4, size: size), .none)
        XCTAssertEqual(StoryPinchMath.zoom(anchor: center, location: center, scale: 9, size: size).scale, StoryPinchMath.maxScale)
    }

    func testThePointUnderTheFingersStaysUnderThem() {
        let anchor = CGPoint(x: 150, y: 400)
        let zoom = StoryPinchMath.zoom(anchor: anchor, location: anchor, scale: 2, size: size)
        // Scaled about the center and moved: where the anchor lands now.
        let landed = CGPoint(x: size.width / 2 + zoom.scale * (anchor.x - size.width / 2) + zoom.offset.width,
                             y: size.height / 2 + zoom.scale * (anchor.y - size.height / 2) + zoom.offset.height)
        XCTAssertEqual(landed.x, anchor.x, accuracy: 0.001)
        XCTAssertEqual(landed.y, anchor.y, accuracy: 0.001)
    }

    func testTwoFingersMovingPanThePicture() {
        let anchor = CGPoint(x: 201, y: 437)
        let still = StoryPinchMath.zoom(anchor: anchor, location: anchor, scale: 3, size: size)
        let moved = StoryPinchMath.zoom(anchor: anchor, location: CGPoint(x: 231, y: 417), scale: 3, size: size)
        XCTAssertEqual(moved.offset.width - still.offset.width, 30, accuracy: 0.001)
        XCTAssertEqual(moved.offset.height - still.offset.height, -20, accuracy: 0.001)
    }

    func testNoEdgeComesInsideTheStory() {
        let corners = [CGPoint(x: 0, y: 0), CGPoint(x: size.width, y: 0), CGPoint(x: 0, y: size.height), CGPoint(x: size.width, y: size.height)]
        for scale in [1, 1.5, 2.5, 4] as [CGFloat] {
            for anchor in corners {
                for location in corners {
                    let zoom = StoryPinchMath.zoom(anchor: anchor, location: location, scale: scale, size: size)
                    let half = CGSize(width: zoom.scale * size.width / 2, height: zoom.scale * size.height / 2)
                    // The picture's edges, which must stay at or past the story's.
                    XCTAssertLessThanOrEqual(size.width / 2 - half.width + zoom.offset.width, 0.001)
                    XCTAssertGreaterThanOrEqual(size.width / 2 + half.width + zoom.offset.width, size.width - 0.001)
                    XCTAssertLessThanOrEqual(size.height / 2 - half.height + zoom.offset.height, 0.001)
                    XCTAssertGreaterThanOrEqual(size.height / 2 + half.height + zoom.offset.height, size.height - 0.001)
                }
            }
        }
    }

    func testAtOneTimesNothingMoves() {
        let zoom = StoryPinchMath.zoom(anchor: CGPoint(x: 10, y: 10), location: CGPoint(x: 300, y: 700), scale: 1, size: size)
        XCTAssertEqual(zoom, .none)
    }
}
