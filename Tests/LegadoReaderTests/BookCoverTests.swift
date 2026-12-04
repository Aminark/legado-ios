import UIKit
import XCTest
@testable import Legado

@MainActor
final class BookCoverTests: XCTestCase {
    func testPhotoFileAndSourceChoicesProduceOfflineThumbnails() async throws {
        let size = CGSize(width: 800, height: 1200)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let data = UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.blue.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let preview = await BookCoverCache.load(remoteURL: "data:image/png;base64," + data.base64EncodedString(),
                                                source: nil, bookURL: nil, maxPixelSize: BookCoverInput.maxPixels)
        let inputs: [BookCoverInput] = [.photo(data), .file(url), .image(try XCTUnwrap(preview))]
        for input in inputs {
            let stored = try XCTUnwrap(input.dataURL())
            XCTAssertTrue(stored.hasPrefix("data:image/jpeg;base64,"))
            let image = await BookCoverCache.load(remoteURL: stored, source: nil, bookURL: nil, maxPixelSize: 1200)
            XCTAssertEqual(image?.size, CGSize(width: 480, height: 720))
        }
        XCTAssertThrowsError(try BookCoverInput.photo(Data("invalid".utf8)).dataURL())
        XCTAssertNil(try BookCoverInput.original.dataURL())
    }
}
