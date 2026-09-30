import SwiftUI
import UIKit

/// A plain `UITextView`. SwiftUI's `TextEditor` can write its text back into
/// the view after keyboard edits, which leaves a keyboard extension's view of
/// the document empty.
struct InputTextView: UIViewRepresentable {
    @Binding var text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.text = text
        view.delegate = context.coordinator
        view.accessibilityIdentifier = "inputText"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        // Only changes from outside the view are written into it.
        if view.text != text { view.text = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, UITextViewDelegate {
        private let text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func textViewDidChange(_ view: UITextView) {
            if text.wrappedValue != view.text { text.wrappedValue = view.text }
        }
    }
}
