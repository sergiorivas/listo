import SwiftUI
import AppKit
import Combine
import Carbon.HIToolbox
import ListoEngine

/// A system-wide hot key through Carbon's `RegisterEventHotKey`: unlike an
/// `NSEvent` global monitor it needs no Accessibility permission, and it
/// swallows the keystroke instead of also passing it to the frontmost app.
final class GlobalHotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: () -> Void
    private let hotKeyID: UInt32
    private static var nextID: UInt32 = 1

    init?(keyCode: Int, modifiers: Int, action: @escaping () -> Void) {
        self.action = action
        hotKeyID = Self.nextID
        Self.nextID += 1
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        // Every instance's handler sees every hot key the app registered, so
        // each one only acts on its own id and passes the rest along.
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData, let event else { return OSStatus(eventNotHandledErr) }
            let hotKey = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            var pressed = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &pressed)
            guard status == noErr, pressed.signature == GlobalHotKey.signature,
                  pressed.id == hotKey.hotKeyID else { return OSStatus(eventNotHandledErr) }
            DispatchQueue.main.async { hotKey.action() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
        guard installed == noErr else { return nil }
        let id = EventHotKeyID(signature: Self.signature, id: hotKeyID)
        let registered = RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), id,
                                             GetApplicationEventTarget(), 0, &hotKeyRef)
        guard registered == noErr else {
            if let handlerRef { RemoveEventHandler(handlerRef) }
            return nil
        }
    }

    private static let signature = OSType(0x4C53_544F) // "LSTO"

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}

/// The menu bar icon (right-click for a menu) and one system-wide key
/// (⌃⌥⌘T by default, set in Settings) open the same panel on the first column of the frontmost open
/// document, without bringing its window forward: its top 3 tasks plus a
/// focused field to add one. Clicking the tasks opens Listo. Esc, a click elsewhere or the key again close it.
///
/// A non-activating `NSPanel` rather than an `NSPopover`: a popover can only
/// take typing if the app is activated, which would raise every Listo
/// window over whatever the user was doing. The panel takes key focus while
/// Listo stays in the background, like Spotlight.
@MainActor
final class QuickAddController: NSObject, NSWindowDelegate, ObservableObject {
    static let shared = QuickAddController()

    private var statusItem: NSStatusItem?
    private var hotKey: GlobalHotKey?
    private var panel: QuickAddPanel?
    private var shortcutObserver: AnyCancellable?
    private var settingsObserver: AnyCancellable?
    private var helperExitObserver: DispatchSourceProcess?
    /// Whether this process has the icon and the hot key. The main app hands
    /// both to the login-item helper while that is running.
    private var ownsMenuBar = false
    /// Brings Listo to the front (the panel's tasks and button, the menu).
    var onOpenApp: () -> Void = {}
    /// Set when the configured shortcut couldn't be registered (usually
    /// because another app already owns it); Settings shows a warning.
    @Published private(set) var hotKeyUnavailable = false

    /// Main app: own the icon and the key unless the helper is running.
    func install() {
        HelperMessage.started.observe { [weak self] _ in self?.yieldToHelperIfRunning() }
        HelperMessage.toggleQuickAdd.observe { [weak self] payload in
            let point = payload.map(NSPointFromString)
            self?.toggle(anchor: point == .zero ? nil : point)
        }
        HelperMessage.hotKeyStatus.observe { [weak self] payload in
            guard let self, !self.ownsMenuBar else { return }
            self.hotKeyUnavailable = payload == "unavailable"
        }
        // Late enough for the change to have reached the defaults server.
        settingsObserver = AppSettings.shared.$reloadToken
            .dropFirst()
            .debounce(for: .seconds(0.3), scheduler: DispatchQueue.main)
            .sink { _ in HelperMessage.reloadSettings.post() }
        yieldToHelperIfRunning()
    }

    /// Helper: always own both, and follow the main app's Settings.
    func installInHelper() {
        HelperMessage.reloadSettings.observe { [weak self] _ in
            AppSettings.shared.reloadFromDefaults()
            // Also when nothing changed: the main app may just have let go
            // of the key, or finished recording.
            self?.register(AppSettings.shared.quickAddShortcut)
        }
        HelperMessage.suspendHotKey.observe { [weak self] _ in self?.hotKey = nil }
        takeMenuBar()
        HelperMessage.started.post()
    }

