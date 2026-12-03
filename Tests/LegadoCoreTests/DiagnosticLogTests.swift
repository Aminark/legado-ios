import Foundation
import Testing
@testable import LegadoCore

struct DiagnosticLogTests {
    @Test func boundedJournalSurvivesRelaunchAndCanBeCleared() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory, maximumEntries: 2, isEnabled: { true })
        log.record(category: "test", message: "first")
        log.record(.warning, category: "test", message: "second")
        log.record(.error, category: "test", message: "third")
        try await log.flush()
        let restored = DiagnosticLog(directory: directory, maximumEntries: 2, isEnabled: { true })
        #expect(restored.snapshot().map(\.message) == ["third", "second"])
        #expect(restored.export().contains("[ERROR] [test] third"))
        #expect(!restored.export().contains("first"))
        try restored.clear()
        #expect(restored.snapshot().isEmpty)
        #expect(DiagnosticLog(directory: directory).snapshot().isEmpty)
    }

    @Test func concurrentBurstIsVisibleImmediatelyAndPersistsInTheSameOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory, maximumEntries: 64, isEnabled: { true })
        await withTaskGroup(of: Void.self) { group in
            for number in 0..<256 {
                group.addTask { log.record(category: "test", message: "entry \(number)") }
            }
        }
        let snapshot = log.snapshot()
        #expect(snapshot.count == 64)
        #expect(Set(snapshot.map(\.message)).count == 64)
        try await expectPersisted(snapshot, in: directory)
    }

    @Test func clearDiscardsUnwrittenEntriesAndKeepsTheNextBatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory, isEnabled: { true })
        log.record(category: "test", message: "saved")
        try await log.flush()
        log.record(category: "test", message: "pending")
        try log.clear()
        #expect(log.snapshot().isEmpty)
        #expect(DiagnosticLog(directory: directory).snapshot().isEmpty)

        log.record(category: "test", message: "after clear")
        try await expectPersisted(log.snapshot(), in: directory)
        #expect(DiagnosticLog(directory: directory).snapshot().map(\.message) == ["after clear"])
    }

    @Test func failedFlushRetainsEntriesForTheNextWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory)
        let log = DiagnosticLog(directory: directory, isEnabled: { true })
        log.record(category: "test", message: "keep on failure")

        await #expect(throws: (any Error).self) { try await log.flush() }
        #expect(log.snapshot().map(\.message) == ["keep on failure"])

        try FileManager.default.removeItem(at: directory)
        try await expectPersisted(log.snapshot(), in: directory)
    }

    @Test func disabledLoggingAndSensitiveRequestFields() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disabled = DiagnosticLog(directory: directory, isEnabled: { false })
        disabled.record(category: "JS", message: "secret")
        #expect(disabled.snapshot().isEmpty)
        let log = DiagnosticLog(directory: directory, isEnabled: { true })
        var request = URLRequest(url: URL(string: "https://user:pass@example.com/chapter?token=TOP_SECRET#private")!)
        request.setValue("Bearer PRIVATE_HEADER", forHTTPHeaderField: "Authorization")
        request.httpBody = Data("PRIVATE_BODY".utf8)
        log.network(request, status: 200, startedAt: Date())
        log.record(category: "JS", message: "token=PRIVATE_TOKEN password=PRIVATE_PASS https://example.com/?key=PRIVATE_QUERY")
        log.record(category: "JS", message: "Authorization: Bearer PRIVATE_AUTH")
        log.record(category: "JS", message: #"{"password": "PRIVATE_JSON"}"#)
        let exported = log.export()
        for secret in ["TOP_SECRET", "private", "user:pass", "PRIVATE_HEADER", "PRIVATE_BODY", "PRIVATE_TOKEN", "PRIVATE_PASS", "PRIVATE_QUERY", "PRIVATE_AUTH", "PRIVATE_JSON"] {
            #expect(!exported.contains(secret))
        }
        #expect(exported.contains("https://example.com/chapter"))
        try await log.flush()
        #expect(DiagnosticLog(directory: directory).export() == exported)
    }

    private func expectPersisted(_ entries: [DiagnosticLogEntry], in directory: URL) async throws {
        let expected = entries.map(\.id)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        var persisted: [UUID]
        repeat {
            persisted = DiagnosticLog(directory: directory).snapshot().map(\.id)
            if persisted == expected { return }
            try await clock.sleep(for: .milliseconds(25))
        } while clock.now < deadline
        #expect(persisted == expected)
    }
}
