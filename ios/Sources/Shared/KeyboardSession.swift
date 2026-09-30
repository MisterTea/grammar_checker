import Foundation
import os

/// The parts of `UITextDocumentProxy` the keyboard uses. The proxy only
/// exposes a window of context around the cursor.
@MainActor
protocol TextDocument: AnyObject {
    var documentContextBeforeInput: String? { get }
    var documentContextAfterInput: String? { get }
    func adjustTextPosition(byCharacterOffset offset: Int)
    func deleteBackward()
    func insertText(_ text: String)
}

/// Edits offered for `text`. Each check only adds to them; they leave when a
/// change touches them, they are applied or dismissed, or the field empties.
struct OfferedEdits: Equatable {
    var text: String
    var edits: [TextEdit] = []
    var dismissed: [TextEdit] = []

    func carried(to newText: String) -> OfferedEdits {
        guard newText != text else { return self }
        return OfferedEdits(
            text: newText,
            edits: EditCarryover.carry(edits, from: text, to: newText),
            dismissed: EditCarryover.carry(dismissed, from: text, to: newText)
        )
    }
}

/// The keyboard's checking logic: debounced checks of the field, edits
/// offered as one revised text, and Apply and Dismiss.
@MainActor
final class KeyboardSession {
    struct Display: Equatable {
        var status = "Idle"
        var suggestion = ""
        var showsActions = false
    }

    struct Timing {
        var debounce: Duration = .milliseconds(600)
        /// Pause between rounds of clearing the field, letting the proxy's
        /// context catch up.
        var clearRoundDelay: Duration = .milliseconds(100)
    }

    private let checker: GrammarChecking
    private let document: TextDocument
    private let timing: Timing
    var onChange: (Display) -> Void = { _ in }
    private(set) var display = Display() { didSet { if display != oldValue { onChange(display) } } }

    private(set) var pendingCheck: Task<Void, Never>?
    private(set) var checkTask: Task<Void, Never>?
    private(set) var applyTask: Task<Void, Never>?
    private(set) var latestSuggestion: String?
    private(set) var offered: OfferedEdits?
    private var lastCheckedInput: String?
    private(set) var isChecking = false
    /// Set when the field changes or Check is tapped during a check.
    private var recheckRequested = false
    /// True while Apply rewrites the field, whose intermediate states are not edits.
    private(set) var isApplying = false
    /// The text Apply last inserted, standing in for the field while the
    /// proxy's context reads empty afterwards. Cleared once the field reads again.
    private var appliedText: String?

    init(checker: GrammarChecking, document: TextDocument, timing: Timing = Timing()) {
        self.checker = checker
        self.document = document
        self.timing = timing
    }

    /// Loads the model in the background; the status reports the outcome.
    func start() {
        Self.log.notice("keyboard session started")
        display.status = "Preparing Gemma 4 E2B..."
        Task {
            do {
                try await checker.initializeIfNeeded()
                display.status = "Model ready"
            } catch {
                display.status = "Model error: \(error.localizedDescription)"
            }
        }
        collapse()
    }

    func textDidChange() {
        guard !isApplying else { return }
        if currentFieldText() != nil { appliedText = nil }
        if let input = fieldText(), let current = offered, current.text != input {
            offered = current.carried(to: input)
            showOffered(status: "Waiting...")
        }
        scheduleAutoCheck()
    }

    func checkTapped() {
        checkCurrentText(force: true)
    }

    func applyTapped() {
        guard let suggestion = latestSuggestion, let current = offered else { return }
        offered = OfferedEdits(text: current.text, dismissed: current.dismissed).carried(to: suggestion)
        showOffered(status: isChecking ? "Checking style..." : "Idle")
        isApplying = true
        applyTask = Task {
            await replaceFieldText(with: suggestion)
            isApplying = false
            // A fix can expose errors the previous check missed.
            scheduleAutoCheck()
        }
    }

    func dismissTapped() {
        guard var current = offered else { return }
        current.dismissed += current.edits
        current.edits = []
        offered = current
        showOffered(status: isChecking ? "Checking style..." : "Idle")
    }

