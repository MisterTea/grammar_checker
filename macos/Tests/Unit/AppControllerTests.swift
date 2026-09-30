import AppKit
import XCTest
@testable import GrammarChecker

@MainActor
private final class FakeChecking: CheckingService {
    var startCount = 0
    var stopCount = 0
    var running = false
    func start() { startCount += 1; running = true }
    func stop() { stopCount += 1; running = false }
}

private final class FakeLoginItem: LoginItem {
    var isEnabled = false
    var registerCount = 0
    var error: Error?
    func register() throws {
        registerCount += 1
        if let error { throw error }
        isEnabled = true
    }
    func unregister() throws {
        if let error { throw error }
        isEnabled = false
    }
}

@MainActor
final class AppControllerTests: XCTestCase {
    private var runtime: ClosureRuntime!
    private var manager: ModelManager!
    private var directory: URL!
    private var checking: FakeChecking!
    private var loginItem: FakeLoginItem!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var trusted = true
    private var trustRequests = 0
    private var settingsOpened = 0
    private var confirmAnswer = false
    private var confirmations: [String] = []
    private var errors: [String] = []
    private var frontmost: TargetApplication?

    override func setUp() async throws {
        runtime = ClosureRuntime()
        (manager, directory) = try makeModelManager(runtime: runtime)
        checking = FakeChecking()
        loginItem = FakeLoginItem()
        suiteName = "GrammarCheckerTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeController() -> AppController {
        var environment = AppEnvironment()
        environment.isTrusted = { [unowned self] in self.trusted }
        environment.requestTrust = { [unowned self] in self.trustRequests += 1 }
        environment.openAccessibilitySettings = { [unowned self] in self.settingsOpened += 1 }
        environment.defaults = defaults
        environment.frontmostApplication = { [unowned self] in self.frontmost }
        environment.loginItem = loginItem
        environment.trustPollInterval = 3_600
        environment.confirm = { [unowned self] title, _, _ in
            self.confirmations.append(title)
            return self.confirmAnswer
        }
        environment.presentError = { [unowned self] title, _ in self.errors.append(title) }
        return AppController(modelManager: manager, checking: checking, environment: environment)
    }

    private func launch() -> AppController {
        let controller = makeController()
        controller.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        return controller
    }

    private func titles(_ controller: AppController) -> [String] {
        controller.menu?.items.map { $0.isSeparatorItem ? "-" : $0.title } ?? []
    }

    private func item(_ title: String, in controller: AppController) throws -> NSMenuItem {
        try XCTUnwrap(controller.menu?.items.first { $0.title == title }, "No menu item \(title)")
    }

    private func perform(_ title: String, in controller: AppController) throws {
        let menuItem = try item(title, in: controller)
        let action = try XCTUnwrap(menuItem.action)
        NSApp.sendAction(action, to: menuItem.target, from: menuItem)
    }

    func testLaunchStartsCheckingLoadsTheModelAndBuildsTheMenu() async {
        let controller = launch()
        XCTAssertEqual(checking.startCount, 1)
        XCTAssertTrue(controller.active)
        await waitUntil { self.manager.state == .ready }
        await waitUntil { self.titles(controller).first == "GrammarChecker is ready" }
        XCTAssertEqual(titles(controller), [
            "GrammarChecker is ready",
            "Turn GrammarChecker Off",
            "Launch at Login",
            "-",
            "Settings…",
            "Remove Downloaded Model…",
            "-",
            "Quit GrammarChecker"
        ])
        XCTAssertEqual(trustRequests, 0)
    }

    func testRegistersLaunchAtLoginOnlyOnFirstRun() throws {
        _ = launch()
        XCTAssertEqual(loginItem.registerCount, 1)
        XCTAssertEqual(try item("Launch at Login", in: launch()).state, .on)
        XCTAssertEqual(loginItem.registerCount, 1)
    }

