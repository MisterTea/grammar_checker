import SwiftUI

@main
struct GrammarCheckerApp: App {
    @StateObject private var model: CheckerModel
    /// Unit tests are hosted in the app and must not load the model.
    private let isUnitTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    init() {
        let environment = ProcessInfo.processInfo.environment
        var initialText = ""
        #if DEBUG
        if environment["XCTestConfigurationFilePath"] == nil {
            ScriptedGrammarChecker.install(from: environment)
        }
        initialText = environment["E2E_INPUT_TEXT"] ?? ""
        #endif
        _model = StateObject(wrappedValue: CheckerModel(checker: GrammarCheckers.current(), inputText: initialText))
    }

    var body: some Scene {
        WindowGroup {
            if isUnitTestHost {
                Text("Running unit tests")
            } else {
                ContentView(model: model)
            }
        }
    }
}
