import AppKit
import ApplicationServices

enum AccessibilityEvent: Equatable {
    case applicationActivated
    case focusChanged
    case valueChanged
    case selectionChanged
    case moved
}

/// A focused text element in another application.
@MainActor
protocol TextFieldElement: AnyObject {
    func isSameElement(as other: TextFieldElement) -> Bool
    var isSupportedEditable: Bool { get }
    var characterCount: Int? { get }
    var text: String? { get }
    var caretLocation: Int? { get }
    /// Screen bounds in Accessibility (top-left origin) coordinates.
    func bounds(for range: NSRange) -> CGRect?
    /// Selects `range` and replaces the selection. Some apps report success
    /// without changing the field, so callers verify by rereading `text`.
    func replaceSelection(_ range: NSRange, with replacement: String) -> Bool
    func setText(_ text: String) -> Bool
    func setCaret(_ location: Int)
    /// Web page editors, whose own state Accessibility writes bypass.
    var isWebContent: Bool { get }
    /// Selects `range` and types `replacement`; the text changes after the
    /// app handles the keystrokes.
    func typeReplacement(_ range: NSRange, with replacement: String) -> Bool
}

@MainActor
protocol AccessibilityEnvironment: AnyObject {
    var isTrusted: Bool { get }
    /// The frontmost application, or nil when there is none or it is this app.
    var frontmostApplication: pid_t? { get }
    var observedApplication: pid_t? { get }
    func bundleIdentifier(of application: pid_t) -> String?
    func focusedField(of application: pid_t) -> TextFieldElement?
    func start(onEvent: @escaping (AccessibilityEvent) -> Void)
    func stop()
    func observeApplication(_ pid: pid_t)
    func observe(_ field: TextFieldElement)
}

@MainActor
final class SystemAccessibilityEnvironment: AccessibilityEnvironment {
    private var workspaceObserver: NSObjectProtocol?
    private var axObserver: AXObserver?
    private(set) var observedApplication: pid_t?
    private var onEvent: ((AccessibilityEvent) -> Void)?

    var isTrusted: Bool { AXIsProcessTrusted() }

    var frontmostApplication: pid_t? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return nil }
        return app.processIdentifier
    }

    func bundleIdentifier(of application: pid_t) -> String? {
        NSRunningApplication(processIdentifier: application)?.bundleIdentifier
    }

    func focusedField(of application: pid_t) -> TextFieldElement? {
        let element: AXUIElement? = copyAttribute(
            AXUIElementCreateApplication(application),
            kAXFocusedUIElementAttribute
        )
        return element.map(AXTextField.init)
    }

    func start(onEvent: @escaping (AccessibilityEvent) -> Void) {
        self.onEvent = onEvent
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.onEvent?(.applicationActivated) }
        }
    }

    func stop() {
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
        workspaceObserver = nil
        removeAXObserver()
        onEvent = nil
    }

    func observeApplication(_ pid: pid_t) {
        guard observedApplication != pid, AXIsProcessTrusted() else { return }
        removeAXObserver()
        var newObserver: AXObserver?
        let result = AXObserverCreate(pid, { _, _, notification, context in
            guard let context else { return }
            let environment = Unmanaged<SystemAccessibilityEnvironment>.fromOpaque(context).takeUnretainedValue()
            let name = notification as String
            DispatchQueue.main.async {
                MainActor.assumeIsolated { environment.received(name) }
            }
        }, &newObserver)
        guard result == .success, let newObserver else { return }

        observedApplication = pid
        axObserver = newObserver
        AXObserverAddNotification(
            newObserver,
            AXUIElementCreateApplication(pid),
            kAXFocusedUIElementChangedNotification as CFString,
            Unmanaged.passUnretained(self).toOpaque()
        )
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(newObserver), .commonModes)
    }

    func observe(_ field: TextFieldElement) {
        guard let axObserver, let field = field as? AXTextField else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        for notification in [
            kAXValueChangedNotification,
            kAXSelectedTextChangedNotification,
            kAXMovedNotification,
            kAXResizedNotification
        ] {
            AXObserverAddNotification(axObserver, field.element, notification as CFString, context)
        }
    }

    private func received(_ notification: String) {
        switch notification {
        case kAXMovedNotification, kAXResizedNotification: onEvent?(.moved)
        case kAXValueChangedNotification: onEvent?(.valueChanged)
        case kAXSelectedTextChangedNotification: onEvent?(.selectionChanged)
        default: onEvent?(.focusChanged)
        }
    }

    private func removeAXObserver() {
        if let axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(axObserver), .commonModes)
        }
        axObserver = nil
        observedApplication = nil
    }
}

@MainActor
final class AXTextField: TextFieldElement {
    let element: AXUIElement

    init(_ element: AXUIElement) {
        self.element = element
    }

