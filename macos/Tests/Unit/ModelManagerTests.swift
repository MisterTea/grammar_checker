import XCTest
@testable import GrammarChecker

@MainActor
final class ModelManagerTests: XCTestCase {
    private var directories: [URL] = []

    override func tearDown() async throws {
        directories.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return directory
    }

    /// A manager whose storage is empty and whose source is a local file.
    private func downloadingManager(
        runtime: ClosureRuntime,
        source contents: String = "downloaded model",
        expected: String? = nil
    ) throws -> (ModelManager, source: URL) {
        let sourceDirectory = try temporaryDirectory()
        let source = sourceDirectory.appendingPathComponent("source.gguf")
        try Data(contents.utf8).write(to: source)
        let manager = ModelManager(
            runtime: runtime,
            storageDirectory: try temporaryDirectory().appendingPathComponent("nested"),
            sourceURL: source,
            expectedSHA256: expected ?? sha256Hex(Data(contents.utf8)),
            modelFileName: "model.gguf"
        )
        return (manager, source)
    }

    private func recordStates(of manager: ModelManager) -> () -> [ModelState] {
        var states: [ModelState] = []
        let observer = NotificationCenter.default.addObserver(
            forName: .modelStateDidChange, object: manager, queue: nil
        ) { _ in MainActor.assumeIsolated { if states.last != manager.state { states.append(manager.state) } } }
        addTeardownBlock { NotificationCenter.default.removeObserver(observer) }
        return { states }
    }

    func testLoadAndUnloadLifecycle() async throws {
        let runtime = ClosureRuntime()
        let (manager, directory) = try makeModelManager(runtime: runtime)
        directories.append(directory)
        XCTAssertTrue(manager.modelExists)
        XCTAssertEqual(manager.state, .unavailable)
        await manager.prepare()
        XCTAssertEqual(manager.state, .ready)
        XCTAssertTrue(runtime.isReady)

        manager.cancelAndUnload()
        XCTAssertEqual(manager.state, .disabled)
        XCTAssertFalse(runtime.isReady)
        XCTAssertEqual(runtime.unloadCount, 1)
    }

