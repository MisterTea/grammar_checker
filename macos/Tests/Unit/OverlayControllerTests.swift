import AppKit
import XCTest
@testable import GrammarChecker

@MainActor
final class OverlayControllerTests: XCTestCase {
    private var pointer = NSPoint(x: -10_000, y: -10_000)
    private var overlay: OverlayController!
    private var accepted: [String] = []
    private var dismissed: [String] = []

    private let text = "She go to teh store."
    private lazy var grammar = suggestion("She go", in: text, to: "She goes", category: .grammar, rationale: "Agreement")
    private lazy var style = suggestion("store", in: text, to: "shop", category: .style, rationale: "More direct")
    private let grammarRect = CGRect(x: 100, y: 200, width: 48, height: 16)
    private let styleRect = CGRect(x: 300, y: 200, width: 40, height: 16)

    override func setUp() async throws {
        overlay = OverlayController(hoverDelay: 0.05, hoverCloseDelay: 0.05, monitorsMouse: false) { [unowned self] in self.pointer }
        overlay.show(
            suggestions: [(grammar, grammarRect), (style, styleRect)],
            onAccept: { [unowned self] in self.accepted.append($0.source) },
            onDismiss: { [unowned self] in self.dismissed.append($0.source) }
        )
    }

    override func tearDown() async throws {
        overlay.clear()
    }

    private func center(of axRect: CGRect) -> NSPoint {
        let frame = overlay.cocoaFrame(from: axRect)
        return NSPoint(x: frame.midX, y: frame.midY)
    }

    private func button(_ title: String) -> NSButton? {
        func find(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == title { return button }
            return view.subviews.lazy.compactMap(find).first
        }
        return overlay.cardPanel?.contentView.flatMap(find)
    }

    private func labels() -> [String] {
        func collect(_ view: NSView) -> [String] {
            let own = (view as? NSTextField).map { [$0.stringValue] } ?? []
            return own + view.subviews.flatMap(collect)
        }
        return overlay.cardPanel?.contentView.map(collect) ?? []
    }

    func testDrawsAColoredUnderlineBelowEachSuggestion() {
        XCTAssertEqual(overlay.underlinePanels.count, 2)
        XCTAssertEqual(overlay.underlinePanels.map(\.backgroundColor), [.systemRed, .systemYellow])
        let word = overlay.cocoaFrame(from: grammarRect)
        let underline = overlay.underlinePanels[0].frame
        XCTAssertEqual(underline.minX, word.minX)
        XCTAssertEqual(underline.width, word.width)
        XCTAssertEqual(underline.minY, word.minY - 2)
        XCTAssertEqual(underline.height, 4)
        XCTAssertTrue(overlay.underlinePanels.allSatisfy(\.isVisible))
    }

    func testConvertsAccessibilityToCocoaCoordinates() {
        let top = NSScreen.screens.map(\.frame.maxY).max()!
        XCTAssertEqual(overlay.cocoaFrame(from: CGRect(x: 5, y: 10, width: 20, height: 30)),
                       NSRect(x: 5, y: top - 40, width: 20, height: 30))
    }

    private func gear() -> NSButton? {
        func find(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.accessibilityLabel() == "Settings" { return button }
            return view.subviews.lazy.compactMap(find).first
        }
        return overlay.cardPanel?.contentView.flatMap(find)
    }

    func testGearOpensTheSettingsMenuAndKeepsAHoverCardOpen() throws {
        overlay.pointerClicked(at: center(of: grammarRect))
        XCTAssertNil(gear(), "No gear without a settings menu")
        overlay.pointerClicked(at: NSPoint(x: -500, y: -500))

        let menu = NSMenu()
        menu.addItem(withTitle: "Turn Off in Writer", action: nil, keyEquivalent: "")
        overlay.settingsMenu = { menu }
        var presented: [NSMenu] = []
        var openWhilePresented = false
        overlay.presentMenu = { [unowned self] menu, _ in
            presented.append(menu)
            openWhilePresented = self.overlay.menuOpen
        }
        overlay.pointerMoved(to: center(of: grammarRect))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(overlay.cardOpenedByHover)

        try XCTUnwrap(gear()).performClick(nil)
        XCTAssertTrue(presented.first === menu)
        XCTAssertTrue(openWhilePresented)
        XCTAssertFalse(overlay.menuOpen)
        XCTAssertFalse(overlay.cardOpenedByHover, "Using the gear pins the card open")
        XCTAssertNotNil(overlay.cardPanel)
    }

