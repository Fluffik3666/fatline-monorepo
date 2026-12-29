import XCTest
@testable import Fatline

/// Which card a link gets. The web app's `isWide` and `xPost` follow the same rules
/// (network/test/web-lib.test.ts).
final class LinkCardTests: XCTestCase {
    private let picture = URL(string: "https://pine.example/media/p1/display?e=1&s=x")!

    private func card(_ link: String, title: String? = "A page", description: String? = nil, image: Bool = true,
                      width: Int? = nil, height: Int? = nil) -> NetworkModel.LinkCard {
        NetworkModel.LinkCard(url: URL(string: link)!, title: title, description: description, image: image ? picture : nil,
                              width: width, height: height)
    }

    func testAWidePictureGoesAcrossTheTop() {
        XCTAssertTrue(card("https://github.com/a/b", width: 1200, height: 630).isWide)
        XCTAssertFalse(card("https://example.com/", width: 512, height: 512).isWide, "a square stays beside the words")
        XCTAssertFalse(card("https://example.com/", width: 300, height: 150).isWide, "too small to stretch")
        XCTAssertFalse(card("https://example.com/", width: 1080, height: 1350).isWide, "a tall one")
        XCTAssertFalse(card("https://example.com/").isWide, "an older network says no size")
        XCTAssertFalse(card("https://example.com/", image: false, width: 1200, height: 630).isWide)
    }

    func testAPostOnXShowsAsAPost() throws {
        let text = try XCTUnwrap(card("https://x.com/ada/status/1", title: "Ada Lovelace (@ada) on X",
                                      description: "Found a great bakery today.\n\nBread", width: 400, height: 400).xPost)
        XCTAssertEqual(text, XPost(url: URL(string: "https://x.com/ada/status/1")!, title: "Ada Lovelace (@ada) on X",
                                   description: "Found a great bakery today.\n\nBread", image: picture, width: 400, height: 400))
        XCTAssertEqual([text.name, text.handle], ["Ada Lovelace", "ada"])
        XCTAssertEqual(text.avatar, picture, "a 400-pixel square is the author's picture")
        XCTAssertNil(text.photo)

        let photo = try XCTUnwrap(card("https://twitter.com/TheEllenShow/status/440322224407314432?s=20", title: "The Ellen Show (@TheEllenShow) on X",
                                       description: "Best photo ever.", width: 1920, height: 1080).xPost)
        XCTAssertEqual(photo.photo, picture, "a wide one is the post's photo")
        XCTAssertNil(photo.avatar)
        XCTAssertEqual(card("https://x.com/a/status/2", title: "A (@a) on X").xPost?.avatar, picture, "no size: taken as the author's")

        XCTAssertNil(card("https://x.com/ada", title: "Ada Lovelace (@ada) on X").xPost, "a profile isn't a post")
        XCTAssertNil(card("https://example.com/ada/status/1", title: "Ada Lovelace (@ada) on X").xPost)
        XCTAssertNil(card("https://x.com/ada/status/1", title: "X").xPost, "a title X didn't write")
    }
}