    func testFirstRunIgnoresALoginItemTheSystemRejects() {
        loginItem.error = TestError()
        _ = launch()
        XCTAssertTrue(errors.isEmpty)
        XCTAssertTrue(defaults.bool(forKey: "didConfigureLaunchAtLogin"))
    }

    func testUntrustedAppPromptsOnceAndWaitsForPermission() async throws {
        trusted = false
        let controller = launch()
        XCTAssertEqual(trustRequests, 1)
        XCTAssertEqual(checking.startCount, 0)
        XCTAssertEqual(Array(titles(controller).prefix(2)), [
            "Accessibility permission required",
            "Open Accessibility Settings…"
        ])
        try perform("Open Accessibility Settings…", in: controller)
        XCTAssertEqual(settingsOpened, 1)

        _ = launch()
        XCTAssertEqual(trustRequests, 1, "The system prompt is shown only once")

        trusted = true
        controller.trustMonitorFired()
        XCTAssertEqual(checking.startCount, 1)
        XCTAssertFalse(defaults.bool(forKey: "didRequestAccessibilityPermission"))
        XCTAssertFalse(titles(controller).contains("Open Accessibility Settings…"))
        controller.trustMonitorFired()
        XCTAssertEqual(checking.startCount, 1)
    }

    func testRevokedPermissionStopsChecking() async {
        let controller = launch()
        await waitUntil { self.manager.state == .ready }
        trusted = false
        controller.trustMonitorFired()
        XCTAssertFalse(controller.active)
        XCTAssertEqual(checking.stopCount, 1)
        XCTAssertEqual(manager.state, .disabled)
        XCTAssertFalse(runtime.isReady)
    }

    func testTurningOffStopsCheckingAndUnloadsTheModel() async throws {
        let controller = launch()
        await waitUntil { self.manager.state == .ready }
        try perform("Turn GrammarChecker Off", in: controller)
        XCTAssertFalse(controller.enabled)
        XCTAssertFalse(checking.running)
        XCTAssertEqual(manager.state, .disabled)
        XCTAssertFalse(runtime.isReady)
        XCTAssertEqual(defaults.object(forKey: "checkingEnabled") as? Bool, false)
        await waitUntil { self.titles(controller).first == "GrammarChecker is off" }
        XCTAssertTrue(titles(controller).contains("Turn GrammarChecker On"))

        let relaunched = launch()
        XCTAssertFalse(relaunched.active, "The off setting persists across launches")

        try perform("Turn GrammarChecker On", in: controller)
        XCTAssertTrue(checking.running)
        await waitUntil { self.manager.state == .ready }
        XCTAssertEqual(runtime.loadCount, 2)
    }

    func testTogglesLaunchAtLoginAndReportsErrors() throws {
        let controller = launch()
        try perform("Launch at Login", in: controller)
        XCTAssertFalse(loginItem.isEnabled)
        XCTAssertEqual(try item("Launch at Login", in: controller).state, .off)
        try perform("Launch at Login", in: controller)
        XCTAssertTrue(loginItem.isEnabled)

        loginItem.error = TestError()
        try perform("Launch at Login", in: controller)
        XCTAssertEqual(errors, ["Could Not Change Login Item"])
    }

    func testRemovingTheModelAsksFirst() async throws {
        let controller = launch()
        await waitUntil { self.manager.state == .ready }
        try perform("Remove Downloaded Model…", in: controller)
        XCTAssertEqual(confirmations, ["Remove the downloaded model?"])
        XCTAssertTrue(manager.modelExists)
        XCTAssertEqual(manager.state, .ready)

        confirmAnswer = true
        try perform("Remove Downloaded Model…", in: controller)
        XCTAssertFalse(manager.modelExists)
        XCTAssertTrue(controller.active, "Checking resumes and the model downloads again")
        await waitUntil { if case .failed = self.manager.state { return true } else { return false } }
        await waitUntil { !self.titles(controller).contains("Remove Downloaded Model…") }
    }

