import AppKit
import ApplicationServices
import ServiceManagement

@MainActor
protocol CheckingService: AnyObject {
    func start()
    func stop()
}

extension AccessibilityCoordinator: CheckingService {}

protocol LoginItem {
    var isEnabled: Bool { get }
    func register() throws
    func unregister() throws
}

struct SystemLoginItem: LoginItem {
    var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    func register() throws { try SMAppService.mainApp.register() }
    func unregister() throws { try SMAppService.mainApp.unregister() }
}

/// Operating-system services the app controller depends on.
@MainActor
struct AppEnvironment {
    var isTrusted: () -> Bool = { AXIsProcessTrusted() }
    var requestTrust: () -> Void = {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
    }
    var openAccessibilitySettings: () -> Void = AccessibilitySettings.open
    var defaults: UserDefaults = .standard
    var loginItem: LoginItem = SystemLoginItem()
    var trustPollInterval: TimeInterval = 2
    /// Shows a confirmation with `title`, `message`, and a destructive
    /// `action` button; returns whether the user chose the action.
    var confirm: (_ title: String, _ message: String, _ action: String) -> Bool = { title, message, action in
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
    var presentError: (_ title: String, _ message: String) -> Void = { title, message in
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let modelManager: ModelManager
    private let checking: CheckingService
    private let environment: AppEnvironment
    private var settingsWindow: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var trustMonitor: Timer?
    private(set) var accessibilityTrusted = false
    private(set) var active = false

    private static let didRequestAccessibilityKey = "didRequestAccessibilityPermission"

    init(modelManager: ModelManager, checking: CheckingService, environment: AppEnvironment? = nil) {
        self.modelManager = modelManager
        self.checking = checking
        self.environment = environment ?? AppEnvironment()
        super.init()
    }

    convenience override init() {
        let modelManager = ModelManager()
        let coordinator = AccessibilityCoordinator(modelManager: modelManager, overlay: OverlayController())
        self.init(modelManager: modelManager, checking: coordinator)
    }

    var menu: NSMenu? { statusItem.menu }

    private(set) var enabled: Bool {
        get { environment.defaults.object(forKey: "checkingEnabled") as? Bool ?? true }
        set { environment.defaults.set(newValue, forKey: "checkingEnabled") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem.button?.image = NSImage(
            systemSymbolName: "text.badge.checkmark",
            accessibilityDescription: "GrammarChecker"
        )
        statusItem.button?.toolTip = "GrammarChecker"

        observers.append(NotificationCenter.default.addObserver(
            forName: .modelStateDidChange,
            object: modelManager,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.rebuildMenu() }
        })

        registerLaunchAtLoginOnFirstRun()
        setEnabled(enabled)
    }

    func applicationWillTerminate(_ notification: Notification) {
        observers.forEach(NotificationCenter.default.removeObserver)
        trustMonitor?.invalidate()
        checking.stop()
        modelManager.unload()
    }

    func rebuildMenu() {
        let menu = NSMenu()

        let needsPermission = enabled && !accessibilityTrusted
        let stateTitle = needsPermission
            ? "Accessibility permission required"
            : modelManager.state.description
        let state = NSMenuItem(title: stateTitle, action: nil, keyEquivalent: "")
        state.isEnabled = false
        menu.addItem(state)

        if needsPermission {
            let permission = NSMenuItem(
                title: "Open Accessibility Settings…",
                action: #selector(openAccessibilitySettings),
                keyEquivalent: ""
            )
            permission.target = self
            menu.addItem(permission)
        }

        let toggle = NSMenuItem(
            title: enabled ? "Turn GrammarChecker Off" : "Turn GrammarChecker On",
            action: #selector(toggleEnabled),
            keyEquivalent: ""
        )
        toggle.target = self
        menu.addItem(toggle)

        let login = NSMenuItem(
            title: "Launch at Login",
            action: #selector(toggleLaunchAtLogin),
            keyEquivalent: ""
        )
        login.target = self
        login.state = environment.loginItem.isEnabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        if modelManager.modelExists {
            let remove = NSMenuItem(title: "Remove Downloaded Model…", action: #selector(removeModel), keyEquivalent: "")
            remove.target = self
            menu.addItem(remove)
        }

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit GrammarChecker", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem.menu = menu
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        if value {
            accessibilityTrusted = environment.isTrusted()
            if !accessibilityTrusted {
                requestAccessibilityPermissionOnce()
            }
            startTrustMonitor()
            updateActivation()
        } else {
            trustMonitor?.invalidate()
            trustMonitor = nil
            deactivate()
        }
        rebuildMenu()
    }

    /// Accessibility APIs such as `AXObserverCreate` re-trigger the system
    /// permission prompt when the app is untrusted, so the app stays dormant
    /// and only polls `AXIsProcessTrusted()`, which never prompts.
    private func startTrustMonitor() {
        trustMonitor?.invalidate()
        trustMonitor = Timer.scheduledTimer(withTimeInterval: environment.trustPollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.trustMonitorFired() }
        }
    }

    func trustMonitorFired() {
        let trusted = environment.isTrusted()
        guard trusted != accessibilityTrusted else { return }
        accessibilityTrusted = trusted
        updateActivation()
        rebuildMenu()
    }

    private func updateActivation() {
        guard enabled, accessibilityTrusted else {
            deactivate()
            return
        }
        environment.defaults.removeObject(forKey: Self.didRequestAccessibilityKey)
        guard !active else { return }
        active = true
        checking.start()
        Task { await modelManager.prepare() }
    }

    private func deactivate() {
        active = false
        checking.stop()
        modelManager.cancelAndUnload()
    }

    @objc func toggleEnabled() {
        setEnabled(!enabled)
    }

    @objc func toggleLaunchAtLogin() {
        do {
            if environment.loginItem.isEnabled {
                try environment.loginItem.unregister()
            } else {
                try environment.loginItem.register()
            }
        } catch {
            presentError(title: "Could Not Change Login Item", message: error.localizedDescription)
        }
        rebuildMenu()
    }

    @objc func showSettings() {
        if settingsWindow == nil {
            let controller = SettingsViewController(
                modelManager: modelManager,
                openAccessibilitySettings: environment.openAccessibilitySettings
            )
            let window = NSWindow(contentViewController: controller)
            window.title = "GrammarChecker Settings"
            window.styleMask = [.titled, .closable]
            window.setContentSize(NSSize(width: 520, height: 360))
            window.isReleasedWhenClosed = false
            settingsWindow = window
        }
        settingsWindow?.center()
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    var settingsViewController: NSViewController? { settingsWindow?.contentViewController }

    @objc func removeModel() {
        guard environment.confirm(
            "Remove the downloaded model?",
            "GrammarChecker will download it again the next time checking is enabled.",
            "Remove"
        ) else { return }
        do {
            deactivate()
            try modelManager.removeModel()
            updateActivation()
        } catch {
            presentError(title: "Could Not Remove Model", message: error.localizedDescription)
        }
    }

    private func requestAccessibilityPermissionOnce() {
        let defaults = environment.defaults
        guard !defaults.bool(forKey: Self.didRequestAccessibilityKey) else { return }
        defaults.set(true, forKey: Self.didRequestAccessibilityKey)
        environment.requestTrust()
    }

    @objc func openAccessibilitySettings() {
        environment.openAccessibilitySettings()
    }

    private func registerLaunchAtLoginOnFirstRun() {
        let key = "didConfigureLaunchAtLogin"
        guard !environment.defaults.bool(forKey: key) else { return }
        do {
            try environment.loginItem.register()
        } catch {
            // A Debug build in DerivedData may not be accepted as a login item.
        }
        environment.defaults.set(true, forKey: key)
    }

    private func presentError(title: String, message: String) {
        environment.presentError(title, message)
    }
}

enum AccessibilitySettings {
    static func open() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }
}

@MainActor
final class SettingsViewController: NSViewController {
    private let modelManager: ModelManager
    private let openAccessibilitySettings: () -> Void
    let stateLabel = NSTextField(labelWithString: "")
    let progress = NSProgressIndicator()
    private var observer: NSObjectProtocol?

    init(modelManager: ModelManager, openAccessibilitySettings: @escaping () -> Void = AccessibilitySettings.open) {
        self.modelManager = modelManager
        self.openAccessibilitySettings = openAccessibilitySettings
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let title = NSTextField(labelWithString: "GrammarChecker")
        title.font = .systemFont(ofSize: 22, weight: .semibold)
        let detail = NSTextField(wrappingLabelWithString:
            "Writing is checked locally. GrammarChecker requires Accessibility permission to read supported focused text fields. Password and secure fields are never inspected."
        )
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = 1

        let permission = NSButton(title: "Open Accessibility Settings", target: self, action: #selector(openAccessibility))
        let retry = NSButton(title: "Download / Retry Model", target: self, action: #selector(retryDownload))
        let cancel = NSButton(title: "Cancel Download", target: self, action: #selector(cancelDownload))
        let controls = NSStackView(views: [permission, retry, cancel])
        controls.orientation = .horizontal
        controls.spacing = 8

        let stack = NSStackView(views: [title, detail, stateLabel, progress, controls])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 24),
            progress.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        view = container
        update()
        observer = NotificationCenter.default.addObserver(
            forName: .modelStateDidChange,
            object: modelManager,
            queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.update() } }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    @objc func openAccessibility() {
        openAccessibilitySettings()
    }

    @objc func retryDownload() {
        Task { await modelManager.prepare(forceDownload: true) }
    }

    @objc func cancelDownload() {
        modelManager.cancelDownload()
    }

    private func update() {
        stateLabel.stringValue = modelManager.state.description
        progress.doubleValue = modelManager.downloadProgress
        progress.isHidden = !modelManager.state.isDownloading
    }
}
