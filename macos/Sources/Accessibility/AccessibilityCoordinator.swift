import AppKit

struct DisplayedSuggestions {
    var text: String
    var shown: [WritingSuggestion] = []
    var dismissed: [WritingSuggestion] = []

    func carried(to newText: String) -> DisplayedSuggestions {
        guard newText != text else { return self }
        return DisplayedSuggestions(
            text: newText,
            shown: SuggestionCarryover.carry(shown, from: text, to: newText),
            dismissed: SuggestionCarryover.carry(dismissed, from: text, to: newText)
        )
    }
}

@MainActor
protocol SuggestionOverlay: AnyObject {
    func show(
        suggestions: [(WritingSuggestion, CGRect)],
        onAccept: @escaping (WritingSuggestion) -> Void,
        onDismiss: @escaping (WritingSuggestion) -> Void
    )
    func clear()
}

@MainActor
final class AccessibilityCoordinator {
    struct Timing {
        var pollInterval: TimeInterval = 0.45
        var checkDelay: Duration = .milliseconds(1_100)
        var valueCoalesceDelay: TimeInterval = 0.2
        /// Same-length edits in fields without value notifications are caught
        /// by a periodic full read.
        var fullReadInterval: TimeInterval = 2
    }

    private let modelManager: ModelManager
    private let overlay: SuggestionOverlay
    private let environment: AccessibilityEnvironment
    private let timing: Timing
    private let disabledApplications: DisabledApplications
    private let spellChecker: SpellingChecking
    private var disabledObserver: NSObjectProtocol?
    private lazy var engine = SuggestionEngine(
        modelManager: modelManager,
        spellChecker: spellChecker
    )
    private var focusedElement: TextFieldElement?
    private var pollTimer: Timer?
    private(set) var checkTask: Task<Void, Never>?
    private(set) var running = false
    private var lastCheckedFingerprint: String?
    private var pendingFingerprint: String?
    private(set) var lastDiagnostic: String?
    private(set) var recentDiagnostics: [String] = []
    /// Suggestions on screen for the focused field. Each check only adds to
    /// them; they leave when an edit touches them, they are accepted or
    /// dismissed, or focus moves.
    private(set) var displayed: DisplayedSuggestions?
    /// Dismissals for fields that lost focus, keyed by text fingerprint.
    private var savedDismissals: [String: [WritingSuggestion]] = [:]
    /// Fields that post value-changed notifications don't need their full
    /// text reread on every poll, which is expensive for long documents.
    private var focusedElementReportsEdits = false
    private var lastPolledCharacterCount: Int?
    private var valueRefreshScheduled = false
    private var lastFullRead = Date.distantPast

    init(
        modelManager: ModelManager,
        overlay: SuggestionOverlay,
        environment: AccessibilityEnvironment? = nil,
        disabledApplications: DisabledApplications? = nil,
        spellChecker: SpellingChecking = NativeSpellChecker(),
        timing: Timing = Timing()
    ) {
        self.modelManager = modelManager
        self.overlay = overlay
        self.environment = environment ?? SystemAccessibilityEnvironment()
        self.disabledApplications = disabledApplications ?? DisabledApplications()
        self.spellChecker = spellChecker
        self.timing = timing
    }

    func start() {
        guard !running else { return }
        running = true
        disabledObserver = NotificationCenter.default.addObserver(
            forName: .disabledApplicationsDidChange,
            object: disabledApplications,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.frontmostApplicationChanged() }
        }
        diagnose("started; accessibilityTrusted=\(environment.isTrusted)")
        environment.start { [weak self] event in self?.accessibilityEventReceived(event) }
        pollTimer = Timer.scheduledTimer(withTimeInterval: timing.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        frontmostApplicationChanged()
    }

    func stop() {
        running = false
        if let disabledObserver { NotificationCenter.default.removeObserver(disabledObserver) }
        disabledObserver = nil
        checkTask?.cancel()
        checkTask = nil
        pollTimer?.invalidate()
        pollTimer = nil
        environment.stop()
        resetFocusedElement()
    }

    private func frontmostApplicationChanged() {
        resetFocusedElement()
        guard running, environment.isTrusted, let pid = environment.frontmostApplication else { return }
        environment.observeApplication(pid)
        refreshFocusedElement()
    }