    func testClickingAWordOpensItsCardAndAcceptAppliesIt() throws {
        overlay.pointerClicked(at: center(of: grammarRect))
        XCTAssertEqual(overlay.cardSuggestionID, grammar.id)
        XCTAssertFalse(overlay.cardOpenedByHover)
        XCTAssertEqual(Array(labels().prefix(3)), ["Grammar", "She go  →  She goes", "Agreement"])

        try XCTUnwrap(button("Accept")).performClick(nil)
        XCTAssertEqual(accepted, ["She go"])
        XCTAssertNil(overlay.cardPanel)
        XCTAssertTrue(overlay.underlinePanels.isEmpty, "Accepting clears every underline until the recheck")
    }

    func testDismissButtonReportsTheSuggestion() throws {
        overlay.pointerClicked(at: center(of: styleRect))
        XCTAssertEqual(labels().first, "Style")
        try XCTUnwrap(button("Dismiss")).performClick(nil)
        XCTAssertEqual(dismissed, ["store"])
        XCTAssertTrue(accepted.isEmpty)
        XCTAssertNil(overlay.cardPanel)
    }

    func testClickingElsewhereClosesTheCard() {
        overlay.pointerClicked(at: center(of: grammarRect))
        XCTAssertNotNil(overlay.cardPanel)
        overlay.pointerClicked(at: NSPoint(x: -500, y: -500))
        XCTAssertNil(overlay.cardPanel)
        XCTAssertEqual(overlay.underlinePanels.count, 2)
    }

    func testClickingTheSameWordAgainKeepsTheCard() {
        overlay.pointerClicked(at: center(of: grammarRect))
        let card = overlay.cardPanel
        overlay.pointerClicked(at: center(of: grammarRect))
        XCTAssertTrue(overlay.cardPanel === card)
    }

    func testHoverOpensTheCardAfterADelay() async {
        pointer = center(of: grammarRect)
        overlay.pointerMoved(to: pointer)
        XCTAssertNil(overlay.cardPanel)
        await waitUntil { self.overlay.cardPanel != nil }
        XCTAssertEqual(overlay.cardSuggestionID, grammar.id)
        XCTAssertTrue(overlay.cardOpenedByHover)
    }

    func testLeavingBeforeTheDelayCancelsTheHover() async throws {
        overlay.pointerMoved(to: center(of: grammarRect))
        overlay.pointerMoved(to: NSPoint(x: -500, y: -500))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(overlay.cardPanel)
    }

    func testHoverCardClosesOnceThePointerLeavesWordAndCard() async throws {
        pointer = center(of: grammarRect)
        overlay.pointerMoved(to: pointer)
        await waitUntil { self.overlay.cardPanel != nil }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(overlay.cardPanel, "The card stays while the pointer is on the word")

        pointer = NSPoint(x: -500, y: -500)
        await waitUntil { self.overlay.cardPanel == nil }
    }

    func testClickingAHoverCardPinsIt() async throws {
        pointer = center(of: grammarRect)
        overlay.pointerMoved(to: pointer)
        await waitUntil { self.overlay.cardPanel != nil }
        overlay.pointerClicked(at: pointer)
        XCTAssertFalse(overlay.cardOpenedByHover)
        pointer = NSPoint(x: -500, y: -500)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNotNil(overlay.cardPanel)
    }

    func testClearRemovesUnderlinesAndCard() {
        overlay.pointerClicked(at: center(of: grammarRect))
        overlay.clear()
        XCTAssertTrue(overlay.underlinePanels.isEmpty)
        XCTAssertNil(overlay.cardPanel)
        overlay.pointerClicked(at: center(of: grammarRect))
        XCTAssertNil(overlay.cardPanel)
    }

    func testShowReplacesPreviousSuggestions() {
        overlay.show(suggestions: [(style, styleRect)], onAccept: { _ in }, onDismiss: { _ in })
        XCTAssertEqual(overlay.underlinePanels.count, 1)
        overlay.pointerClicked(at: center(of: grammarRect))
        XCTAssertNil(overlay.cardPanel)
    }
}
