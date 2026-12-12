import Foundation

public enum ComicReadingMode: Int, Codable, CaseIterable, Identifiable, Sendable {
    case vertical = 0
    case leftToRight = 1
    case rightToLeft = 2

    public static let preferenceKey = "comicReadingMode"

    public init(rawPreference: Int) {
        self = Self(rawValue: rawPreference) ?? .vertical
    }

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .vertical: "条漫滚动"
        case .leftToRight: "左右翻页"
        case .rightToLeft: "日漫（从右到左）"
        }
    }

    /// A negative direction targets the page to the left, a positive one the page to the right.
    public func horizontalStep(forVisualDirection direction: Int) -> Int {
        switch self {
        case .vertical: 0
        case .leftToRight: direction.signum()
        case .rightToLeft: -direction.signum()
        }
    }

    /// Dragging the content left reveals the page to the right and vice versa.
    public func horizontalStep(forSwipeDirection direction: Int) -> Int {
        -horizontalStep(forVisualDirection: direction)
    }
}

public enum HardwarePagingKey: Hashable, CaseIterable, Sendable {
    case upArrow, downArrow, leftArrow, rightArrow
    case pageUp, pageDown, space, enter
    case gamepadUp, gamepadDown, gamepadLeft, gamepadRight
    case gamepadLeftShoulder, gamepadRightShoulder, gamepadButtonA, gamepadButtonB
}

public struct HardwarePagingMapper: Sendable {
    public static func direction(for key: HardwarePagingKey, reversedHorizontal: Bool = false) -> Int? {
        switch key {
        case .leftArrow, .gamepadLeft: reversedHorizontal ? 1 : -1
        case .rightArrow, .gamepadRight: reversedHorizontal ? -1 : 1
        case .upArrow, .pageUp, .gamepadUp, .gamepadLeftShoulder, .gamepadButtonB: -1
        case .downArrow, .pageDown, .space, .enter, .gamepadDown, .gamepadRightShoulder, .gamepadButtonA: 1
        }
    }
}

public struct HardwarePagingThrottle: Sendable {
    private let minimumInterval: TimeInterval
    private var lastAccepted: TimeInterval?

    public init(minimumInterval: TimeInterval = 0.18) {
        self.minimumInterval = max(0, minimumInterval)
    }

    public mutating func shouldAccept(at time: TimeInterval) -> Bool {
        guard time.isFinite else { return false }
        // A clock moving backwards starts a new window. Dropped events never extend it.
        if let lastAccepted, time >= lastAccepted, time < lastAccepted + minimumInterval {
            return false
        }
        lastAccepted = time
        return true
    }
}
