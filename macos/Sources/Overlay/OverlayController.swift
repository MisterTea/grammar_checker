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
    /// The menu behind the card's gear button; without one the card has no gear.
    var settingsMenu: (() -> NSMenu?)?
    /// Shows `menu` below `view`; replaced in tests because menu tracking is modal.
    var presentMenu: (NSMenu, NSView) -> Void = { menu, view in
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.minY - 4), in: view)
    }
    private(set) var menuOpen = false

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
        guard cardOpenedByHover, !menuOpen, let card = cardPanel, let id = cardSuggestionID else { return }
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
            },
            onSettings: settingsMenu == nil ? nil : { [weak self] button in self?.openSettingsMenu(from: button) }
        )
        let anchor = hotspot.underline
        let size = controller.view.fittingSize
        var origin = NSPoint(x: anchor.minX, y: anchor.minY - size.height - 6)
        if let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) }) {
            let visible = screen.visibleFrame
            if origin.y < visible.minY { origin.y = anchor.maxY + 22 }
            origin.x = min(max(origin.x, visible.minX + 4), visible.maxX - size.width - 4)
        }
        let panel = CardPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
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

    private func openSettingsMenu(from button: NSView) {
        guard let menu = settingsMenu?() else { return }
        cardOpenedByHover = false
        menuOpen = true
        presentMenu(menu, button)
        menuOpen = false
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
/// Drawn by hand because the card's panel is never key, and AppKit renders
/// buttons in inactive windows without their accent color.
private final class FirstMouseButton: NSButton {
    private let isPrimary: Bool

    init(title: String, isPrimary: Bool, target: AnyObject, action: Selector) {
        self.isPrimary = isPrimary
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 7
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: isPrimary ? .semibold : .regular),
            .foregroundColor: isPrimary ? NSColor.white : NSColor.labelColor
        ])
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(width: max(76, size.width + 28), height: 28)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let base: NSColor = isPrimary
                ? .controlAccentColor
                : isDark ? NSColor(white: 1, alpha: 0.16) : NSColor(white: 0, alpha: 0.07)
            let color = isHighlighted ? base.blended(withFraction: 0.2, of: .black) ?? base : base
            layer?.backgroundColor = color.cgColor
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class GearButton: NSButton {
    init(target: AnyObject, action: Selector) {
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        imagePosition = .imageOnly
        contentTintColor = .secondaryLabelColor
        toolTip = "GrammarChecker settings"
        setAccessibilityLabel("Settings")
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: 22, height: 22) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class SuggestionCardController: NSViewController {
    private let suggestion: WritingSuggestion
    private let onAccept: () -> Void
    private let onDismiss: () -> Void
    private let onSettings: ((NSView) -> Void)?

    init(
        suggestion: WritingSuggestion,
        onAccept: @escaping () -> Void,
        onDismiss: @escaping () -> Void,
        onSettings: ((NSView) -> Void)?
    ) {
        self.suggestion = suggestion
        self.onAccept = onAccept
        self.onDismiss = onDismiss
        self.onSettings = onSettings
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    static let width: CGFloat = 340
    private static let padding: CGFloat = 18

    override func loadView() {
        let tint: NSColor = suggestion.category.isCorrection ? .systemRed : .systemOrange
        let textWidth = Self.width - 2 * Self.padding

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.backgroundColor = tint.cgColor
        dot.layer?.cornerRadius = 4
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8)
        ])
        let category = NSTextField(labelWithString: suggestion.category.rawValue.capitalized)
        category.textColor = tint
        category.font = .systemFont(ofSize: 12, weight: .semibold)
        let header = NSStackView(views: [dot, category])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        if onSettings != nil {
            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            header.addArrangedSubview(spacer)
            header.addArrangedSubview(GearButton(target: self, action: #selector(openSettings)))
        }

        let replacement = NSTextField(wrappingLabelWithString: "")
        replacement.attributedStringValue = changeText()
        replacement.preferredMaxLayoutWidth = textWidth
        let rationale = NSTextField(wrappingLabelWithString: suggestion.rationale)
        rationale.font = .systemFont(ofSize: 12)
        rationale.textColor = .secondaryLabelColor
        rationale.preferredMaxLayoutWidth = textWidth

        let dismiss = FirstMouseButton(title: "Dismiss", isPrimary: false, target: self, action: #selector(dismissSuggestion))
        let accept = FirstMouseButton(title: "Accept", isPrimary: true, target: self, action: #selector(acceptSuggestion))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [spacer, dismiss, accept])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let stack = NSStackView(views: [header, replacement, rationale, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.setCustomSpacing(10, after: header)
        stack.setCustomSpacing(16, after: rationale)
        stack.edgeInsets = NSEdgeInsets(
            top: Self.padding, left: Self.padding, bottom: Self.padding, right: Self.padding
        )
        stack.translatesAutoresizingMaskIntoConstraints = false

        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        background.layer?.masksToBounds = true
        background.layer?.borderWidth = 0.5
        background.layer?.borderColor = NSColor.separatorColor.cgColor
        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: Self.width),
            buttons.widthAnchor.constraint(equalToConstant: textWidth),
            header.widthAnchor.constraint(equalToConstant: textWidth),
            replacement.widthAnchor.constraint(lessThanOrEqualToConstant: textWidth),
            rationale.widthAnchor.constraint(lessThanOrEqualToConstant: textWidth)
        ])
        view = background
    }

    /// The source struck through, then the replacement.
    private func changeText() -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 14, weight: .medium)
        let text = NSMutableAttributedString(string: suggestion.source, attributes: [
            .font: font,
            .foregroundColor: NSColor.secondaryLabelColor,
            .strikethroughStyle: NSUnderlineStyle.single.rawValue
        ])
        text.append(NSAttributedString(string: "  →  ", attributes: [
            .font: font,
            .foregroundColor: NSColor.tertiaryLabelColor
        ]))
        text.append(NSAttributedString(string: suggestion.replacement, attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
            .foregroundColor: NSColor.labelColor
        ]))
        return text
    }

    @objc private func openSettings(_ sender: NSButton) { onSettings?(sender) }
    @objc private func acceptSuggestion() { onAccept() }
    @objc private func dismissSuggestion() { onDismiss() }
}
