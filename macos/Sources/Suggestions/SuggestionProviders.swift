import Foundation

@MainActor
protocol CorrectionChecking {
    func suggestions(
        for text: String,
        onProgress: ([WritingSuggestion]) -> Void
    ) async throws -> [WritingSuggestion]
}

@MainActor
protocol StyleChecking {
    func suggestions(for text: String) async throws -> [WritingSuggestion]
}

/// The selected correction provider for this release. The provider boundary
/// also accepts a future Core ML/ONNX GEC tagger without changing chunking,
/// caching, overlays, or Accessibility coordination.
@MainActor
final class LlamaCorrectionChecker: CorrectionChecking {
    private let modelManager: ModelManager
    private let misspelled: (String) -> Bool

    init(modelManager: ModelManager, misspelled: @escaping (String) -> Bool = GrammarRewrite.nativeMisspelled) {
        self.modelManager = modelManager
        self.misspelled = misspelled
    }

    func suggestions(
        for text: String,
        onProgress: ([WritingSuggestion]) -> Void
    ) async throws -> [WritingSuggestion] {
        let manager = modelManager
        let misspelled = misspelled
        var collected: [WritingSuggestion] = []
        try await withThrowingTaskGroup(
            of: [WritingSuggestion].self
        ) { group in
            for pass in SuggestionPass.correctionModelPasses {
                group.addTask {
                    guard pass == .grammar else {
                        let output = try await manager.generate(system: pass.system, prompt: pass.prompt(for: text))
                        return try pass.suggestions(from: output, in: text)
                    }
                    return try await GrammarRewrite.suggestions(
                        for: text,
                        generate: { try await manager.generate(system: $0, prompt: $1) },
                        approve: {
                            try await manager.yesProbability(
                                system: $0, prompt: $1, answer: $2, question: SuggestionPrompt.grammarCheck
                            )
                        },
                        misspelled: misspelled
                    )
                }
            }
            while let found = try await group.next() {
                try Task.checkCancellation()
                collected += found
                onProgress(collected)
            }
        }
        return collected
    }
}

@MainActor
final class LlamaStyleChecker: StyleChecking {
    private let modelManager: ModelManager

    init(modelManager: ModelManager) {
        self.modelManager = modelManager
    }

    func suggestions(for text: String) async throws -> [WritingSuggestion] {
        let output = try await modelManager.generate(
            system: SuggestionPass.style.system,
            prompt: SuggestionPass.style.prompt(for: text)
        )
        return try SuggestionPass.style.suggestions(from: output, in: text)
    }
}

