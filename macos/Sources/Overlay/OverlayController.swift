import AppKit

@MainActor
final class OverlayController: SuggestionOverlay {
    private struct Hotspot {
        let suggestion: WritingSuggestion
        /// The suggested word range plus its underline, in Cocoa screen coordinates.
        let frame: NSRect
        let underline: NSRect
    }

    private let hoverDelay: TimeInterval
    private let hoverCloseDelay: TimeInterval
    private let pointerLocation: () -> NSPoint
    private let monitorsMouse: Bool

    private(set) var underlinePanels: [NSPanel] = []
    private(set) var cardPanel: NSPanel?
    private(set) var cardSuggestionID: String?
    private(set) var cardOpenedByHover = false
    private var hotspots: [Hotspot] = []
    private var mouseMonitor: Any?
    private var hoverTimer: Timer?
    private var hoveredSuggestionID: String?
    private var hoverCloseTimer: Timer?
    private var pointerLeftCardAt: Date?
    private var onAccept: ((WritingSuggestion) -> Void)?
    private var onDismiss: ((WritingSuggestion) -> Void)?

    init(
        hoverDelay: TimeInterval = 1.0,
        hoverCloseDelay: TimeInterval = 0.6,
        monitorsMouse: Bool = true,
        pointerLocation: @escaping () -> NSPoint = { NSEvent.mouseLocation }
    ) {
        self.monitorsMouse = monitorsMouse
        self.hoverDelay = hoverDelay
        self.hoverCloseDelay = hoverCloseDelay
        self.pointerLocation = pointerLocation
    }

    func show(
        suggestions: [(WritingSuggestion, CGRect)],
        onAccept: @escaping (WritingSuggestion) -> Void,
        onDismiss: @escaping (WritingSuggestion) -> Void
    ) {
        clear()
        self.onAccept = onAccept
        self.onDismiss = onDismiss
        for (suggestion, axRect) in suggestions {
            let wordFrame = cocoaFrame(from: axRect)
            let frame = NSRect(x: wordFrame.minX, y: wordFrame.minY - 2, width: max(4, wordFrame.width), height: 4)
            guard frame.width > 1, frame.height > 0 else { continue }
            hotspots.append(Hotspot(suggestion: suggestion, frame: wordFrame.union(frame), underline: frame))
            let underlineColor: NSColor = suggestion.category.isCorrection ? .systemRed : .systemYellow
            let panel = NSPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .statusBar
            panel.backgroundColor = underlineColor
            panel.isOpaque = true
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

            let view = UnderlineView(
                color: underlineColor,
                onClick: { [weak self] in self?.showCard(for: suggestion.id, byHover: false) },
                onHover: { [weak self] in
                    guard let self else { return }
                    self.pointerMoved(to: self.pointerLocation())
                }
            )
            view.frame = NSRect(origin: .zero, size: frame.size)
            view.autoresizingMask = [.width, .height]
            panel.contentView = view
            panel.orderFrontRegardless()
            underlinePanels.append(panel)
        }
        if !hotspots.isEmpty { installMouseMonitor() }
    }

    func clear() {
        removeMouseMonitor()
        cancelHover()
        hotspots.removeAll()
        underlinePanels.forEach { $0.orderOut(nil) }
        underlinePanels.removeAll()
        closeCard()
        onAccept = nil
        onDismiss = nil
    }

    // MARK: - Pointer tracking