    private func yieldToHelperIfRunning() {
        guard let helper = AppRole.running(AppRole.helperID) else { return takeMenuBar() }
        ownsMenuBar = false
        shortcutObserver = nil
        hotKey = nil
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
        // Switched off in Settings, killed or crashed: take the icon back.
        // Not KVO on `isTerminated`: nothing else retains that
        // NSRunningApplication, and freeing it while observed crashes.
        helperExitObserver?.cancel()
        let observer = DispatchSource.makeProcessSource(
            identifier: helper.processIdentifier, eventMask: .exit, queue: .main)
        observer.setEventHandler { [weak self] in self?.takeMenuBar() }
        observer.resume()
        helperExitObserver = observer
        HelperMessage.reloadSettings.post()
    }

    private func takeMenuBar() {
        guard !ownsMenuBar else { return }
        ownsMenuBar = true
        helperExitObserver?.cancel()
        helperExitObserver = nil
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "checklist", accessibilityDescription: "Listo")
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item

        // `$quickAddShortcut` emits the current value at once, then each change.
        shortcutObserver = AppSettings.shared.$quickAddShortcut
            .removeDuplicates()
            .sink { [weak self] in self?.register($0) }
    }

    private func register(_ shortcut: HotKeyShortcut) {
        guard ownsMenuBar else { return }
        hotKey = nil // unregister the old one before claiming the new one
        hotKey = GlobalHotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers) { [weak self] in
            self?.trigger()
        }
        hotKeyUnavailable = hotKey == nil
        statusItem?.button?.toolTip = "\(L("quickAdd.tooltip", "Agregar tarea")) (\(shortcut.displayString))"
        if AppRole.isHelper {
            HelperMessage.hotKeyStatus.post(hotKey == nil ? "unavailable" : "ok")
        }
    }

    /// While Settings records a new shortcut, so pressing the current one
    /// reaches the recorder instead of opening the panel.
    func suspendHotKey() {
        hotKey = nil
        HelperMessage.suspendHotKey.post()
    }

    func resumeHotKey() {
        register(AppSettings.shared.quickAddShortcut)
        HelperMessage.reloadSettings.post()
    }

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showMenu()
        } else {
            trigger()
        }
    }

    private func showMenu() {
        guard let button = statusItem?.button else { return }
        let menu = NSMenu()
        let open = menu.addItem(withTitle: L("menuBar.open", "Abrir Listo"), action: #selector(openFromMenu), keyEquivalent: "")
        let add = menu.addItem(
            withTitle: "\(L("quickAdd.tooltip", "Agregar tarea")) (\(AppSettings.shared.quickAddShortcut.displayString))",
            action: #selector(addFromMenu), keyEquivalent: "")
        open.target = self
        add.target = self
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY + 4), in: button)
    }

    @objc private func openFromMenu() { onOpenApp() }
    @objc private func addFromMenu() { trigger() }

    /// The icon or the shortcut. In the helper, a running Listo shows the panel itself:
    /// it has the list open, and two processes must not both write the file.
    private func trigger() {
        if AppRole.isHelper, AppRole.running(AppRole.mainID) != nil {
            close()
            HelperMessage.toggleQuickAdd.post(NSStringFromPoint(statusAnchor ?? .zero))
        } else {
            toggle(anchor: statusAnchor)
        }
    }

    /// Bumped on every show/close so a fade-out that finishes after the
    /// panel was reopened doesn't order it out.
    private var transitionGeneration = 0
    private var isClosing = false

    /// How far the panel drops from the menu bar as it fades in.
    private static let slideDistance: CGFloat = 10

    /// The key (or icon) again closes the panel; during its fade-out it
    /// reopens it instead.
    private func toggle(anchor: NSPoint?) {
        if let panel, panel.isVisible, !isClosing { close() } else { show(anchor: anchor) }
    }

    private func show(anchor: NSPoint?) {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        transitionGeneration += 1
        isClosing = false
        // A fresh root view each time: empty field, focus claimed in
        // `onAppear`, target document looked up anew.
        let host = NSHostingView(rootView: QuickAddView(
            target: AppRole.isHelper ? MenuBarHelper.loadList() : Self.targetController(),
            onDone: { [weak self] in self?.close() },
            onOpenApp: { [weak self] in
                self?.close()
                self?.onOpenApp()
            }
        ))
        // The panel isn't one of the SwiftUI scenes `preferredColorScheme`
        // reaches, so it takes Settings ▸ Theme directly (nil = follow macOS).
        panel.appearance = AppSettings.shared.theme.nsAppearance
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        position(panel, anchor: anchor)
        guard !Motion.reduceMotion else {
            panel.alphaValue = 1
            panel.makeKeyAndOrderFront(nil)
            return
        }
        // Drops in from just under the menu bar, like a menu opening.
        let resting = panel.frame.origin
        panel.alphaValue = 0
        panel.setFrameOrigin(NSPoint(x: resting.x, y: resting.y + Self.slideDistance))
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrameOrigin(resting)
        }
    }

    func close() {
        guard let panel, panel.isVisible, !isClosing else { return }
        transitionGeneration += 1
        let generation = transitionGeneration
        isClosing = true
        let finish = { [weak self] in
            guard let self, self.transitionGeneration == generation else { return }
            self.isClosing = false
            panel.orderOut(nil)
            panel.contentView = nil
            panel.alphaValue = 1
        }
        guard !Motion.reduceMotion else { return finish() }
        let origin = panel.frame.origin
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            panel.animator().setFrameOrigin(NSPoint(x: origin.x, y: origin.y + Self.slideDistance / 2))
        }, completionHandler: { MainActor.assumeIsolated { finish() } })
    }

    private func makePanel() -> QuickAddPanel {
        let panel = QuickAddPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 80),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.delegate = self
        return panel
    }

    /// The bottom centre of the status item, in screen coordinates; `nil`
    /// when it isn't on screen (a crowded menu bar or a notch can hide it).
    private var statusAnchor: NSPoint? {
        guard let button = statusItem?.button, let window = button.window,
              window.frame.width > 0, window.screen != nil else { return nil }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        return NSPoint(x: frame.midX, y: frame.minY)
    }

    /// Under the status item (this process's or the helper's) when it's on
    /// screen, else top-centre of the main screen.
    private func position(_ panel: NSPanel, anchor: NSPoint?) {
        let size = panel.frame.size
        if let anchor, let screen = NSScreen.screens.first(where: { NSMouseInRect(anchor, $0.frame, false) }) {
            var x = anchor.x - size.width / 2
            x = min(max(x, screen.visibleFrame.minX + 8), screen.visibleFrame.maxX - size.width - 8)
            panel.setFrameOrigin(NSPoint(x: x, y: anchor.y - size.height - 6))
        } else if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 80))
        }
    }

    /// Clicking anywhere else dismisses it, like a popover.
    func windowDidResignKey(_ notification: Notification) { close() }

    /// The document whose window is frontmost in Listo's own window order
    /// (it doesn't need to be active), else any open one.
    static func targetController() -> DocumentController? {
        let live = DocumentController.live.allObjects
        for window in NSApp.orderedWindows {
            guard let url = (window.windowController?.document as? NSDocument)?.fileURL else { continue }
            if let match = live.first(where: { $0.fileURL?.standardizedFileURL == url.standardizedFileURL }) {
                return match
            }
        }
        return live.first
    }
}

