import Foundation
import Network

/// One retry budget per spoken part. Resuming after a pause keeps the same
/// budget. Moving to another part starts a new one.
struct SpeechRecovery {
    private(set) var attempts = 0
    private(set) var elapsed: TimeInterval = 0
    static let limit = 3

    mutating func remember(_ time: Double) {
        if time.isFinite && time > 0 { elapsed = max(elapsed, time) }
    }

    mutating func nextDelay(for error: Error) -> TimeInterval? {
        guard Self.isTransient(error), attempts < Self.limit else { return nil }
        let delay = [0.6, 1.5, 3.5][attempts]
        attempts += 1
        return delay
    }

    static func isTransient(_ error: Error) -> Bool {
        if let error = error as? HTTPClientError {
            let code: Int
            switch error {
            case .statusResponse(let response): code = response.statusCode
            case .statusCode(let status): code = status
            case .nonHTTPResponse: return false
            }
            return [408, 500, 502, 503, 504].contains(code)
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            return [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                    .dnsLookupFailed, .notConnectedToInternet, .secureConnectionFailed]
                .contains(URLError.Code(rawValue: ns.code))
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSURLErrorDomain { return isTransient(underlying) }
        return false
    }

    static func wait(_ delay: TimeInterval) async throws {
        // A satisfied initial path isn't a recovery. Only a transition from
        // offline to online may wake us before the backoff expires.
        let monitor = NWPathMonitor()
        let paths = AsyncStream<Bool> { continuation in
            monitor.pathUpdateHandler = { path in continuation.yield(path.status == .satisfied) }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        defer { monitor.cancel() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var disconnected = false
                for await connected in paths {
                    if connected && disconnected { break }
                    disconnected = !connected
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                // During a longer outage, let the path recover before spending
                // an attempt. A monitor which never fires cannot hang playback.
                if monitor.currentPath.status == .unsatisfied {
                    try await Task.sleep(nanoseconds: 8_000_000_000)
                }
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
        try Task.checkCancellation()
    }
}