    /// Global monitors observe events delivered to other applications without
    /// consuming them, so clicks still place the caret in the target field.
    private func installMouseMonitor() {
        guard monitorsMouse, mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown]
        ) { [weak self] event in
            let location = NSEvent.mouseLocation
            let type = event.type
            Task { @MainActor in
                guard let self else { return }
                if type == .leftMouseDown {
                    self.pointerClicked(at: location)
                } else {
                    self.pointerMoved(to: location)
                }
            }
        }
    }

    private func removeMouseMonitor() {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
    }

    private func hotspot(at location: NSPoint) -> Hotspot? {
        hotspots.first { $0.frame.insetBy(dx: -1, dy: -1).contains(location) }
    }

    func pointerMoved(to location: NSPoint) {
        let hovered = hotspot(at: location)?.suggestion.id
        guard hovered != hoveredSuggestionID else { return }
        cancelHover()
        hoveredSuggestionID = hovered
        guard let hovered, hovered != cardSuggestionID else { return }
        let timer = Timer(timeInterval: hoverDelay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.hoveredSuggestionID == hovered else { return }
                self.showCard(for: hovered, byHover: true)
            }
        }
        // Common modes keep hover working while menus or drags track events.
        RunLoop.main.add(timer, forMode: .common)
        hoverTimer = timer
    }

    func pointerClicked(at location: NSPoint) {
        if let hit = hotspot(at: location) {
            cancelHover()
            showCard(for: hit.suggestion.id, byHover: false)
        } else if cardPanel != nil {
            closeCard()
        }
    }

    private func cancelHover() {
        hoverTimer?.invalidate()
        hoverTimer = nil
        hoveredSuggestionID = nil
    }

    /// Hover-opened cards close once the pointer has left both the word and
    /// the card for a moment. The card is our own window, so global mouse
    /// events are not delivered while the pointer is over it.
    private func startHoverCloseTimer() {
        hoverCloseTimer?.invalidate()
        pointerLeftCardAt = nil
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkHoverCardPointer() }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverCloseTimer = timer
    }

    private func checkHoverCardPointer() {
        guard cardOpenedByHover, let card = cardPanel, let id = cardSuggestionID else { return }
        let location = pointerLocation()
        let overCard = card.frame.insetBy(dx: -8, dy: -8).contains(location)
        let overWord = hotspot(at: location)?.suggestion.id == id
        if overCard || overWord {
            pointerLeftCardAt = nil
        } else if let left = pointerLeftCardAt {
            if Date().timeIntervalSince(left) >= hoverCloseDelay { closeCard() }
        } else {
            pointerLeftCardAt = Date()
        }
    }

    // MARK: - Card

    private func showCard(for suggestionID: String, byHover: Bool) {
        guard let hotspot = hotspots.first(where: { $0.suggestion.id == suggestionID }) else { return }
        if cardSuggestionID == suggestionID, cardPanel != nil {
            if !byHover { cardOpenedByHover = false }
            return
        }
        closeCard()
        let suggestion = hotspot.suggestion
        let controller = SuggestionCardController(
            suggestion: suggestion,
            onAccept: { [weak self] in
                guard let self else { return }
                let handler = self.onAccept
                self.clear()
                handler?(suggestion)
            },
            onDismiss: { [weak self] in
                guard let self else { return }
                let handler = self.onDismiss
                self.clear()
                handler?(suggestion)
            }
        )
        let anchor = hotspot.underline
        let panel = CardPanel(
            contentRect: NSRect(x: anchor.minX, y: anchor.minY - 154, width: 360, height: 146),
            styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.level = .statusBar
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentViewController = controller
        panel.orderFrontRegardless()
        cardPanel = panel
        cardSuggestionID = suggestionID
        cardOpenedByHover = byHover
        if byHover { startHoverCloseTimer() }
    }

    private func closeCard() {
        hoverCloseTimer?.invalidate()
        hoverCloseTimer = nil
        pointerLeftCardAt = nil
        cardPanel?.orderOut(nil)
        cardPanel = nil
        cardSuggestionID = nil
        cardOpenedByHover = false
    }

    func cocoaFrame(from axRect: CGRect) -> NSRect {
        guard let desktopTop = NSScreen.screens.map(\.frame.maxY).max() else { return .zero }
        return NSRect(x: axRect.minX, y: desktopTop - axRect.maxY, width: axRect.width, height: axRect.height)
    }
}

/// Never takes key status, so the target application keeps keyboard focus
/// and its focused element while the card is shown.
private final class CardPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class UnderlineView: NSView {
    private let color: NSColor
    private let onClick: () -> Void
    private let onHover: () -> Void

    init(color: NSColor, onClick: @escaping () -> Void, onHover: @escaping () -> Void) {
        self.color = color
        self.onClick = onClick
        self.onHover = onHover
        super.init(frame: .zero)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
            owner: self
        ))
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 0.75), xRadius: 1.25, yRadius: 1.25).fill()
    }

    override func mouseEntered(with event: NSEvent) {
        onHover()
    }

    override func mouseDown(with event: NSEvent) {
        onClick()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

/// Buttons in a non-activating panel otherwise spend the first click making
/// the panel key instead of performing their action.
private final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class SuggestionCardController: NSViewController {
    private let suggestion: WritingSuggestion
    private let onAccept: () -> Void
    private let onDismiss: () -> Void

    init(suggestion: WritingSuggestion, onAccept: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        self.suggestion = suggestion
        self.onAccept = onAccept
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let category = NSTextField(labelWithString: suggestion.category.rawValue.capitalized)
        category.textColor = suggestion.category.isCorrection ? .systemRed : .systemOrange
        category.font = .systemFont(ofSize: 12, weight: .semibold)
        let replacement = NSTextField(wrappingLabelWithString: "\(suggestion.source)  →  \(suggestion.replacement)")
        replacement.font = .systemFont(ofSize: 14, weight: .medium)
        let rationale = NSTextField(wrappingLabelWithString: suggestion.rationale)
        rationale.textColor = .secondaryLabelColor
        let accept = FirstMouseButton(title: "Accept", target: self, action: #selector(acceptSuggestion))
        accept.bezelColor = .controlAccentColor
        let dismiss = FirstMouseButton(title: "Dismiss", target: self, action: #selector(dismissSuggestion))
        let buttons = NSStackView(views: [accept, dismiss])
        buttons.orientation = .horizontal

        let stack = NSStackView(views: [category, replacement, rationale, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 12, right: 14)
        view = stack
    }

    @objc private func acceptSuggestion() { onAccept() }
    @objc private func dismissSuggestion() { onDismiss() }
}
