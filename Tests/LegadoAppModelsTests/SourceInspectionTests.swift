import Foundation
import Testing
import LegadoCore
@testable import LegadoAppModels

private actor InspectionHTTP: HTTPTransport {
    private var hits: [String: Int] = [:]
    private var holding = false
    func hold() { holding = true }
    func release() { holding = false }
    func count(_ host: String) -> Int { hits[host, default: 0] }
    func data(for request: URLRequest) async throws -> HTTPResponse {
        let url = try #require(request.url)
        let name = try #require(url.host)
        hits[name, default: 0] += 1
        while holding, name == "slow.invalid" { try await Task.sleep(nanoseconds: 10_000_000) }
        if name == "broken.invalid" { throw URLError(.cannotConnectToHost) }
        let contents = name == "none.invalid" ? "[]" : #"[{"n":"River","u":"/river"}]"#
        return HTTPResponse(data: Data(contents.utf8), statusCode: 200, headers: [:], finalURL: url)
    }
}

@MainActor
struct SourceInspectionTests {
    private func source(_ host: String) -> BookSource {
        var value = BookSource(bookSourceUrl: "https://\(host).invalid", bookSourceName: host)
        value.searchUrl = "/find?x={{key}}"
        value.ruleSearch = .init(bookList: "$[*]", name: "$.n", bookUrl: "$.u")
        return value
    }

    private func waitForSlow(_ http: InspectionHTTP) async throws {
        for _ in 0..<500 {
            if await http.count("slow.invalid") > 0 { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw URLError(.timedOut)
    }

    @Test func quickTestRetainsOtherResultsWhenRetryingASelection() async {
        let transport = InspectionHTTP()
        let inputs = [source("first"), source("none"), source("broken"), BookSource(bookSourceUrl: "other", bookSourceName: "跳过")]
        let job = SourceInspection(mode: .quick, directory: nil, transport: transport)
        job.start(inputs, keyword: "song")
        await job.waitForCompletion()
        #expect(inputs.map { job.group(for: $0.id) } == [.passed, .missed, .failed, .skipped])
        job.start([inputs[1]], keyword: "song", retest: true)
        await job.waitForCompletion()
        #expect(job.journal.phase == .complete)
        #expect(job.journal.results.count == 4)
        #expect(await transport.count("first.invalid") == 1)
        #expect(await transport.count("none.invalid") == 2)
    }

    @Test func stoppingDuringSetupAndRetryingDoesNotRequeueOtherSources() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = InspectionHTTP()
        let inputs = [source("none"), source("slow")]
        let job = SourceInspection(mode: .quick, directory: directory, transport: transport)
        job.start(inputs, keyword: "islands")
        job.stop()
        await job.waitForCompletion()
        let next = SourceInspection(mode: .quick, directory: directory, transport: transport)
        next.updateCatalog(SourceCatalogIndex(sources: inputs).sourcesByID)
        await next.waitForCompletion()
        #expect(next.journal.phase == .stopped)
        #expect(next.journal.results.isEmpty)
        next.start([inputs[0]], keyword: "islands", retest: true)
        await next.waitForCompletion()
        #expect(next.journal.phase == .complete)
        #expect(next.journal.order == [inputs[0].id])
        #expect(await transport.count("none.invalid") == 1)
        #expect(await transport.count("slow.invalid") == 0)
    }

    @Test func stoppingBeforeRelaunchDoesNotContactTheServerUntilResumed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = InspectionHTTP()
        await transport.hold()
        let inputs = [source("none"), source("slow")]
        let first = SourceInspection(mode: .deep, directory: directory, transport: transport)
        first.start(inputs, keyword: "open")
        try await waitForSlow(transport)
        first.stop()
        await first.flush()
        let second = SourceInspection(mode: .deep, directory: directory, transport: transport)
        second.updateCatalog(SourceCatalogIndex(sources: inputs).sourcesByID)
        await second.waitForCompletion()
        #expect(second.journal.phase == .stopped)
        #expect(second.group(for: inputs[0].id) == .missed)
        #expect(await transport.count("slow.invalid") == 1)
        await transport.release()
        second.resume()
        await second.waitForCompletion()
        #expect(second.journal.phase == .complete)
        #expect(await transport.count("none.invalid") == 1)
        #expect(await transport.count("slow.invalid") >= 2)
    }