    func accessibilityEventReceived(_ event: AccessibilityEvent) {
        switch event {
        case .applicationActivated:
            frontmostApplicationChanged()
        case .moved:
            rerenderLast()
        case .valueChanged:
            focusedElementReportsEdits = true
            // Streaming output can post many edits per second; coalesce them.
            guard !valueRefreshScheduled else { return }
            valueRefreshScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + timing.valueCoalesceDelay) { [weak self] in
                guard let self else { return }
                self.valueRefreshScheduled = false
                self.refreshFocusedElement()
            }
        case .selectionChanged:
            // Caret movement alone doesn't change the text; only fields that
            // never report edits need it as a change signal.
            if !focusedElementReportsEdits { refreshFocusedElement() }
        case .focusChanged:
            refreshFocusedElement()
        }
    }

    func poll() {
        guard running, environment.isTrusted else {
            refreshFocusedElement()
            return
        }
        if let focusedElement,
           let pid = environment.frontmostApplication,
           let element = environment.focusedField(of: pid),
           element.isSameElement(as: focusedElement) {
            if focusedElementReportsEdits { return }
            let count = element.characterCount
            if count != nil, count == lastPolledCharacterCount,
               Date().timeIntervalSince(lastFullRead) < timing.fullReadInterval {
                return
            }
            lastPolledCharacterCount = count
        }
        lastFullRead = Date()
        refreshFocusedElement()
    }

    private func resetFocusedElement() {
        focusedElement = nil
        focusedElementReportsEdits = false
        lastPolledCharacterCount = nil
        if let displayed, !displayed.dismissed.isEmpty {
            savedDismissals[fingerprintFor(displayed.text)] = displayed.dismissed
        }
        displayed = nil
        lastCheckedFingerprint = nil
        pendingFingerprint = nil
        overlay.clear()
    }

    private func rerenderLast() {
        guard let displayed, let focusedElement else { return }
        render([], text: displayed.text, element: focusedElement)
    }

    private func refreshFocusedElement(force: Bool = false) {
        guard running, environment.isTrusted else {
            diagnose("waiting for Accessibility permission")
            overlay.clear()
            return
        }
        guard let pid = environment.frontmostApplication else {
            overlay.clear()
            return
        }
        if disabledApplications.contains(environment.bundleIdentifier(of: pid)) {
            diagnose("checking is turned off for this application")
            checkTask?.cancel()
            resetFocusedElement()
            return
        }
        if environment.observedApplication != pid {
            environment.observeApplication(pid)
        }
        guard let element = environment.focusedField(of: pid),
              element.isSupportedEditable,
              (element.characterCount ?? 0) <= SuggestionEngine.maxTextLength,
              let text = element.text,
              text.unicodeScalars.contains(where: {
                  !$0.properties.isWhitespace && $0.properties.generalCategory != .format
              })
        else {
            diagnose("frontmost app has no supported focused editable field")
            checkTask?.cancel()
            resetFocusedElement()
            return
        }

        let changedElement = focusedElement.map { !$0.isSameElement(as: element) } ?? true
        if changedElement {
            resetFocusedElement()
            focusedElement = element
            environment.observe(element)
        }
        let current = focusedElement ?? element

        if let displayed, displayed.text != text {
            render([], text: text, element: current)
        }
        let fingerprint = fingerprintFor(text)
        diagnose("observing supported focused field")
        if force || (fingerprint != lastCheckedFingerprint && fingerprint != pendingFingerprint) {
            scheduleCheck(text: text, fingerprint: fingerprint, element: current)
        }
    }

    private func scheduleCheck(text: String, fingerprint: String, element: TextFieldElement) {
        checkTask?.cancel()
        pendingFingerprint = fingerprint
        let delay = timing.checkDelay
        checkTask = Task { [weak self] in
            do {
                guard let self, self.running else { return }
                var rendered: [WritingSuggestion]?
                let spelling = self.engine.spellingSuggestions(
                    for: text,
                    caret: element.caretLocation
                )
                if self.render(spelling, text: text, element: element) {
                    rendered = spelling
                }
                try await Task.sleep(for: delay)
                guard self.modelManager.state == .ready else {
                    self.pendingFingerprint = nil
                    return
                }
                let suggestions = try await self.engine.suggestions(
                    for: text,
                    caret: element.caretLocation
                ) { partial in
                    guard !Task.isCancelled, partial != rendered,
                          self.render(partial, text: text, element: element)
                    else { return }
                    rendered = partial
                }
                try Task.checkCancellation()
                guard self.isCurrent(element, text: text) else {
                    self.pendingFingerprint = nil
                    self.displayed = nil
                    self.overlay.clear()
                    return
                }
                self.pendingFingerprint = nil
                self.lastCheckedFingerprint = fingerprint
                if suggestions != rendered {
                    self.render(suggestions, text: text, element: element)
                }
            } catch is CancellationError {
                return
            } catch {
                self?.diagnose("suggestion check failed: \(error.localizedDescription)")
                self?.pendingFingerprint = nil
                self?.lastCheckedFingerprint = fingerprint
            }
        }
    }

    private func isCurrent(_ element: TextFieldElement, text: String) -> Bool {
        guard let focused = focusedElement, focused.isSameElement(as: element) else { return false }
        return element.text == text
    }

    /// Draws `suggestions` added to those already shown for `text`. Returns
    /// false without drawing when the field changed since `text` was read.
    @discardableResult
    private func render(
        _ suggestions: [WritingSuggestion],
        text: String,
        element: TextFieldElement
    ) -> Bool {
        guard isCurrent(element, text: text) else { return false }
        var state = displayed?.carried(to: text)
            ?? DisplayedSuggestions(text: text, dismissed: savedDismissals[fingerprintFor(text)] ?? [])
        let hidden = Set(state.dismissed.map(\.id))
        state.shown = SuggestionCarryover.merge(state.shown, suggestions.filter { !hidden.contains($0.id) })
        displayed = state
        let positioned = state.shown.compactMap { suggestion -> (WritingSuggestion, CGRect)? in
            guard let bounds = element.bounds(for: suggestion.range) else { return nil }
            return (suggestion, bounds)
        }
        diagnose("rendering \(positioned.count) of \(state.shown.count) suggestions")
        overlay.show(
            suggestions: positioned,
            onAccept: { [weak self] suggestion in self?.apply(suggestion, to: element) },
            onDismiss: { [weak self] suggestion in self?.dismiss(suggestion) }
        )
        return true
    }

    private func dismiss(_ suggestion: WritingSuggestion) {
        displayed?.shown.removeAll { $0.id == suggestion.id }
        displayed?.dismissed.append(suggestion)
        rerenderLast()
    }

    private func apply(_ suggestion: WritingSuggestion, to element: TextFieldElement) {
        guard let current = element.text,
              let range = Range(suggestion.range, in: current),
              String(current[range]) == suggestion.source
        else {
            diagnose("accept skipped: field text no longer matches the suggestion")
            overlay.clear()
            return
        }
        var updated = current
        updated.replaceSubrange(range, with: suggestion.replacement)

        if element.isWebContent {
            if element.typeReplacement(suggestion.range, with: suggestion.replacement) {
                diagnose("accepted suggestion via typed input")
                displayed?.shown.removeAll { $0.id == suggestion.id }
                rerenderLast()
                lastCheckedFingerprint = nil
                pendingFingerprint = nil
            } else {
                diagnose("accept failed: the focused field rejected the replacement")
            }
            return
        }
        if element.replaceSelection(suggestion.range, with: suggestion.replacement),
           element.text == updated {
            diagnose("accepted suggestion via selected text")
        } else if element.text == current,
                  element.setText(updated),
                  element.text == updated {
            element.setCaret(suggestion.start + suggestion.replacement.utf16.count)
            diagnose("accepted suggestion via value replacement")
        } else {
            diagnose("accept failed: the focused field rejected the replacement")
        }
        lastCheckedFingerprint = nil
        pendingFingerprint = nil
        refreshFocusedElement(force: true)
    }

    private func fingerprintFor(_ text: String) -> String {
        "\(text.utf16.count):\(text.hashValue)"
    }

    private func diagnose(_ message: String) {
        guard message != lastDiagnostic else { return }
        lastDiagnostic = message
        recentDiagnostics = Array((recentDiagnostics + [message]).suffix(20))
        NSLog("GrammarChecker: %@", message)
    }
}