private final class QuickAddPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) {
        MainActor.assumeIsolated { QuickAddController.shared.close() }
    }
}

private struct QuickAddView: View {
    let target: DocumentController?
    let onDone: () -> Void
    let onOpenApp: () -> Void
    @ObservedObject private var settings = AppSettings.shared
    @State private var text = ""
    @State private var added = false
    @State private var appeared = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                // Turns into a green check for a beat after Return, before
                // the panel closes, so the add reads as done.
                Image(systemName: added ? "checkmark.circle.fill" : "plus.circle.fill")
                    .foregroundStyle(added ? Color.green : problem == nil ? Color.accentColor : .secondary)
                    .font(settings.font(.title3))
                    .contentTransition(.symbolEffect(.replace))
                    .symbolEffect(.bounce, value: added)
                TextField(L("quickAdd.placeholder", "Nueva tarea"), text: $text)
                    .textFieldStyle(.plain)
                    .font(settings.font(.title3))
                    .focused($focused)
                    .focusEffectDisabled()
                    .onSubmit(add)
                    .disabled(problem != nil || added)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(settings.font(.caption))
                    .foregroundStyle(Color.orange)
                    .lineLimit(1)
            } else if let target, let section = target.document.sections.first {
                QuickAddPreview(controller: target, section: section, documentName: documentName)
                    .overlay {
                        Button(action: onOpenApp) { Color.clear.contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                            .pointingHandCursor()
                            .help(L("menuBar.open", "Abrir Listo"))
                            .accessibilityLabel(L("menuBar.open", "Abrir Listo"))
                    }
            }
            Button(action: onOpenApp) {
                Label(L("menuBar.open", "Abrir Listo"), systemImage: "arrow.up.forward.app")
                    .font(settings.font(.caption))
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(12)
        .scaleEffect(appeared ? 1 : 0.97, anchor: .top)
        .frame(width: 380)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.12)))
        .onExitCommand(perform: onDone)
        .onAppear {
            withAnimation(Motion.panelSpring) { appeared = true }
            DispatchQueue.main.async { focused = true }
        }
    }

    /// Why the panel can't be used right now, if it can't.
    private var problem: String? {
        guard let target else { return L("quickAdd.noDocument", "No hay ninguna lista abierta") }
        if target.mode != .app { return L("quickAdd.freeMode", "Salí del Modo Libre para agregar tareas") }
        if target.document.sections.isEmpty { return L("quickAdd.noSections", "La lista no tiene columnas") }
        return nil
    }

    private var documentName: String {
        target?.fileURL?.deletingPathExtension().lastPathComponent ?? L("quickAdd.untitled", "Sin título")
    }

    private func add() {
        let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard problem == nil, !title.isEmpty, let target else { return }
        if AppRole.isHelper {
            guard MenuBarHelper.add(title, to: target) else { return NSSound.beep() }
        } else {
            guard let section = target.document.sections.first else { return }
            target.addTask(text: title, toSectionID: section.id)
        }
        guard !Motion.reduceMotion else { return onDone() }
        withAnimation(Motion.quick) { added = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: onDone)
    }
}

