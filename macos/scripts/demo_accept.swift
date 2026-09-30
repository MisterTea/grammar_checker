// Hovers each word in the focused TextEdit field and clicks the
// GrammarChecker card's Accept button, for recording demos.
// Usage: swift demo_accept.swift word [word ...]
import AppKit
import ApplicationServices

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func find(_ element: AXUIElement, depth: Int = 0, where match: (AXUIElement) -> Bool) -> AXUIElement? {
    if match(element) { return element }
    guard depth < 12 else { return nil }
    for child in children(element) {
        if let found = find(child, depth: depth + 1, where: match) { return found }
    }
    return nil
}

func app(_ bundleID: String) -> AXUIElement? {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        .map { AXUIElementCreateApplication($0.processIdentifier) }
}

func role(_ element: AXUIElement) -> String? { attribute(element, kAXRoleAttribute) as? String }

func frame(_ element: AXUIElement) -> CGRect? {
    guard let position = attribute(element, kAXPositionAttribute),
          let size = attribute(element, kAXSizeAttribute) else { return nil }
    var point = CGPoint.zero
    var extent = CGSize.zero
    AXValueGetValue(position as! AXValue, .cgPoint, &point)
    AXValueGetValue(size as! AXValue, .cgSize, &extent)
    return CGRect(origin: point, size: extent)
}

func bounds(of word: String, in field: AXUIElement) -> CGRect? {
    guard let text = attribute(field, kAXValueAttribute) as? String,
          let range = text.range(of: word) else { return nil }
    let ns = NSRange(range, in: text)
    var cfRange = CFRange(location: ns.location, length: ns.length)
    guard let rangeValue = AXValueCreate(.cfRange, &cfRange) else { return nil }
    var value: CFTypeRef?
    guard AXUIElementCopyParameterizedAttributeValue(
        field, kAXBoundsForRangeParameterizedAttribute as CFString, rangeValue, &value) == .success
    else { return nil }
    var rect = CGRect.zero
    AXValueGetValue(value as! AXValue, .cgRect, &rect)
    return rect
}

func glide(to target: CGPoint) {
    let start = CGEvent(source: nil)?.location ?? target
    for step in 1...30 {
        let t = CGFloat(step) / 30
        let point = CGPoint(x: start.x + (target.x - start.x) * t, y: start.y + (target.y - start.y) * t)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(15_000)
    }
}

func click(_ point: CGPoint) {
    glide(to: point)
    usleep(300_000)
    for type in [CGEventType.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(80_000)
    }
}

func acceptButton() -> AXUIElement? {
    guard let checker = app("com.mistertea.grammarchecker.macos") else { return nil }
    return find(checker) { role($0) == kAXButtonRole as String && (attribute($0, kAXTitleAttribute) as? String) == "Accept" }
}

guard let textEdit = app("com.apple.TextEdit"),
      let field = find(textEdit, where: { role($0) == kAXTextAreaRole as String })
else { fatalError("TextEdit text area not found") }

for word in CommandLine.arguments.dropFirst() {
    let deadline = Date().addingTimeInterval(30)
    var accepted = false
    while !accepted, Date() < deadline {
        guard let rect = bounds(of: word, in: field) else { break }
        glide(to: CGPoint(x: rect.midX, y: rect.maxY - 3))
        let cardDeadline = Date().addingTimeInterval(3)
        while Date() < cardDeadline {
            if let button = acceptButton(), let buttonFrame = frame(button) {
                usleep(1_200_000)
                click(CGPoint(x: buttonFrame.midX, y: buttonFrame.midY))
                accepted = true
                break
            }
            usleep(200_000)
        }
        if !accepted {
            glide(to: CGPoint(x: rect.midX, y: rect.maxY + 60))
            usleep(500_000)
        }
    }
    print(accepted ? "accepted \(word)" : "no card for \(word)")
    usleep(1_500_000)
}
