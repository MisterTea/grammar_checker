import SwiftUI
import UIKit

struct ContentView: View {
    @ObservedObject var model: CheckerModel
    @FocusState private var inputFocused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(model.statusText)
                        .accessibilityIdentifier("status")
                    Button("Open Keyboard Settings") {
                        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                        UIApplication.shared.open(url)
                    }
                    .buttonStyle(.bordered)

                    Text("Enable Grammar Keyboard and allow full access. Then use that keyboard in any text field.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    if let errorText = model.errorText {
                        Text(errorText)
                            .foregroundStyle(.red)
                            .font(.footnote)
                            .accessibilityIdentifier("errorText")
                    }

                    Text("Input")
                        .font(.headline)
                    TextEditor(text: $model.inputText)
                        .accessibilityIdentifier("inputText")
                        .focused($inputFocused)
                        .frame(minHeight: 140)
                        .overlay {
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(.gray.opacity(0.3), lineWidth: 1)
                        }

                    Button(model.isChecking ? "Checking..." : "Check Grammar") {
                        inputFocused = false
                        model.check()
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("checkButton")
                    .disabled(!model.canCheck)

                    if !model.outputText.isEmpty {
                        Text("Corrected")
                            .font(.headline)
                        Text(model.outputText)
                            .accessibilityIdentifier("outputText")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color(.secondarySystemBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
                .padding(16)
            }
            .navigationTitle("Grammar Checker")
            .task { await model.initializeModel() }
        }
    }
}
