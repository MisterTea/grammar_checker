import CryptoKit
import Foundation

extension Notification.Name {
    static let modelStateDidChange = Notification.Name("GrammarChecker.modelStateDidChange")
}

enum ModelState: Equatable {
    case unavailable
    case downloading
    case verifying
    case loading
    case ready
    case disabled
    case failed(String)

    var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }

    var description: String {
        switch self {
        case .unavailable: return "Model not downloaded"
        case .downloading: return "Downloading Gemma 4 E2B…"
        case .verifying: return "Verifying model…"
        case .loading: return "Loading model…"
        case .ready: return "GrammarChecker is ready"
        case .disabled: return "GrammarChecker is off"
        case .failed(let message): return "Model error: \(message)"
        }
    }
}

protocol TextGenerating: AnyObject {
    var isReady: Bool { get }
    func load(modelURL: URL) async throws
    func generate(system: String, prompt: String) async throws -> String
    /// Asks `question` after `answer` in the same conversation and returns
    /// the probability of "Yes" against "No".
    func yesProbability(system: String, prompt: String, answer: String, question: String) async throws -> Double
    func unload()
}

@MainActor
final class ModelManager {
    nonisolated static let modelFileName = "gemma-4-E2B-it-Q4_K_M.gguf"
    nonisolated static let modelURL = URL(string:
        "https://huggingface.co/unsloth/gemma-4-E2B-it-GGUF/resolve/0314792d7f1f7e229411f620751375812bb9faf2/gemma-4-E2B-it-Q4_K_M.gguf"
    )!
    nonisolated static let modelSHA256 = "740185b21d22ceb83a11c3aa62ad5842ef32c70f6096d756bbee85a1e4ec34b8"

    private(set) var state: ModelState = .unavailable { didSet { notify() } }
    private(set) var downloadProgress: Double = 0 { didSet { notify() } }
    private let runtime: TextGenerating
    private let storageDirectory: URL
    private let sourceURL: URL
    private let expectedSHA256: String
    private let modelFileName: String
    private var downloader: ModelDownloader?
    private var preparationTask: Task<Void, Never>?
    private var restartTask: Task<Void, Error>?

    init(
        runtime: TextGenerating = LlamaServerRuntime(),
        storageDirectory: URL? = nil,
        sourceURL: URL = ModelManager.modelURL,
        expectedSHA256: String = ModelManager.modelSHA256,
        modelFileName: String = ModelManager.modelFileName
    ) {
        self.runtime = runtime
        self.storageDirectory = storageDirectory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GrammarChecker", isDirectory: true)
        self.sourceURL = sourceURL
        self.expectedSHA256 = expectedSHA256
        self.modelFileName = modelFileName
        state = modelExists ? .unavailable : .unavailable
    }

    var modelExists: Bool {
        FileManager.default.fileExists(atPath: modelFileURL.path)
    }

    var modelFileURL: URL {
        storageDirectory.appendingPathComponent(modelFileName)
    }

    func prepare(forceDownload: Bool = false) async {
        preparationTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if forceDownload || !modelExists {
                    runtime.unload()
                    if forceDownload { try? FileManager.default.removeItem(at: modelFileURL) }
                    try await downloadModel()
                } else if try await Self.sha256(of: modelFileURL) != expectedSHA256 {
                    try? FileManager.default.removeItem(at: modelFileURL)
                    throw ModelError.checksumMismatch
                }
                guard !Task.isCancelled else { return }
                state = .loading
                try await runtime.load(modelURL: modelFileURL)
                guard !Task.isCancelled else {
                    runtime.unload()
                    return
                }
                state = .ready
            } catch is CancellationError {
                state = .disabled
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
        preparationTask = task
        await task.value
    }

    /// Restarts a runtime that stopped after loading (for example, a crashed
    /// llama-server) and retries, so checking resumes without user action.
    func generate(system: String, prompt: String) async throws -> String {
        try await withRuntime { try await $0.generate(system: system, prompt: prompt) }
    }

