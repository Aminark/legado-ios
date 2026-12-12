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

    func testImageFileReadRejectsOversizedInputAtTheReadBoundary() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = Data([1, 2, 3])
        try bytes.write(to: url)
        let file = SecurityScopedImportURL(url: url)
        XCTAssertEqual(try file.readData(maximumSize: 3), bytes)
        XCTAssertThrowsError(try file.readData(maximumSize: 2)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadTooLarge)
        }
        XCTAssertThrowsError(try BookCoverInput.photo(Data(count: BookCoverInput.maximumImageBytes + 1)).dataURL()) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadTooLarge)
        }
    }

    func testCancelledInputStopsBeforeDecoding() async {
        let processing = Task { try BookCoverInput.photo(Data([1, 2, 3])).dataURL() }
        processing.cancel()
        do {
            _ = try await processing.value
            XCTFail("Cancelled processing must not produce a cover")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}

final class BookshelfGridLayoutTests: XCTestCase {
    func testAutomaticGridAdaptsToTheUsableWindowWidth() {
        let widths: [CGFloat] = [390, 780, 630, 320, 390, 1024]
        let counts = widths.map {
            BookshelfGridLayout.columnCount(for: BookshelfGridLayout.automatic, width: $0, accessibility: false)
        }
        XCTAssertEqual(counts, [3, 6, 5, 2, 3, 6])
    }

    func testExplicitGridKeepsItsCountAndAccessibilityLimitsAllGrids() {
        for count in 2...6 {
            for width: CGFloat in [390, 780] {
                let layout = "grid\(count)"
                XCTAssertEqual(BookshelfGridLayout.columnCount(for: layout, width: width, accessibility: false), count)
                XCTAssertEqual(BookshelfGridLayout.columnCount(for: layout, width: width, accessibility: true), 2)
            }
        }
        XCTAssertEqual(BookshelfGridLayout.columnCount(for: BookshelfGridLayout.automatic, width: 780, accessibility: true), 2)
    }
}
