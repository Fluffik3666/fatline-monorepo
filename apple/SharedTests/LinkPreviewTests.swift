import XCTest
@testable import Fatline

/// The link card a network post gets: which link, and what the page says about itself.
final class LinkPreviewTests: XCTestCase {
    func testTheFirstSecureLinkBecomesTheCard() {
        XCTAssertEqual(LinkPreview.firstLink(in: "Lunch at https://example.com/menu today")?.absoluteString, "https://example.com/menu")
        XCTAssertEqual(LinkPreview.firstLink(in: "Lunch at example.com/menu")?.absoluteString, "https://example.com/menu", "a bare address gets https")
        XCTAssertEqual(LinkPreview.firstLink(in: "http://plain.example.com then https://b.example.com")?.absoluteString, "https://b.example.com",
                       "a link typed with http stays text")
        XCTAssertNil(LinkPreview.firstLink(in: "No links here."))
    }

    func testAPageNamesItselfWithItsTagsOrItsTitle() {
        let tagged = LinkPreview.parse(#"<head><title>Plain</title><meta property="og:title" content="Tom &amp; Jerry"><meta name="description" content='A &quot;cat&quot;'></head>"#)
        XCTAssertEqual(tagged, LinkPreview(title: "Tom & Jerry", description: "A \"cat\""))
        XCTAssertEqual(LinkPreview.parse("<title> Only a title </title>"), LinkPreview(title: "Only a title", description: nil))
        XCTAssertEqual(LinkPreview.parse("<p>nothing</p>"), LinkPreview(title: nil, description: nil))
    }

    /// x.com's tags for a post, as it sends them: the text in `og:description` with its line breaks,
    /// `content` before `property`, and a second, stand-in picture.
    func testAPostOnXGivesItsAuthorTextAndPicture() {
        let post = LinkPreview.parse("""
        <title>Ada Lovelace on X: &quot;Found a great bakery today.

        Bread, rolls, pies&quot; / X</title><meta property="og:title" content="Ada Lovelace (@ada) on X"/><meta property="og:description" content="Found a great bakery today.

        Bread, rolls, pies, tarts, cakes

        Open early on weekends."/><meta content="https://pbs.twimg.com/profile_images/1/a_400x400.png" property="og:image"/><meta content="https://abs.twimg.com/og/default-og.jpg" name="og:image:fallback" property="og:image"/>
        """)
        XCTAssertEqual(post.title, "Ada Lovelace (@ada) on X")
        XCTAssertEqual(post.description, "Found a great bakery today. Bread, rolls, pies, tarts, cakes Open early on weekends.",
                       "line breaks become spaces")
        XCTAssertEqual(post.image?.absoluteString, "https://pbs.twimg.com/profile_images/1/a_400x400.png", "the first picture, not the stand-in")
    }

    /// Read from the post's own address, the text keeps its lines, for the card that shows it as a post. Any
    /// other page's description stays on one line.
    func testAPostOnXKeepsItsLines() {
        let html = #"<meta property="og:title" content="Ada Lovelace (@ada) on X"/><meta property="og:description" content="Found a great bakery today.\#n\#nBread, rolls, pies, tarts, cakes\#n\#n\#n\#nOpen early   on weekends.  "/>"#
        XCTAssertEqual(LinkPreview.parse(html, base: URL(string: "https://x.com/ada/status/1")).description,
                       "Found a great bakery today.\n\nBread, rolls, pies, tarts, cakes\n\nOpen early on weekends.",
                       "one blank line at most, spaces collapsed")
        XCTAssertEqual(LinkPreview.parse(html, base: URL(string: "https://example.com/ada/status/1")).description,
                       "Found a great bakery today. Bread, rolls, pies, tarts, cakes Open early on weekends.")
        XCTAssertEqual(LinkPreview.networkText(" a \r\nb\t c\u{2028}d \n", lineBreaks: true), "a\nb cd")
        XCTAssertNil(LinkPreview.networkText("\n\n \u{200B}", lineBreaks: true))
    }

    func testATagIsReadAttributeByAttribute() {
        XCTAssertEqual(LinkPreview.parse(#"<META NAME="Description" CONTENT="a -> b, then c > d">"#).description, "a -> b, then c > d",
                       "a > inside a value doesn't end the tag")
        XCTAssertEqual(LinkPreview.parse(#"<meta property="og:title" content=""><meta name="twitter:title" content="Second">"#).title, "Second",
                       "an empty tag passes to the next name")
        XCTAssertEqual(LinkPreview.parse(#"<meta property=og:title content=Bare>"#).title, "Bare")
        XCTAssertEqual(LinkPreview.parse(#"<meta name="author" content="og:title"><meta itemprop="og:title" content="No">"#), LinkPreview(title: nil, description: nil),
                       "only property and name say which tag it is")
    }

    func testALinkAtTheEndIsLeftOutWhenItsCardShows() {
        let page = "https://x.com/someone/status/1"
        func says(_ text: String, _ links: String...) -> String { LinkPreview.trimmingTrailing(links: links, from: text) }
        XCTAssertEqual(says(page, page), "", "only the link")
        XCTAssertEqual(says("Look at this\n\n\(page) ", page), "Look at this")
        XCTAssertEqual(says("see x.com/someone/status/1", page), "see", "typed without https, as the app sends it with")
        XCTAssertEqual(says("\(page) is the one", page), "\(page) is the one", "a link in the middle stays")
        XCTAssertEqual(says("see \(page).", page), "see \(page).", "and one with a full stop after it")
        XCTAssertEqual(says("see \(page)"), "see \(page)", "no card, so the link is all there is")
        XCTAssertEqual(says("see \(page)?s=20", page), "see \(page)?s=20", "a card for another link")
        XCTAssertEqual(says("two https://example.com/menu \(page)", page), "two https://example.com/menu", "one link at a time")
        XCTAssertEqual(says("", page), "")
    }

    func testPagesAreAskedForAsSignalAsks() {
        XCTAssertEqual(LinkPreview.session.configuration.httpAdditionalHeaders?["User-Agent"] as? String, "WhatsApp/2")
    }

    /// Every `<meta` in a page of unclosed ones, or a tag of one endless word, used to be read to the end.
    func testAPageMadeToBeSlowIsReadQuickly() {
        let size = 512 * 1024
        let tag = #"<meta property="og:title" content="Here">"#
        for filler in ["<meta ", "<meta \"", "a"] {
            let started = ContinuousClock.now
            let page = tag + String(repeating: filler, count: size / filler.utf8.count)
            XCTAssertEqual(LinkPreview.parse(page).title, "Here")
            XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), filler)
        }
        let started = ContinuousClock.now
        let long = String(repeating: "<meta " + String(repeating: "a", count: 16_000) + ">", count: 32)
        XCTAssertEqual(LinkPreview.parse(tag + long).title, "Here")
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
    }
}
