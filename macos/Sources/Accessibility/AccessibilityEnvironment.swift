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
}

@MainActor
protocol AccessibilityEnvironment: AnyObject {
    var isTrusted: Bool { get }
    /// The frontmost application, or nil when there is none or it is this app.
    var frontmostApplication: pid_t? { get }
    var observedApplication: pid_t? { get }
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
        let role: String? = copyAttribute(element, kAXRoleAttribute)
        let subrole: String? = copyAttribute(element, kAXSubroleAttribute)
        if subrole == "AXSecureTextField" || role == kAXSecureTextFieldSubrole as String { return false }
        let supportedRoles = [
            kAXTextFieldRole as String,
            kAXTextAreaRole as String,
            kAXComboBoxRole as String,
            "AXSearchField"
        ]
        guard let role, supportedRoles.contains(role) else { return false }
        var settable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
        return settable.boolValue || role == kAXTextAreaRole as String || role == kAXTextFieldRole as String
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

    func bounds(for range: NSRange) -> CGRect? {
        var cfRange = CFRange(location: range.location, length: max(1, range.length))
        guard let rangeValue = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var output: CFTypeRef?
        let result = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeValue,
            &output
        )
        if result == .success, let value = output, CFGetTypeID(value) == AXValueGetTypeID() {
            var rect = CGRect.zero
            if AXValueGetValue(value as! AXValue, .cgRect, &rect), !rect.isEmpty { return rect }
        }
        return firefoxBounds(for: range)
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

    private func firefoxBounds(for range: NSRange) -> CGRect? {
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
        var rect = CGRect.zero
        return AXValueGetValue(value as! AXValue, .cgRect, &rect) && !rect.isEmpty ? rect : nil
    }
}

private func copyAttribute<T>(_ element: AXUIElement, _ attribute: String) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
        return nil
    }
    return value as? T
}
