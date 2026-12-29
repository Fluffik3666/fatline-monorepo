import UIKit
import XCTest
@testable import Fatline

/// A 12-megapixel camera picture made ready the long way (written at full quality, read back, written
/// again) and the app's way (drawn upright from its pixels, written once). Skipped unless you run it with
/// `TEST_RUNNER_FATLINE_BENCH=1 xcodebuild test … -only-testing:iPhoneTests/CameraPictureBenchmark`.
/// The Simulator's numbers say which is faster, not how fast a phone is.
final class CameraPictureBenchmark: XCTestCase {
    func testCameraPictureOldWayAndNew() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FATLINE_BENCH"] == "1", "a benchmark, run on purpose")
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let context = try XCTUnwrap(CGContext(data: nil, width: 4032, height: 3024, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        // Something with detail, so the JPEG has work to do.
        for y in stride(from: 0, to: 3024, by: 24) {
            for x in stride(from: 0, to: 4032, by: 24) {
                context.setFillColor(red: CGFloat(x % 255) / 255, green: CGFloat(y % 255) / 255, blue: CGFloat((x + y) % 255) / 255, alpha: 1)
                context.fill(CGRect(x: x, y: y, width: 24, height: 24))
            }
        }
        let pixels = try XCTUnwrap(context.makeImage())
        let photo = UIImage(cgImage: pixels, scale: 1, orientation: .right)

        func time(_ work: () -> Void) -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            work()
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        }
        var old: [Double] = []
        var new: [Double] = []
        for _ in 0..<5 {
            old.append(time {
                let data = photo.jpegData(compressionQuality: 1)!
                _ = NetworkImage(data: data)!
            })
            new.append(time { _ = NetworkImage(cgImage: pixels, orientation: .right)! })
        }
        let median: ([Double]) -> Double = { $0.sorted()[$0.count / 2] }
        let line = "camera picture, 4032x3024 turned right, median of 5: old \(Int(median(old))) ms, new \(Int(median(new))) ms"
        print(line)
        let attachment = XCTAttachment(string: line)
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