    func isSameElement(as other: TextFieldElement) -> Bool {
        guard let other = other as? AXTextField else { return false }
        return CFEqual(element, other.element)
    }

    var isSupportedEditable: Bool {
        var settable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
        var names: CFArray?
        AXUIElementCopyAttributeNames(element, &names)
        return Self.isSupportedEditable(
            role: copyAttribute(element, kAXRoleAttribute),
            subrole: copyAttribute(element, kAXSubroleAttribute),
            valueIsSettable: settable.boolValue,
            attributeNames: Set(names as? [String] ?? [])
        )
    }

    /// Web editors (WebKit and Chromium content-editable regions) may report a
    /// value that is not settable but mark themselves with an editable
    /// ancestor. Read-only text such as Terminal's scrollback has neither.
    nonisolated static func isSupportedEditable(
        role: String?,
        subrole: String?,
        valueIsSettable: Bool,
        attributeNames: Set<String>
    ) -> Bool {
        if subrole == "AXSecureTextField" || role == kAXSecureTextFieldSubrole as String { return false }
        let supportedRoles = [
            kAXTextFieldRole as String,
            kAXTextAreaRole as String,
            kAXComboBoxRole as String,
            "AXSearchField"
        ]
        guard let role, supportedRoles.contains(role) else { return false }
        return valueIsSettable || attributeNames.contains("AXEditableAncestor")
    }

    var characterCount: Int? {
        let count: NSNumber? = copyAttribute(element, kAXNumberOfCharactersAttribute)
        return count?.intValue
    }

    var text: String? {
        var text: String
        if let value: String = copyAttribute(element, kAXValueAttribute) {
            text = value
        } else if let value: NSAttributedString = copyAttribute(element, kAXValueAttribute) {
            text = value.string
        } else {
            return nil
        }
        // Bridged strings take a slow per-character path for hashing and
        // comparison; one native copy is much cheaper for long fields.
        text.makeContiguousUTF8()
        return text
    }