    @Test func restartOnlyRunsUnfinishedChecksAndRejectsReplacedRules() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = InspectionHTTP()
        await transport.hold()
        var inputs = [source("none"), source("slow"), source("edited")]
        let job = SourceInspection(mode: .deep, directory: root, transport: transport)
        job.start(inputs, keyword: "open")
        try await waitForSlow(transport)
        await job.flush()
        let saved = root.appendingPathComponent("copy")
        try FileManager.default.copyItem(at: root.appendingPathComponent("deep-v1.json"), to: saved)
        job.stop()
        await job.flush()
        let destination = root.appendingPathComponent("restart")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: saved, to: destination.appendingPathComponent("deep-v1.json"))
        await transport.release()
        inputs[2].searchUrl = "/changed"
        let next = SourceInspection(mode: .deep, directory: destination, transport: transport)
        next.updateCatalog(SourceCatalogIndex(sources: inputs).sourcesByID)
        await next.waitForCompletion()
        #expect(next.journal.phase == .complete)
        #expect(next.group(for: inputs[2].id) == .expired)
        #expect(await transport.count("edited.invalid") == 0)
        #expect(await transport.count("none.invalid") == 1)
        #expect(await transport.count("slow.invalid") >= 2)
    }

    @Test func staleUnfinishedChecksWaitForManualContinuation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = InspectionHTTP()
        let inputs = [source("first"), source("none")]
        let job = SourceInspection(mode: .quick, directory: directory, transport: transport)
        job.start(inputs, keyword: "coast")
        await job.waitForCompletion()
        var interrupted = job.journal
        interrupted.created = .distantPast
        interrupted.phase = .running
        interrupted.results[inputs[1].id] = nil
        try JSONEncoder().encode(interrupted).write(to: directory.appendingPathComponent("quick-v1.json"))
        let next = SourceInspection(mode: .quick, directory: directory, transport: transport)
        next.updateCatalog(SourceCatalogIndex(sources: inputs).sourcesByID)
        await next.waitForCompletion()
        #expect(next.journal.phase == .expired)
        #expect(next.group(for: inputs[0].id) == .expired)
        #expect(await transport.count("none.invalid") == 1)
        next.resume()
        await next.waitForCompletion()
        #expect(next.journal.phase == .complete)
        #expect(await transport.count("first.invalid") == 1)
        #expect(await transport.count("none.invalid") == 2)
    }

    @Test func expiredJobsForgetTheirSamplesAndNeverRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let item = source("slow")
        let jobFile = directory.appendingPathComponent("comparison-v1.json")
        let record = InspectionJournal(phase: .running, reference: .init(text: "本地章节"), created: .distantPast, order: [item.id])
        try JSONEncoder().encode(record).write(to: jobFile)
        let transport = InspectionHTTP()
        let job = SourceInspection(mode: .comparison, directory: directory, transport: transport)
        job.updateCatalog([item.id: item])
        await job.waitForCompletion()
        #expect(job.journal.phase == .expired)
        #expect(job.journal.reference == nil)
        #expect(await transport.count("slow.invalid") == 0)
        #expect(try JSONDecoder().decode(InspectionJournal.self, from: Data(contentsOf: jobFile)).reference == nil)
    }

    @Test func matchingTextsAreGroupedWithoutChoosingASourceToRemove() {
        var first = ChapterComparison(.consistent, "通过")
        first.fingerprint = "same sample"
        var results = InspectionJournal(order: ["A", "B", "C"])
        results.results = ["A": .init(comparison: first), "B": .init(.skipped, "无书"), "C": .init(comparison: first)]
        #expect(results.identicalTexts == ["same sample": ["A", "C"]])
        results.results["A"] = .init(.expired, "已改动")
        #expect(results.identicalTexts.isEmpty)
    }
}
