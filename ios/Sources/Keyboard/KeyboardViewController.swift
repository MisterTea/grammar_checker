import UIKit

/// Adapts the input view controller's proxy, which UIKit may replace, to
/// `TextDocument`.
@MainActor
private final class ProxyDocument: TextDocument {
    unowned let controller: UIInputViewController

    init(controller: UIInputViewController) {
        self.controller = controller
    }

    private var proxy: UITextDocumentProxy { controller.textDocumentProxy }
    var documentContextBeforeInput: String? { proxy.documentContextBeforeInput }
    var documentContextAfterInput: String? { proxy.documentContextAfterInput }
    func adjustTextPosition(byCharacterOffset offset: Int) { proxy.adjustTextPosition(byCharacterOffset: offset) }
    func deleteBackward() { proxy.deleteBackward() }
    func insertText(_ text: String) { proxy.insertText(text) }
}

final class KeyboardViewController: UIInputViewController {
    private lazy var session = KeyboardSession(
        checker: GrammarCheckers.current(),
        document: ProxyDocument(controller: self)
    )
    private let panel = KeyboardPanelView()

    override func viewDidLoad() {
        super.viewDidLoad()
        panel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(panel)
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            panel.topAnchor.constraint(equalTo: view.topAnchor),
            panel.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        panel.nextKeyboardButton.addTarget(
            self,
            action: #selector(handleInputModeList(from:with:)),
            for: .allTouchEvents
        )
        panel.onCheck = { [weak self] in self?.session.checkTapped() }
        panel.onApply = { [weak self] in self?.session.applyTapped() }
        panel.onDismiss = { [weak self] in self?.session.dismissTapped() }
        session.onChange = { [weak self] in self?.panel.render($0) }
        session.start()
        panel.render(session.display)
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        panel.nextKeyboardButton.isHidden = !needsInputModeSwitchKey
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        session.textDidChange()
    }
}