    private func scheduleAutoCheck() {
        pendingCheck?.cancel()
        // An empty read can be a stale notification from Apply's clearing,
        // so the debounced check decides whether the field was emptied.
        display.status = "Waiting..."
        let delay = timing.debounce
        pendingCheck = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.checkCurrentText(force: false)
        }
    }

    private func checkCurrentText(force: Bool) {
        guard let input = fieldText() else {
            Self.log.notice("field reads empty; collapsing")
            collapse()
            return
        }
        if isChecking {
            if force || input != lastCheckedInput { recheckRequested = true }
            return
        }
        if !force && input == lastCheckedInput { return }

        display.status = "Checking..."
        lastCheckedInput = input
        isChecking = true
        checkTask = Task {
            defer { self.finishCheck() }
            do {
                let result = try await checker.checkGrammar(input) { corrections in
                    self.offer(corrections, status: "Checking style...")
                }
                self.offer(result, status: "Suggestion")
                if self.fieldText() != input { self.recheckRequested = true }
            } catch {
                self.display.status = "Error: \(error.localizedDescription)"
            }
        }
    }

    private func finishCheck() {
        isChecking = false
        if recheckRequested {
            recheckRequested = false
            checkCurrentText(force: true)
        }
    }

    /// Adds `result`'s edits that the user hasn't since changed or dismissed
    /// to those already offered for the field's current text.
    private func offer(_ result: SuggestionResult, status: String) {
        guard let latest = fieldText() else { return }
        var state = (offered ?? OfferedEdits(text: result.text)).carried(to: latest)
        let fresh = EditCarryover.carry((try? result.edits()) ?? [], from: result.text, to: latest)
            .filter { !state.dismissed.contains($0) }
        state.edits = EditCarryover.merge(state.edits, fresh)
        offered = state
        showOffered(status: status)
    }

    private func showOffered(status: String) {
        guard let offered, !offered.edits.isEmpty else {
            display = Display(status: status == "Suggestion" ? "No changes" : status)
            latestSuggestion = nil
            return
        }
        let suggestion = EditCarryover.apply(offered.edits, to: offered.text)
        latestSuggestion = suggestion
        display = Display(status: status, suggestion: suggestion, showsActions: true)
    }

    private func replaceFieldText(with suggestion: String) async {
        if currentFieldText() == nil {
            guard let applied = appliedText else {
                Self.log.notice("apply skipped: field reads empty")
                return
            }
            // The cursor is still at the end of the previous Apply's text.
            for _ in 0..<applied.count { document.deleteBackward() }
            try? await Task.sleep(for: timing.clearRoundDelay)
        }

        // The proxy only exposes a window of context that can lag behind the
        // field, so clear it in rounds until nothing is left on either side.
        for round in 0..<20 {
            let after = document.documentContextAfterInput ?? ""
            let before = document.documentContextBeforeInput ?? ""
            if before.isEmpty && after.isEmpty && round > 0 { break }
            document.adjustTextPosition(byCharacterOffset: after.count)
            for _ in 0..<max(1, before.count + after.count) {
                document.deleteBackward()
            }
            try? await Task.sleep(for: timing.clearRoundDelay)
        }
        document.insertText(suggestion)
        appliedText = suggestion
        // The context can read as empty until the host app catches up.
        var waits = 0
        while currentFieldText() == nil, waits < 20 {
            waits += 1
            try? await Task.sleep(for: timing.clearRoundDelay)
        }
        Self.log.notice("""
            apply inserted \(suggestion.count) characters; field reads \
            \(self.currentFieldText()?.count ?? -1, privacy: .public) after \(waits, privacy: .public) waits
            """)
    }

    private static let log = Logger(subsystem: "com.mistertea.grammarchecker", category: "keyboard")

    private func fieldText() -> String? {
        currentFieldText() ?? appliedText
    }

    func currentFieldText() -> String? {
        let before = document.documentContextBeforeInput ?? ""
        let after = document.documentContextAfterInput ?? ""
        let merged = (before + after).trimmingCharacters(in: .whitespacesAndNewlines)
        return merged.isEmpty ? nil : merged
    }

    private func collapse() {
        pendingCheck?.cancel()
        offered = nil
        latestSuggestion = nil
        display = Display()
    }
}
