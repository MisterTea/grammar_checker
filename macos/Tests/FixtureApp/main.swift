import AppKit

final class FixtureDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let title = NSTextField(labelWithString: "GrammarChecker Accessibility Fixture")
        title.font = .systemFont(ofSize: 20, weight: .semibold)

        let field = NSTextField(string: "She go to the store yesterday.")
        field.identifier = NSUserInterfaceItemIdentifier("singleLineField")
        field.placeholderString = "Single-line text field"

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        let textView = NSTextView()
        textView.identifier = NSUserInterfaceItemIdentifier("multiLineField")
        textView.string = "Due to the fact that the report is long, it is hard to read."
        scroll.documentView = textView
        scroll.heightAnchor.constraint(equalToConstant: 140).isActive = true

        let secure = NSSecureTextField(string: "She go to teh store due to the fact that it rained.")
        secure.identifier = NSUserInterfaceItemIdentifier("secureField")
        secure.placeholderString = "Password"
        secure.widthAnchor.constraint(equalToConstant: 560).isActive = true

        let stack = NSStackView(views: [title, field, scroll, secure])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        field.widthAnchor.constraint(equalToConstant: 560).isActive = true
        scroll.widthAnchor.constraint(equalToConstant: 560).isActive = true

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 608, height: 340),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "GrammarChecker Fixture"
        window.contentView = stack
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
    }
}

let app = NSApplication.shared
let delegate = FixtureDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
