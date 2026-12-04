import ImageIO
import UIKit
import XCTest
@testable import Legado

@MainActor
final class BookCoverPickerTests: XCTestCase {
    func testSelectedCoverImageIsDownsampledAndStoredAsJPEGData() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1800, height: 2400))
        let image = renderer.image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: CGSize(width: 1800, height: 2400)))
        }

        let dataURL = try BookCoverImageStore.dataURL(from: try XCTUnwrap(image.pngData()))

        XCTAssertTrue(dataURL.hasPrefix("data:image/jpeg;base64,"))
        let encoded = try XCTUnwrap(Data(base64Encoded: String(dataURL.dropFirst("data:image/jpeg;base64,".count))))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(encoded as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertLessThanOrEqual(max(decoded.width, decoded.height), 1_400)
    }

    func testCoverSearchRetainsDifferentSourcesAndEditionsOfTheSameBook() {
        var first = SearchBook(bookURL: "https://books.test/one", origin: "first", originName: "一", type: 0, name: "同一本书", author: "同一作者")
        first.coverURL = "https://images.test/first.jpg"
        var second = first
        second.origin = "second"
        second.coverURL = "https://images.test/second.jpg"
        var edition = first
        edition.bookURL += "/edition"
        edition.coverURL = "https://images.test/edition.jpg"

        let choices = BookCoverSearchModel.coverChoices(from: [
            .init(sourceID: first.origin, books: [first, edition, first], diagnostics: []),
            .init(sourceID: second.origin, books: [second], diagnostics: [])
        ])

        XCTAssertEqual(choices.map(\.coverURL), [first.coverURL, edition.coverURL, second.coverURL])
    }

    func testSelectedCoverRejectsInvalidAndOversizedData() {
        XCTAssertThrowsError(try BookCoverImageStore.dataURL(from: Data("不是图片".utf8)))
        XCTAssertThrowsError(try BookCoverImageStore.dataURL(from: Data(count: 32 * 1_024 * 1_024 + 1)))
    }
}
