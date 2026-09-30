import AppKit

@MainActor
func makeAppController() -> AppController? {
    // Unit tests are hosted in the app and create their own controllers.
    guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return nil }
    #if DEBUG
    if let configuration = SystemTestConfiguration() {
        do {
            return try configuration.makeController()
        } catch {
            fatalError("System test configuration failed: \(error)")
        }
    }
    #endif
    return AppController()
}

let isUnitTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
let instanceLock = isUnitTestHost ? nil : SingleInstanceLock.acquire()
if !isUnitTestHost && instanceLock == nil {
    NSLog("GrammarChecker is already running; exiting.")
    exit(0)
}

let application = NSApplication.shared
let delegate = MainActor.assumeIsolated { makeAppController() }
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