    var caretLocation: Int? {
        guard let value: CFTypeRef = copyAttribute(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange()
        return AXValueGetValue(value as! AXValue, .cfRange, &range) ? range.location : nil
    }

    var isWebContent: Bool {
        let editableAncestor: CFTypeRef? = copyAttribute(element, "AXEditableAncestor")
        return editableAncestor != nil
    }

    func bounds(for range: NSRange) -> CGRect? {
        let range = NSRange(location: range.location, length: max(1, range.length))
        let frame = self.frame
        let candidates: [() -> CGRect?] = [
            { rangeBounds(range, in: self.element) },
            { self.staticTextBounds(for: range) },
            { self.textMarkerBounds(for: range) }
        ]
        for candidate in candidates {
            if let rect = candidate(), Self.isPlausible(rect, forFieldAt: frame) { return rect }
        }
        return nil
    }

    /// Chromium answers range queries it can't resolve with an empty rect or
    /// the whole web view, which would draw an underline across the window.
    nonisolated static func isPlausible(_ rect: CGRect, forFieldAt field: CGRect?) -> Bool {
        guard !rect.isEmpty, !rect.isInfinite else { return false }
        guard let field, !field.isEmpty else { return true }
        let allowed = field.insetBy(dx: -8, dy: -8)
        return rect.width <= allowed.width && rect.height <= allowed.height && allowed.intersects(rect)
    }

    private var frame: CGRect? {
        guard let position: CFTypeRef = copyAttribute(element, kAXPositionAttribute),
              let size: CFTypeRef = copyAttribute(element, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent)
        else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    /// Chromium content-editable fields only report range bounds on their
    /// static text descendants, whose values appear in order in the field's.
    private func staticTextBounds(for range: NSRange) -> CGRect? {
        guard let text else { return nil }
        let full = text as NSString
        var offset = 0
        var result: CGRect?
        for leaf in staticTextDescendants() {
            guard offset < NSMaxRange(range),
                  let value: String = copyAttribute(leaf, kAXValueAttribute), !value.isEmpty
            else { continue }
            let found = full.range(of: value, range: NSRange(location: offset, length: full.length - offset))
            guard found.location != NSNotFound else { continue }
            offset = NSMaxRange(found)
            let overlap = NSIntersectionRange(found, range)
            guard overlap.length > 0,
                  let rect = rangeBounds(
                    NSRange(location: overlap.location - found.location, length: overlap.length),
                    in: leaf
                  )
            else { continue }
            result = result.map { $0.union(rect) } ?? rect
        }
        return result
    }

    private func staticTextDescendants(limit: Int = 300) -> [AXUIElement] {
        var leaves: [AXUIElement] = []
        var visited = 0
        func walk(_ node: AXUIElement, depth: Int) {
            guard depth < 12, visited < limit else { return }
            visited += 1
            let role: String? = copyAttribute(node, kAXRoleAttribute)
            if role == kAXStaticTextRole as String {
                leaves.append(node)
                return
            }
            let children: [AXUIElement] = copyAttribute(node, kAXChildrenAttribute) ?? []
            for child in children { walk(child, depth: depth + 1) }
        }
        let children: [AXUIElement] = copyAttribute(element, kAXChildrenAttribute) ?? []
        for child in children { walk(child, depth: 0) }
        return leaves
    }

    /// Selects `range` and types `replacement` as keyboard input. Web editors
    /// keep their own document model and ignore or are desynchronized by
    /// Accessibility value writes, but handle key events like user typing.
    /// The keystrokes are delivered asynchronously.
    func typeReplacement(_ range: NSRange, with replacement: String) -> Bool {
        var pid: pid_t = 0
        var axRange = CFRange(location: range.location, length: range.length)
        guard AXUIElementGetPid(element, &pid) == .success,
              let rangeValue = AXValueCreate(.cfRange, &axRange),
              AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, rangeValue) == .success,
              waitForSelection(range)
        else { return false }
        let source = CGEventSource(stateID: .privateState)
        func post(virtualKey: CGKeyCode, _ units: [UniChar]) {
            for keyDown in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: keyDown)
                else { continue }
                event.flags = []
                if !units.isEmpty {
                    var units = units
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                }
                event.postToPid(pid)
            }
        }
        if replacement.isEmpty {
            if range.length > 0 { post(virtualKey: 51, []) }
        } else {
            for character in replacement { post(virtualKey: 0, Array(String(character).utf16)) }
        }
        return true
    }

    /// Chromium applies selection changes in its renderer process; typing
    /// before it lands would insert at the old caret.
    private func waitForSelection(_ range: NSRange) -> Bool {
        for attempt in 0..<25 {
            if let value: CFTypeRef = copyAttribute(element, kAXSelectedTextRangeAttribute),
               CFGetTypeID(value) == AXValueGetTypeID() {
                var selected = CFRange()
                if AXValueGetValue(value as! AXValue, .cfRange, &selected),
                   selected.location == range.location, selected.length == range.length {
                    return true
                }
            }
            if attempt < 24 { usleep(8_000) }
        }
        return false
    }

    func replaceSelection(_ range: NSRange, with replacement: String) -> Bool {
        var axRange = CFRange(location: range.location, length: range.length)
        guard let rangeValue = AXValueCreate(.cfRange, &axRange) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, rangeValue) == .success
            && AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, replacement as CFTypeRef) == .success
    }

    func setText(_ text: String) -> Bool {
        AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFTypeRef) == .success
    }

    func setCaret(_ location: Int) {
        var caret = CFRange(location: location, length: 0)
        if let caretValue = AXValueCreate(.cfRange, &caret) {
            AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, caretValue)
        }
    }

    /// Firefox exposes range bounds only through text markers. Chromium
    /// accepts the same calls but indexes from the start of the page, so the
    /// marker range must read back as the expected text.
    private func textMarkerBounds(for range: NSRange) -> CGRect? {
        func parameterized(_ name: String, _ parameter: CFTypeRef) -> CFTypeRef? {
            var output: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(element, name as CFString, parameter, &output) == .success else {
                return nil
            }
            return output
        }
        guard let start = parameterized("AXTextMarkerForIndex", range.location as CFNumber),
              let end = parameterized("AXTextMarkerForIndex", (range.location + range.length) as CFNumber),
              let markerRange = parameterized(
                "AXTextMarkerRangeForUnorderedTextMarkers",
                [start, end] as CFArray
              ),
              let value = parameterized("AXBoundsForTextMarkerRange", markerRange),
              CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        if let markedText = parameterized("AXStringForTextMarkerRange", markerRange) as? String,
           let text, NSMaxRange(range) <= text.utf16.count,
           markedText != (text as NSString).substring(with: range) {
            return nil
        }
        var rect = CGRect.zero
        return AXValueGetValue(value as! AXValue, .cgRect, &rect) && !rect.isEmpty ? rect : nil
    }
}

@MainActor
private func rangeBounds(_ range: NSRange, in element: AXUIElement) -> CGRect? {
    var cfRange = CFRange(location: range.location, length: range.length)
    guard let rangeValue = AXValueCreate(.cfRange, &cfRange) else { return nil }
    var output: CFTypeRef?
    guard AXUIElementCopyParameterizedAttributeValue(
        element,
        kAXBoundsForRangeParameterizedAttribute as CFString,
        rangeValue,
        &output
    ) == .success,
        let value = output, CFGetTypeID(value) == AXValueGetTypeID()
    else { return nil }
    var rect = CGRect.zero
    return AXValueGetValue(value as! AXValue, .cgRect, &rect) ? rect : nil
}

private func copyAttribute<T>(_ element: AXUIElement, _ attribute: String) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
        return nil
    }
    return value as? T
}
