import UIKit

/// The keyboard's status, suggestion, and Check / Apply / Dismiss buttons.
@MainActor
final class KeyboardPanelView: UIView {
    let statusLabel = UILabel()
    let suggestionLabel = UILabel()
    let checkButton = UIButton(type: .system)
    let applyButton = UIButton(type: .system)
    let dismissButton = UIButton(type: .system)
    let nextKeyboardButton = UIButton(type: .system)

    var onCheck: () -> Void = {}
    var onApply: () -> Void = {}
    var onDismiss: () -> Void = {}

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .systemBackground

        statusLabel.font = .preferredFont(forTextStyle: .caption1)
        statusLabel.textColor = .secondaryLabel

        suggestionLabel.numberOfLines = 4
        suggestionLabel.font = .preferredFont(forTextStyle: .body)

        checkButton.setTitle("Check", for: .normal)
        checkButton.addTarget(self, action: #selector(checkTapped), for: .touchUpInside)
        applyButton.setTitle("Apply", for: .normal)
        applyButton.addTarget(self, action: #selector(applyTapped), for: .touchUpInside)
        dismissButton.setTitle("Dismiss", for: .normal)
        dismissButton.addTarget(self, action: #selector(dismissTapped), for: .touchUpInside)
        nextKeyboardButton.setImage(UIImage(systemName: "globe"), for: .normal)
        nextKeyboardButton.accessibilityLabel = "Next keyboard"

        statusLabel.accessibilityIdentifier = "keyboardStatus"
        suggestionLabel.accessibilityIdentifier = "keyboardSuggestion"
        checkButton.accessibilityIdentifier = "keyboardCheck"
        applyButton.accessibilityIdentifier = "keyboardApply"
        dismissButton.accessibilityIdentifier = "keyboardDismiss"

        let buttonRow = UIStackView(arrangedSubviews: [nextKeyboardButton, checkButton, applyButton, dismissButton])
        buttonRow.axis = .horizontal
        buttonRow.spacing = 10

        let stack = UIStackView(arrangedSubviews: [statusLabel, suggestionLabel, buttonRow])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10)
        ])
        render(KeyboardSession.Display())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func render(_ display: KeyboardSession.Display) {
        statusLabel.text = display.status
        suggestionLabel.text = display.suggestion
        applyButton.isHidden = !display.showsActions
        dismissButton.isHidden = !display.showsActions
    }

    @objc private func checkTapped() { onCheck() }
    @objc private func applyTapped() { onApply() }
    @objc private func dismissTapped() { onDismiss() }
}