    func yesProbability(system: String, prompt: String, answer: String, question: String) async throws -> Double {
        try await withRuntime {
            try await $0.yesProbability(system: system, prompt: prompt, answer: answer, question: question)
        }
    }

    private func withRuntime<T>(_ body: (TextGenerating) async throws -> T) async throws -> T {
        guard state == .ready else { throw ModelError.notReady }
        if !runtime.isReady { try await restartRuntime() }
        do {
            return try await body(runtime)
        } catch where !(error is CancellationError) && !runtime.isReady && state == .ready {
            try await restartRuntime()
            return try await body(runtime)
        }
    }

    private func restartRuntime() async throws {
        if let restartTask { return try await restartTask.value }
        let task = Task { @MainActor [runtime, modelFileURL] in
            try await runtime.load(modelURL: modelFileURL)
        }
        restartTask = task
        defer { if restartTask == task { restartTask = nil } }
        try await task.value
        guard state == .ready else {
            runtime.unload()
            throw ModelError.notReady
        }
    }

    func cancelDownload() {
        downloader?.cancel()
        downloader = nil
        downloadProgress = 0
        state = .disabled
    }

    func cancelAndUnload() {
        preparationTask?.cancel()
        preparationTask = nil
        restartTask?.cancel()
        restartTask = nil
        downloader?.cancel()
        downloader = nil
        unload()
    }

    func unload() {
        runtime.unload()
        state = .disabled
    }

    func removeModel() throws {
        cancelAndUnload()
        let partial = modelFileURL.appendingPathExtension("part")
        if FileManager.default.fileExists(atPath: partial.path) {
            try FileManager.default.removeItem(at: partial)
        }
        if modelExists { try FileManager.default.removeItem(at: modelFileURL) }
        state = .unavailable
    }

    private func downloadModel() async throws {
        state = .downloading
        downloadProgress = 0
        let directory = modelFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let partial = modelFileURL.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: partial)

        let downloader = ModelDownloader { [weak self] progress in
            Task { @MainActor in self?.downloadProgress = progress }
        }
        self.downloader = downloader
        try await downloader.download(from: sourceURL, to: partial)
        self.downloader = nil
        state = .verifying
        guard try await Self.sha256(of: partial) == expectedSHA256 else {
            try? FileManager.default.removeItem(at: partial)
            throw ModelError.checksumMismatch
        }
        try? FileManager.default.removeItem(at: modelFileURL)
        try FileManager.default.moveItem(at: partial, to: modelFileURL)
    }

    nonisolated private static func sha256(of url: URL) async throws -> String {
        try await Task.detached(priority: .utility) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hash = SHA256()
            while let data = try handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
                hash.update(data: data)
            }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }

    private func notify() {
        NotificationCenter.default.post(name: .modelStateDidChange, object: self)
    }
}

private enum ModelError: LocalizedError {
    case checksumMismatch
    case notReady

    var errorDescription: String? {
        switch self {
        case .checksumMismatch: return "The model checksum did not match. Download it again."
        case .notReady: return "The model is not ready."
        }
    }
}

private final class ModelDownloader: NSObject, URLSessionDownloadDelegate {
    private let onProgress: (Double) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var destination: URL?
    private var session: URLSession?

    init(onProgress: @escaping (Double) -> Void) {
        self.onProgress = onProgress
    }

    func download(from source: URL, to destination: URL) async throws {
        self.destination = destination
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let configuration = URLSessionConfiguration.default
                configuration.waitsForConnectivity = true
                configuration.timeoutIntervalForResource = 60 * 60 * 6
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                self.session = session
                session.downloadTask(with: source).resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        session?.invalidateAndCancel()
        continuation?.resume(throwing: CancellationError())
        continuation = nil
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let destination else { return }
        do {
            try FileManager.default.moveItem(at: location, to: destination)
            continuation?.resume()
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
        session.finishTasksAndInvalidate()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error, continuation != nil else { return }
        continuation?.resume(throwing: error)
        continuation = nil
    }
}