    func testDownloadsVerifiesAndLoadsAMissingModel() async throws {
        let runtime = ClosureRuntime()
        let (manager, _) = try downloadingManager(runtime: runtime)
        let states = recordStates(of: manager)
        XCTAssertFalse(manager.modelExists)
        await manager.prepare()
        XCTAssertEqual(manager.state, .ready)
        XCTAssertEqual(states(), [.downloading, .verifying, .loading, .ready])
        XCTAssertEqual(try String(contentsOf: manager.modelFileURL, encoding: .utf8), "downloaded model")
        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.modelFileURL.path + ".part"))
    }

    func testRejectsADownloadWithTheWrongChecksum() async throws {
        let runtime = ClosureRuntime()
        let (manager, _) = try downloadingManager(runtime: runtime, expected: String(repeating: "0", count: 64))
        await manager.prepare()
        XCTAssertEqual(manager.state, .failed("The model checksum did not match. Download it again."))
        XCTAssertFalse(manager.modelExists)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.modelFileURL.path + ".part"))
        XCTAssertEqual(runtime.loadCount, 0)
    }

    func testDeletesACorruptModelOnDisk() async throws {
        let runtime = ClosureRuntime()
        let (manager, directory) = try makeModelManager(runtime: runtime)
        directories.append(directory)
        try Data("corrupted".utf8).write(to: manager.modelFileURL)
        await manager.prepare()
        XCTAssertEqual(manager.state, .failed("The model checksum did not match. Download it again."))
        XCTAssertFalse(manager.modelExists)
    }

    func testReportsADownloadFailure() async throws {
        let runtime = ClosureRuntime()
        let (manager, source) = try downloadingManager(runtime: runtime)
        try FileManager.default.removeItem(at: source)
        await manager.prepare()
        guard case .failed = manager.state else { return XCTFail("Expected failure, got \(manager.state)") }
        XCTAssertFalse(manager.modelExists)
    }

    func testForcedDownloadReplacesTheModel() async throws {
        let runtime = ClosureRuntime()
        let (manager, _) = try downloadingManager(runtime: runtime, source: "fresh")
        try FileManager.default.createDirectory(
            at: manager.modelFileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("stale".utf8).write(to: manager.modelFileURL)
        await manager.prepare(forceDownload: true)
        XCTAssertEqual(manager.state, .ready)
        XCTAssertEqual(try String(contentsOf: manager.modelFileURL, encoding: .utf8), "fresh")
    }

    func testReportsARuntimeLoadFailure() async throws {
        let runtime = ClosureRuntime()
        runtime.loadError = TestError(message: "no GPU")
        let (manager, directory) = try makeModelManager(runtime: runtime)
        directories.append(directory)
        await manager.prepare()
        XCTAssertEqual(manager.state, .failed("no GPU"))
    }

    func testCancellingDuringLoadLeavesTheModelUnloaded() async throws {
        let runtime = ClosureRuntime()
        runtime.loadDelay = .milliseconds(300)
        let (manager, directory) = try makeModelManager(runtime: runtime)
        directories.append(directory)
        async let prepared: Void = manager.prepare()
        await waitUntil { manager.state == .loading }
        manager.cancelAndUnload()
        await prepared
        XCTAssertEqual(manager.state, .disabled)
        XCTAssertFalse(runtime.isReady)
    }

    func testCancelDownloadResetsProgress() async throws {
        let (manager, _) = try downloadingManager(runtime: ClosureRuntime())
        manager.cancelDownload()
        XCTAssertEqual(manager.state, .disabled)
        XCTAssertEqual(manager.downloadProgress, 0)
    }

    func testRemoveModelDeletesTheModelAndPartialDownload() async throws {
        let runtime = ClosureRuntime()
        let (manager, directory) = try makeModelManager(runtime: runtime)
        directories.append(directory)
        await manager.prepare()
        try Data("partial".utf8).write(to: manager.modelFileURL.appendingPathExtension("part"))
        try manager.removeModel()
        XCTAssertEqual(manager.state, .unavailable)
        XCTAssertFalse(manager.modelExists)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.modelFileURL.path + ".part"))
        XCTAssertFalse(runtime.isReady)
    }

    func testGenerateRequiresAReadyModel() async throws {
        let runtime = ClosureRuntime()
        runtime.respond = { _ in "reply" }
        let (manager, directory) = try makeModelManager(runtime: runtime)
        directories.append(directory)
        do {
            _ = try await manager.generate(system: "s", prompt: "p")
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The model is not ready.")
        }
        await manager.prepare()
        let reply = try await manager.generate(system: "s", prompt: "p")
        XCTAssertEqual(reply, "reply")
    }

    func testRestartsARuntimeThatStoppedAfterLoading() async throws {
        let runtime = ClosureRuntime()
        runtime.respond = { _ in "reply" }
        runtime.loadDelay = .milliseconds(50)
        let (manager, directory) = try makeModelManager(runtime: runtime)
        directories.append(directory)
        await manager.prepare()
        runtime.isReady = false

        async let first = manager.generate(system: "s", prompt: "p")
        async let second = manager.generate(system: "s", prompt: "p")
        let replies = try await [first, second]
        XCTAssertEqual(replies, ["reply", "reply"])
        XCTAssertEqual(runtime.loadCount, 2, "Concurrent checks share one restart")
        XCTAssertEqual(manager.state, .ready)
    }

    func testRestartsWhenTheRuntimeDiesDuringARequest() async throws {
        let runtime = ClosureRuntime()
        let (manager, directory) = try makeModelManager(runtime: runtime)
        directories.append(directory)
        await manager.prepare()
        var calls = 0
        runtime.respond = { _ in
            calls += 1
            guard calls > 1 else {
                runtime.isReady = false
                throw TestError(message: "connection refused")
            }
            return "reply"
        }
        let reply = try await manager.generate(system: "s", prompt: "p")
        XCTAssertEqual(reply, "reply")
        XCTAssertEqual(runtime.loadCount, 2)
    }

    func testAFailedRestartIsRetriedOnTheNextCheck() async throws {
        let runtime = ClosureRuntime()
        runtime.respond = { _ in "reply" }
        let (manager, directory) = try makeModelManager(runtime: runtime)
        directories.append(directory)
        await manager.prepare()
        runtime.isReady = false
        runtime.loadError = TestError(message: "no GPU")
        do {
            _ = try await manager.generate(system: "s", prompt: "p")
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "no GPU")
        }
        runtime.loadError = nil
        let reply = try await manager.generate(system: "s", prompt: "p")
        XCTAssertEqual(reply, "reply")
        XCTAssertEqual(runtime.loadCount, 3)
    }

    func testDoesNotRestartAfterUnload() async throws {
        let runtime = ClosureRuntime()
        let (manager, directory) = try makeModelManager(runtime: runtime)
        directories.append(directory)
        await manager.prepare()
        manager.cancelAndUnload()
        do {
            _ = try await manager.generate(system: "s", prompt: "p")
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The model is not ready.")
        }
        XCTAssertEqual(runtime.loadCount, 1)
    }

    func testStateDescriptions() {
        XCTAssertEqual(ModelState.unavailable.description, "Model not downloaded")
        XCTAssertEqual(ModelState.downloading.description, "Downloading Gemma 4 E2B…")
        XCTAssertEqual(ModelState.verifying.description, "Verifying model…")
        XCTAssertEqual(ModelState.loading.description, "Loading model…")
        XCTAssertEqual(ModelState.ready.description, "GrammarChecker is ready")
        XCTAssertEqual(ModelState.disabled.description, "GrammarChecker is off")
        XCTAssertEqual(ModelState.failed("x").description, "Model error: x")
        XCTAssertTrue(ModelState.downloading.isDownloading)
        XCTAssertFalse(ModelState.ready.isDownloading)
    }

    func testDefaultModelIsPinnedToE2B() {
        XCTAssertEqual(ModelManager.modelFileName, "gemma-4-E2B-it-Q4_K_M.gguf")
        XCTAssertTrue(ModelManager.modelURL.absoluteString.hasSuffix("/gemma-4-E2B-it-Q4_K_M.gguf"))
        XCTAssertEqual(ModelManager.modelSHA256.count, 64)
    }
}
