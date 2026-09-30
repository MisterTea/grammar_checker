import Foundation

/// State behind `ContentView`: load the model, then check the input text.
@MainActor
final class CheckerModel: ObservableObject {
    @Published var inputText: String
    @Published private(set) var outputText = ""
    @Published private(set) var statusText = "Model not loaded"
    @Published private(set) var isChecking = false
    @Published private(set) var errorText: String?

    private let checker: GrammarChecking

    init(checker: GrammarChecking, inputText: String = "") {
        self.checker = checker
        self.inputText = inputText
    }

    var canCheck: Bool {
        !isChecking && !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func initializeModel() async {
        do {
            try await checker.initializeIfNeeded()
            statusText = "Model ready"
            errorText = nil
        } catch {
            statusText = "Model error"
            errorText = error.localizedDescription
        }
    }

    /// Shows the corrected text as soon as the corrections pass finishes,
    /// then again with style edits.
    @discardableResult
    func check() -> Task<Void, Never>? {
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isChecking else { return nil }
        isChecking = true
        errorText = nil
        return Task {
            do {
                let result = try await checker.checkGrammar(trimmed) { corrections in
                    if let revised = try? corrections.revised() { self.outputText = revised }
                }
                outputText = try result.revised()
            } catch {
                errorText = error.localizedDescription
            }
            isChecking = false
        }
    }
}
