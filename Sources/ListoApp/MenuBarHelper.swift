import AppKit
import Combine
import ServiceManagement
import ListoEngine

/// Listo ships a second bundle, `Contents/Library/LoginItems/ListoMenuBar.app`:
/// the same binary under another bundle id, with no Dock icon or windows,
/// that keeps the menu bar icon and the quick-add key alive while Listo
/// itself is closed. Settings ▸ General turns it on as a macOS login item.
enum AppRole {
    static let mainID = "com.listo.app"
    static let helperID = "com.listo.app.menubar"

    static let isHelper = Bundle.main.bundleIdentifier == helperID

    static func running(_ bundleID: String) -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
    }
}

extension UserDefaults {
    /// The main app's preferences, from either process.
    static let listo: UserDefaults = AppRole.isHelper
        ? UserDefaults(suiteName: AppRole.mainID) ?? .standard
        : .standard
}

/// What the app and its helper tell each other.
enum HelperMessage: String {
    /// helper → app: it's up, let go of the icon and the key.
    case started
    /// helper → app: show the quick-add panel (payload: where the icon is).
    case toggleQuickAdd
    /// helper → app: whether the key could be registered.
    case hotKeyStatus
    /// app → helper: re-read Settings and register the key again.
    case reloadSettings
    /// app → helper: let go of the key while Settings records a new one.
    case suspendHotKey

    private var name: Notification.Name { .init("com.listo.app.helper.\(rawValue)") }

    func post(_ payload: String? = nil) {
        DistributedNotificationCenter.default().postNotificationName(
            name, object: payload, userInfo: nil, deliverImmediately: true)
    }

    /// Observes for the life of the process. `.deliverImmediately` because
    /// by default these are held back while the app is in the background.
    func observe(_ handler: @escaping @MainActor (String?) -> Void) {
        let observer = HelperMessageObserver(handler)
        HelperMessageObserver.all.append(observer)
        DistributedNotificationCenter.default().addObserver(
            observer, selector: #selector(HelperMessageObserver.received(_:)),
            name: name, object: nil, suspensionBehavior: .deliverImmediately)
    }
}

private final class HelperMessageObserver: NSObject {
    static var all: [HelperMessageObserver] = []
    private let handler: @MainActor (String?) -> Void

    init(_ handler: @escaping @MainActor (String?) -> Void) { self.handler = handler }

    @objc func received(_ notification: Notification) {
        let payload = notification.object as? String
        DispatchQueue.main.async { self.handler(payload) }
    }
}

// MARK: - The helper process

@MainActor
enum MenuBarHelper {
    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.mainMenu = editMenu()
        let delegate = MenuBarHelperDelegate()
        app.delegate = delegate // weak, hence the extended lifetime
        withExtendedLifetime(delegate) { app.run() }
    }

    /// Never visible, but ⌘C/⌘V/⌘Z in the panel's field are looked up here.
    private static func editMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem()
        item.submenu = edit
        let menu = NSMenu()
        menu.addItem(item)
        return menu
    }

    /// Opens (or focuses) the Listo.app this helper is embedded in.
    static func openListo() {
        // Listo.app/Contents/Library/LoginItems/ListoMenuBar.app
        var url = Bundle.main.bundleURL
        for _ in 0..<4 { url.deleteLastPathComponent() }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    /// The list Listo would open: the most recent file.
    static func loadList() -> DocumentController? {
        guard let url = RecentFilesStore.storedURLs().first,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let fileDocument = ListoFileDocument()
        fileDocument.text = text
        return DocumentController(fileDocument: fileDocument, fileURL: url)
    }

    /// Adds the task and writes the file, since there's no NSDocument here
    /// to do it. Starts from the file as it is now, not as it was when the
    /// panel opened. `false` if nothing was written.
    static func add(_ title: String, to controller: DocumentController) -> Bool {
        guard let url = controller.fileURL?.resolvingSymlinksInPath(),
              let current = try? String(contentsOf: url, encoding: .utf8) else { return false }
        controller.editor.loadExternalText(current)
        controller.document = controller.editor.document
        controller.syncDocumentText()
        guard let section = controller.document.sections.first else { return false }
        controller.addTask(text: title, toSectionID: section.id)
        guard controller.fileDocument.text != current else { return false }
        do {
            try controller.fileDocument.text.write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }
}

private final class MenuBarHelperDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            QuickAddController.shared.onOpenApp = { MenuBarHelper.openListo() }
            QuickAddController.shared.installInHelper()
        }
    }
}

// MARK: - The login item (main app)

/// Settings ▸ General ▸ "Menu bar icon at login".
@MainActor
final class MenuBarLoginItem: ObservableObject {
    static let shared = MenuBarLoginItem()

    @Published private(set) var isOn = false
    @Published private(set) var needsApproval = false
    @Published private(set) var errorMessage: String?

    private static let wantedKey = "listo.settings.menuBarLoginItem"
    private let service = SMAppService.loginItem(identifier: AppRole.helperID)

    func refresh() {
        let status = service.status
        needsApproval = status == .requiresApproval
        isOn = status == .enabled || needsApproval
    }

    func setEnabled(_ enabled: Bool) {
        errorMessage = nil
        do {
            if enabled {
                try service.register()
            } else {
                // Also stops the running helper; the app then takes the icon
                // back (`QuickAddController`).
                try service.unregister()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
        // A failed registration isn't retried at every launch.
        UserDefaults.listo.set(enabled && isOn, forKey: Self.wantedKey)
        if needsApproval { errorMessage = nil }
        // Deferred so the alert doesn't run inside the toggle's update.
        if enabled, isOn { DispatchQueue.main.async { self.askToOpenSystemSettings() } }
    }

    /// After switching it on: macOS has the final say in System Settings, so
    /// offer to go there.
    private func askToOpenSystemSettings() {
        let alert = NSAlert()
        alert.messageText = needsApproval
            ? L("settings.menuBarHelper.approval", "macOS necesita tu permiso en Ítems de inicio.")
            : L("settings.menuBarHelper.added", "Listo se agregó a los ítems de inicio")
        alert.informativeText = L(
            "settings.menuBarHelper.ask",
            "¿Abrir Ajustes del Sistema ▸ Ítems de inicio para comprobar que Listo esté activado?")
        alert.addButton(withTitle: L("settings.menuBarHelper.openSettings", "Abrir Ajustes del Sistema"))
        alert.addButton(withTitle: L("settings.menuBarHelper.notNow", "Ahora no"))
        if alert.runModal() == .alertFirstButtonReturn { openSystemSettings() }
    }

    func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }

    /// At launch: an app update can lose the registration (the build is
    /// ad-hoc signed, so its signature changes every time), and an enabled
    /// helper may not be running. One the user turned off in System Settings
    /// reports `requiresApproval` and is left alone.
    func restoreIfNeeded() {
        refresh()
        guard UserDefaults.listo.bool(forKey: Self.wantedKey) else { return }
        switch service.status {
        case .notRegistered, .notFound:
            try? service.register()
            refresh()
        case .enabled where AppRole.running(AppRole.helperID) == nil:
            let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LoginItems/ListoMenuBar.app")
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        default:
            break
        }
    }
}