/// The first few tasks of the target column, in the order the board shows
/// them (priority first), drawn with the board's own pieces (checkbox,
/// priority, due/tag badges, count badge, first-column tint) so it reads as
/// a slice of the column. Nothing in it is clickable on its own: the whole
/// preview is a button that opens Listo.
private struct QuickAddPreview: View {
    static let limit = 3
    @ObservedObject var controller: DocumentController
    @ObservedObject private var settings = AppSettings.shared
    let section: ListoSection
    let documentName: String
    @State private var appeared = Motion.reduceMotion

    var body: some View {
        let tasks = section.displayTasks
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(section.title)
                    .font(settings.font(.headline, weight: .semibold))
                    .lineLimit(1)
                SectionCountBadge(count: section.taskCount)
                Spacer(minLength: 8)
                Text(documentName)
                    .font(settings.font(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if tasks.isEmpty {
                Text(L("quickAdd.emptyColumn", "Todavía no hay tareas"))
                    .font(settings.font(.body))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(tasks.prefix(Self.limit).enumerated()), id: \.element.id) { index, task in
                        row(task)
                            .opacity(appeared ? 1 : 0)
                            .offset(y: appeared ? 0 : -6)
                            .animation(Motion.panelSpring?.delay(0.05 + Double(index) * 0.04), value: appeared)
                    }
                }
                if tasks.count > Self.limit {
                    Text(String(format: L("quickAdd.more", "y %d más"), tasks.count - Self.limit))
                        .font(settings.font(.caption))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 8)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(columnTint))
        .allowsHitTesting(false)
        .onAppear { appeared = true }
    }

    private func row(_ task: ListoTask) -> some View {
        let done = task.state == .done
        return HStack(spacing: 6) {
            TaskCheckboxIcon(isDone: done)
                .font(settings.font(.body))
            Text(task.displayTitle.isEmpty ? task.text : task.displayTitle)
                .font(settings.font(.body))
                .strikethrough(done)
                .foregroundStyle(done ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
            PriorityBadge(priority: task.priority, dimmed: done)
            TaskMetaBadges(controller: controller, task: task)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
    }

    /// The board's first-column colour when that setting is on, else a
    /// neutral fill that works on both themes.
    private var columnTint: Color {
        settings.firstSectionBackgroundEnabled
            ? settings.firstSectionBackgroundColor.opacity(0.18)
            : Color.primary.opacity(0.04)
    }
}
