import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum LocalServerError: Error, LocalizedError, Equatable, Sendable {
    case invalidPort
    case failedToStart(String)
    case unauthorized
    case writeDisabled
    case notFound(String)
    case badRequest(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPort: "端口需在 1024 到 65535 之间。"
        case .failedToStart(let detail): "无法启动本地服务：\(detail)"
        case .unauthorized: "身份验证失败，请检查 Bearer Token。"
        case .writeDisabled: "当前服务处于只读模式，请在 App 内开启「允许外部写入」。"
        case .notFound(let detail): detail
        case .badRequest(let detail): detail
        }
    }
}

public struct LocalServerConfiguration: Codable, Equatable, Sendable {
    public var port: UInt16 = 1122
    public var allowWrite: Bool = false
    public var requireToken: Bool = true
    public var exposeSourceSecrets: Bool = false
    public var keepScreenAwake: Bool = true
    public var bindLoopbackOnly: Bool = false

    public init(
        port: UInt16 = 1122,
        allowWrite: Bool = false,
        requireToken: Bool = true,
        exposeSourceSecrets: Bool = false,
        keepScreenAwake: Bool = true,
        bindLoopbackOnly: Bool = false
    ) {
        self.port = port
        self.allowWrite = allowWrite
        self.requireToken = requireToken
        self.exposeSourceSecrets = exposeSourceSecrets
        self.keepScreenAwake = keepScreenAwake
        self.bindLoopbackOnly = bindLoopbackOnly
    }

    public func validated() throws -> Self {
        guard port >= 1024 else { throw LocalServerError.invalidPort }
        return self
    }
}

public final class LocalServerConfigurationStore: @unchecked Sendable {
    public static let shared = LocalServerConfigurationStore()
    public static let key = "legado.localServerConfiguration.v1"

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var cachedData: Data?
    private var hasCachedValue = false
    private var cachedConfiguration = LocalServerConfiguration()

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var configuration: LocalServerConfiguration {
        let data = defaults.data(forKey: Self.key)
        lock.lock()
        if hasCachedValue, cachedData == data {
            let value = cachedConfiguration
            lock.unlock()
            return value
        }
        lock.unlock()

        let resolved: LocalServerConfiguration
        if let data, let decoded = try? JSONDecoder().decode(LocalServerConfiguration.self, from: data) {
            resolved = (try? decoded.validated()) ?? decoded
        } else {
            resolved = LocalServerConfiguration()
        }

        lock.lock()
        cachedData = data
        cachedConfiguration = resolved
        hasCachedValue = true
        lock.unlock()
        return resolved
    }

    public func save(_ value: LocalServerConfiguration) throws {
        let validated = try value.validated()
        let encoded = try JSONEncoder().encode(validated)
        defaults.set(encoded, forKey: Self.key)
        lock.lock()
        cachedData = encoded
        cachedConfiguration = validated
        hasCachedValue = true
        lock.unlock()
    }
}

public struct LocalServerAuditEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let method: String
    public let path: String
    public let operation: String
    public let statusCode: Int
    public let isWrite: Bool
    public let clientAddress: String
    public let summary: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        method: String,
        path: String,
        operation: String,
        statusCode: Int,
        isWrite: Bool,
        clientAddress: String,
        summary: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.method = method
        self.path = path
        self.operation = operation
        self.statusCode = statusCode
        self.isWrite = isWrite
        self.clientAddress = clientAddress
        self.summary = summary
    }
}

public enum LocalServerNetworkInfo {
    public static func generateBearerToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        var rng = SystemRandomNumberGenerator()
        for index in bytes.indices {
            bytes[index] = UInt8.random(in: 0...255, using: &rng)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Returns the device's primary non-loopback IPv4 LAN address (preferring Wi-Fi `en0`).
    public static func primaryLANIPv4Address() -> String? {
        #if canImport(Darwin)
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var preferred: String?
        var fallback: String?

        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ipBytes = hostBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            let ip = String(decoding: ipBytes, as: UTF8.self)
            guard !ip.isEmpty, !ip.hasPrefix("169.254.") else { continue }

            let name = String(cString: current.pointee.ifa_name)
            if name == "en0" {
                preferred = ip
                break
            } else if name.hasPrefix("en"), preferred == nil {
                preferred = ip
            } else if fallback == nil {
                fallback = ip
            }
        }
        return preferred ?? fallback
        #else
        return nil
        #endif
    }
}
