import Foundation
import Testing
import LegadoCore

struct ReaderInteractionPoliciesTests {
    @Test func comicPreferencesUseStableRawValues() throws {
        #expect(ComicReadingMode.preferenceKey == "comicReadingMode")
        #expect(ComicReadingMode.allCases.map(\.title) == ["条漫滚动", "左右翻页", "日漫（从右到左）"])
        for (raw, mode) in ComicReadingMode.allCases.enumerated() {
            #expect(mode.id == raw)
            #expect(ComicReadingMode(rawPreference: raw) == mode)
            let encoded = try JSONEncoder().encode(mode)
            #expect(encoded == Data(String(raw).utf8))
            let decoded = try JSONDecoder().decode(ComicReadingMode.self, from: encoded)
            #expect(decoded == mode)
        }
        #expect(ComicReadingMode(rawPreference: -1) == .vertical)
        #expect(ComicReadingMode(rawPreference: 3) == .vertical)
    }

    @Test func comicTapAndSwipeDirections() {
        let directions = [-1, 0, 1]
        let leftToRight = ComicReadingMode.leftToRight
        let rightToLeft = ComicReadingMode.rightToLeft
        #expect(directions.map(leftToRight.horizontalStep(forVisualDirection:)) == [-1, 0, 1])
        #expect(directions.map(rightToLeft.horizontalStep(forVisualDirection:)) == [1, 0, -1])
        #expect(directions.map(leftToRight.horizontalStep(forSwipeDirection:)) == [1, 0, -1])
        #expect(directions.map(rightToLeft.horizontalStep(forSwipeDirection:)) == [-1, 0, 1])
        #expect(directions.map(ComicReadingMode.vertical.horizontalStep(forVisualDirection:)) == [0, 0, 0])
    }

    @Test func onlyHorizontalArrowsAndDPadFollowMangaDirection() {
        let previous: Set<HardwarePagingKey> = [
            .upArrow, .leftArrow, .pageUp, .gamepadUp, .gamepadLeft, .gamepadLeftShoulder, .gamepadButtonB
        ]
        let next: Set<HardwarePagingKey> = [
            .downArrow, .rightArrow, .pageDown, .space, .enter, .gamepadDown, .gamepadRight,
            .gamepadRightShoulder, .gamepadButtonA
        ]
        let horizontal: Set<HardwarePagingKey> = [.leftArrow, .rightArrow, .gamepadLeft, .gamepadRight]
        #expect(previous.union(next) == Set(HardwarePagingKey.allCases))
        for key in HardwarePagingKey.allCases {
            let direction = previous.contains(key) ? -1 : 1
            let mangaDirection = horizontal.contains(key) ? -direction : direction
            #expect(HardwarePagingMapper.direction(for: key) == direction)
            #expect(HardwarePagingMapper.direction(for: key, reversedHorizontal: true) == mangaDirection)
        }
    }

    @Test func throttleRejectsBurstsUntilTheOriginalDeadline() {
        var throttle = HardwarePagingThrottle()
        let accepted = [1.0, 1.0, 1.17, 1.18, 1.19, 2.0].map { throttle.shouldAccept(at: $0) }
        #expect(accepted == [true, false, false, true, false, true])
    }

    @Test func throttleRecoversFromClockRollbackAndInvalidTimestamps() {
        var throttle = HardwarePagingThrottle(minimumInterval: 0.5)
        let accepted = [90.0, 2.0, .nan, .infinity, 2.4, 2.5].map { throttle.shouldAccept(at: $0) }
        #expect(accepted == [true, true, false, false, false, true])
    }
}