    func testTerminateStopsCheckingAndUnloads() async {
        let controller = launch()
        await waitUntil { self.manager.state == .ready }
        controller.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        XCTAssertEqual(checking.stopCount, 1)
        XCTAssertFalse(runtime.isReady)
    }

    func testSettingsWindowTracksTheModelState() async throws {
        let controller = launch()
        await waitUntil { self.manager.state == .ready }
        try perform("Settings…", in: controller)
        let settings = try XCTUnwrap(controller.settingsViewController as? SettingsViewController)
        XCTAssertEqual(settings.stateLabel.stringValue, "GrammarChecker is ready")
        XCTAssertTrue(settings.progress.isHidden)

        settings.cancelDownload()
        await waitUntil { settings.stateLabel.stringValue == "GrammarChecker is off" }

        settings.openAccessibility()
        XCTAssertEqual(settingsOpened, 1)

        controller.showSettings()
        XCTAssertTrue(controller.settingsViewController === settings, "The window is reused")
        settings.view.window?.close()
    }

    func testCardSettingsMenuTurnsApplicationsOffAndOn() throws {
        frontmost = TargetApplication(bundleID: "com.hnc.Discord", name: "Discord")
        let controller = launch()
        func titles() -> [String] { controller.cardSettingsMenu().items.map(\.title) }
        func item(_ title: String) throws -> NSMenuItem {
            try XCTUnwrap(controller.cardSettingsMenu().items.first { $0.title == title }, title)
        }
        XCTAssertEqual(titles(), ["Turn Off in Discord", "", "Settings…"])

        let off = try item("Turn Off in Discord")
        _ = (off.target as? NSObject)?.perform(off.action, with: off)
        frontmost = TargetApplication(bundleID: "com.apple.mail", name: "Mail")
        XCTAssertEqual(titles(), ["Turn Off in Mail", "", "Turned Off In", "Discord", "", "Settings…"])
        XCTAssertFalse(try item("Turned Off In").isEnabled)
        XCTAssertEqual(controller.disabledApplications.all.map(\.bundleID), ["com.hnc.Discord"])

        let settingsItem = try item("Settings…")
        _ = (settingsItem.target as? NSObject)?.perform(settingsItem.action, with: settingsItem)
        let settings = try XCTUnwrap(controller.settingsViewController as? SettingsViewController)
        XCTAssertEqual(settings.listedApplications, ["com.hnc.Discord"])

        let on = try item("Discord")
        _ = (on.target as? NSObject)?.perform(on.action, with: on)
        XCTAssertTrue(controller.disabledApplications.all.isEmpty)
        XCTAssertEqual(settings.listedApplications, [], "The settings list follows the change")
        frontmost = nil
        XCTAssertEqual(titles(), ["", "Settings…"])
        settings.view.window?.close()
    }

    func testSettingsListTurnsApplicationsBackOn() throws {
        let store = DisabledApplications(defaults: defaults)
        store.disable(TargetApplication(bundleID: "com.b", name: "Beta"))
        store.disable(TargetApplication(bundleID: "com.a", name: "Alpha"))
        let settings = SettingsViewController(modelManager: manager, disabledApplications: store)
        _ = settings.view
        XCTAssertEqual(settings.listedApplications, ["com.a", "com.b"])

        func buttons(_ view: NSView) -> [NSButton] {
            ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons)
        }
        let turnOn = try XCTUnwrap(buttons(settings.view).first { $0.identifier?.rawValue == "com.b" })
        turnOn.performClick(nil)
        XCTAssertEqual(settings.listedApplications, ["com.a"])
        XCTAssertEqual(store.all.map(\.name), ["Alpha"])
    }

    func testSettingsRetryDownloadsAgain() async throws {
        let settings = SettingsViewController(modelManager: manager)
        _ = settings.view
        XCTAssertEqual(settings.stateLabel.stringValue, "Model not downloaded")
        settings.retryDownload()
        await waitUntil { settings.stateLabel.stringValue.hasPrefix("Model error:") }
        XCTAssertFalse(manager.modelExists, "A forced download replaces the existing file")
    }
}
