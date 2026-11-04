import XCTest
@testable import GrammarChecker

private final class RecordingGenerator: TextGenerating {
    var calls: [(system: String, user: String)] = []
    var inFlight = 0
    var maxInFlight = 0
    var delay: Duration = .zero

    func generate(system: String, user: String) async throws -> String {
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        defer { inFlight -= 1 }
        calls.append((system, user))
        try await Task.sleep(for: delay)
        return system == GrammarPrompt.style
            ? #"{"edits":[]}"#
            : editsJSON([EditSpec(source: "Teh", replacement: "The")])
    }
}

@MainActor
final class GemmaGrammarCheckerTests: XCTestCase {
    func testRunsCorrectionsThenStyleOnTrimmedText() async throws {
        let generator = RecordingGenerator()
        let checker = GemmaGrammarChecker { generator }
        var early: SuggestionResult?
        let result = try await checker.checkGrammar("  Teh cat.\n") { early = $0 }
        XCTAssertEqual(generator.calls.map(\.system), [
            GrammarPrompt.grammar, GrammarPrompt.punctuation, GrammarPrompt.spelling, GrammarPrompt.style
        ])
        XCTAssertEqual(generator.calls.first?.user, "Analyze this text:\nTeh cat.")
        XCTAssertEqual(early?.outputs.map(\.0), [.grammar, .punctuation, .spelling])
        XCTAssertEqual(try early?.revised(), "The cat.")
        XCTAssertEqual(result.outputs.map(\.0), [.grammar, .punctuation, .spelling, .style])
        XCTAssertEqual(try result.revised(), "The cat.")
    }

    func testBlankInputSkipsTheModel() async throws {
        var loads = 0
        let checker = GemmaGrammarChecker {
            loads += 1
            return RecordingGenerator()
        }
        let result = try await checker.checkGrammar(" \n ")
        XCTAssertTrue(result.outputs.isEmpty)
        XCTAssertEqual(loads, 0)
    }

    func testLoadsOnceAndRetriesAfterAFailedLoad() async throws {
        var loads = 0
        let generator = RecordingGenerator()
        let checker = GemmaGrammarChecker {
            loads += 1
            if loads == 1 { throw TestError(message: "no model") }
            return generator
        }
        do {
            try await checker.initializeIfNeeded()
            XCTFail("Expected the first load to fail")
        } catch {
            XCTAssertEqual(error.localizedDescription, "no model")
        }
        try await checker.initializeIfNeeded()
        _ = try await checker.checkGrammar("Teh cat.")
        try await checker.initializeIfNeeded()
        XCTAssertEqual(loads, 2)
    }

    func testChecksRunOneAtATime() async throws {
        let generator = RecordingGenerator()
        generator.delay = .milliseconds(20)
        let checker = GemmaGrammarChecker { generator }
        async let first = checker.checkGrammar("Teh one.")
        async let second = checker.checkGrammar("Teh two.")
        async let third = checker.checkGrammar("Teh three.")
        _ = try await (first, second, third)
        XCTAssertEqual(generator.calls.count, 12)
        XCTAssertEqual(generator.maxInFlight, 1)
        for pair in stride(from: 0, to: 12, by: 4) {
            XCTAssertEqual(generator.calls[pair].user, generator.calls[pair + 1].user, "A check's passes stay together")
        }
    }
}

private final class StubURLProtocol: URLProtocol {
    static var status = 200
    static var body = Data()
    static var requests = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests += 1
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class GemmaModelStoreTests: XCTestCase {
    private var container: URL!

    override func setUpWithError() throws {
        container = try temporaryDirectory()
        StubURLProtocol.status = 200
        StubURLProtocol.body = Data()
        StubURLProtocol.requests = 0
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: container)
    }

    private func store(bytes: Int64 = 5) -> GemmaModelStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        var store = GemmaModelStore()
        store.container = container
        store.sourceURL = URL(string: "https://example.invalid/model.gguf")!
        store.requiredBytes = bytes
        store.session = URLSession(configuration: configuration)
        return store
    }

    private var models: URL { container.appendingPathComponent("Models") }

    func testDownloadsTheModelIntoTheAppGroup() async throws {
        StubURLProtocol.body = Data("12345".utf8)
        let url = try await store().prepare()
        XCTAssertEqual(url, models.appendingPathComponent(GemmaModelStore.modelFileName))
        XCTAssertEqual(try Data(contentsOf: url), Data("12345".utf8))
        XCTAssertEqual(StubURLProtocol.requests, 1)
    }

    func testReusesAValidModelAndRemovesRetiredOnes() async throws {
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        let retired = models.appendingPathComponent(GemmaModelStore.retiredModelFileNames[0])
        try Data("old".utf8).write(to: retired)
        try Data("12345".utf8).write(to: models.appendingPathComponent(GemmaModelStore.modelFileName))
        _ = try await store().prepare()
        XCTAssertEqual(StubURLProtocol.requests, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: retired.path))
    }

    func testReplacesAPartialModel() async throws {
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try Data("12".utf8).write(to: models.appendingPathComponent(GemmaModelStore.modelFileName))
        StubURLProtocol.body = Data("12345".utf8)
        let url = try await store().prepare()
        XCTAssertEqual(try Data(contentsOf: url).count, 5)
        XCTAssertEqual(StubURLProtocol.requests, 1)
    }

    func testRejectsAnIncompleteDownload() async throws {
        StubURLProtocol.body = Data("123".utf8)
        do {
            _ = try await store().prepare()
            XCTFail("Expected an incomplete download")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The Gemma 4 E2B download was incomplete.")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: models.appendingPathComponent(GemmaModelStore.modelFileName).path))
    }

    func testRejectsAnHTTPError() async throws {
        StubURLProtocol.status = 404
        StubURLProtocol.body = Data("12345".utf8)
        do {
            _ = try await store().prepare()
            XCTFail("Expected a server error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .badServerResponse)
        }
    }

    func testReportsAMissingAppGroup() async {
        var store = store()
        store.container = nil
        do {
            _ = try await store.prepare()
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The shared Grammar Checker app group is unavailable.")
        }
    }

    func testDefaultsPointAtTheE2BModel() {
        let store = GemmaModelStore()
        XCTAssertEqual(store.requiredBytes, 3_106_738_272)
        XCTAssertTrue(store.sourceURL.absoluteString.hasSuffix("/gemma-4-E2B-it-Q4_K_M.gguf"))
        XCTAssertEqual(GemmaModelStore.appGroup, "group.com.mistertea.grammarchecker")
    }
}
