import SwiftUI
import AppKit
import ListoEngine

/// Indent/outdent-selected-task and clear-selection, as real menu bar
/// commands rather than a view-level key handler.
///
/// A row's own `.onKeyPress` only fires while that exact row holds real
/// AppKit keyboard focus — and a `@FocusState` flip from inside a tap
/// gesture handler (how a row becomes "selected") doesn't reliably acquire
/// that focus on macOS, so a merely-selected (not text-editing) row's
/// Escape could silently do nothing. Menu key equivalents don't have that
/// requirement: they're resolved against the frontmost window regardless of
/// which specific subview has focus — the same mechanism already relied on
/// for the Font Size shortcuts below, just scoped here to whichever
/// document window is currently focused.
///
/// Indent/Outdent use ⌘]/⌘[, not Tab/⇧Tab, *here* — confirmed directly:
/// bare Tab/⇧Tab key equivalents on a custom `NSMenuItem` never fire at all
/// while merely selected (clicking the menu item itself works fine; the
/// key equivalent just never reaches it), because macOS reserves both for
/// moving keyboard focus between controls and claims them before
/// `performKeyEquivalent` ever sees them. That reservation doesn't apply
/// once a row *is* a live text field — Tab/⇧Tab there are the field's own
/// `onKeyPress` (`OutlineBoardView`/`KanbanView`), a completely different,
/// working path — so this only affects the selected-but-not-editing case.
///
/// `@FocusedObject`, not `@FocusedValue`: `DocumentController` is an
/// `ObservableObject`, and `@FocusedValue` only re-evaluates `body` when the
/// exposed *reference itself* is reassigned (e.g. a different window gains
/// focus) — it does not subscribe to that object's own `@Published`
/// changes. With `@FocusedValue` here, every `.disabled(...)` below got
/// permanently stuck at whatever `selectedTaskID`/`editingTaskID` happened
/// to be at the *first* time this menu was built (nil, nil — so
/// permanently disabled), never updating as the user clicked around,
/// regardless of the actual selection state (confirmed directly: clicking
/// a task's checkbox visibly toggled it — proving `selectedTaskID` really
/// was being set — while the menu stayed disabled). `@FocusedObject` is the
/// variant built for exactly this: it re-invokes `body` on the object's own
/// `objectWillChange`, matched here by `ContentView`'s
/// `.focusedSceneObject(controller)` (not `.focusedSceneValue`).
private struct TaskCommands: Commands {
    @FocusedObject private var controller: DocumentController?

    /// While a task's title is a live text field, that field's own
    /// `onKeyPress` owns Tab/⇧Tab/Return for it directly — and, it turns
    /// out, owning them does *not* stop these app-level shortcuts from also
    /// firing for the very same keystroke (observed directly: Tab while
    /// editing indented the task *and* left the original row in place, a
    /// silent double `indentTask` — one from the field, one from here).
    ///
    /// Scoped to "the row this menu command would act on (`selectedTaskID`)
    /// is the row currently in the text field" — not just "*some* task is
    /// being edited" — on purpose: `editingTaskID` clearing depends on
    /// `@FocusState` correctly noticing the field lost focus, which (same
    /// class of flakiness noted elsewhere in this file) doesn't always
    /// fire, e.g. when focus moves because the user clicked a *different*
    /// row rather than pressing Return/Escape. A global "is anything being
    /// edited" check would then wedge these commands off for every row,
    /// forever, the moment that happened once. Comparing against
    /// `selectedTaskID` self-heals: clicking a different row changes
    /// `selectedTaskID` immediately, which re-enables these regardless of
    /// whether the stale `editingTaskID` ever got cleared.
    private var isEditingSelectedTask: Bool {
        controller?.editingTaskID != nil && controller?.editingTaskID == controller?.selectedTaskID
    }

    /// ↑/↓. With nothing selected the command also runs while a text field
    /// has focus, which needs care: the toolbar search field takes focus as
    /// soon as the window opens, so at launch ↑/↓ would otherwise go into
    /// it and the board would never get them. From the search field they
    /// enter the board (as in Mail/Things) and the field lets go of focus,
    /// so Space and the other bare-key commands then reach the selection.
    /// Any other text field (a section title being renamed) keeps its own
    /// arrow.
    private func navigate(direction: Int, fieldCommand: Selector) {
        guard let controller else { return }
        let window = NSApp.keyWindow
        if controller.selectedTaskID == nil, let field = window?.firstResponder as? NSTextView {
            guard field.delegate is NSSearchField else {
                field.doCommand(by: fieldCommand)
                return
            }
            controller.selectAdjacent(direction: direction, keepEditing: false)
            if controller.selectedTaskID != nil { window?.makeFirstResponder(nil) }
            return
        }
        controller.selectAdjacent(direction: direction, keepEditing: false)
    }

    var body: some Commands {
        CommandMenu(L("menu.task", "Tarea")) {
            Button(L("task.new", "Nueva tarea")) {
                controller?.addTaskToFirstSectionAndEdit()
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(controller?.mode != .app || controller?.document.sections.isEmpty != false)

            Divider()

            Button(L("task.indent", "Indentar")) {
                if let controller, let id = controller.selectedTaskID {
                    controller.indent(taskID: id)
                }
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(controller?.selectedTaskID == nil || isEditingSelectedTask)

            Button(L("task.outdent", "Quitar indentación")) {
                if let controller, let id = controller.selectedTaskID {
                    controller.outdent(taskID: id)
                }
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(controller?.selectedTaskID == nil || isEditingSelectedTask)

            // Space checks/unchecks the selected task or subtask. A bare
            // key equivalent is matched before the first responder sees the
            // key, so if some other text field in the window (the filter
            // bar's search) has focus, hand it the space it was typing.
            Button(L("task.toggleDone", "Marcar/desmarcar como hecha")) {
                if let field = NSApp.keyWindow?.firstResponder as? NSTextView {
                    field.insertText(" ", replacementRange: field.selectedRange())
                } else if let controller, let id = controller.selectedTaskID {
                    controller.toggle(taskID: id)
                }
            }
            .keyboardShortcut(.space, modifiers: [])
            .disabled(controller?.mode != .app || controller?.selectedTaskID == nil || isEditingSelectedTask)

            Button(L("task.delete", "Eliminar")) {
                if let controller, let id = controller.selectedTaskID {
                    controller.delete(taskID: id)
                }
            }
            .keyboardShortcut(.delete, modifiers: [])
            .disabled(controller?.selectedTaskID == nil || isEditingSelectedTask)

            Button(L("task.moveUp", "Mover arriba")) {
                if let controller, let id = controller.selectedTaskID {
                    controller.reorder(taskID: id, direction: -1)
                }
            }
            .keyboardShortcut(.upArrow, modifiers: .command)
            .disabled(controller?.mode != .app || controller?.selectedTaskID == nil || isEditingSelectedTask)

            Button(L("task.moveDown", "Mover abajo")) {
                if let controller, let id = controller.selectedTaskID {
                    controller.reorder(taskID: id, direction: 1)
                }
            }
            .keyboardShortcut(.downArrow, modifiers: .command)
            .disabled(controller?.mode != .app || controller?.selectedTaskID == nil || isEditingSelectedTask)

            Button(L("task.split", "Dividir en tareas")) {
                if let controller, let id = controller.selectedTaskID {
                    controller.split(taskID: id)
                }
            }
            .keyboardShortcut("t", modifiers: .command)
            .disabled(controller?.mode != .app || controller?.selectedTaskID == nil || isEditingSelectedTask)

            Button(L("task.group", "Agrupar en una tarea")) {
                if let controller, let id = controller.selectedTaskID {
                    controller.group(taskID: id)
                }
            }
            .keyboardShortcut("g", modifiers: .command)
            .disabled(controller?.mode != .app || (controller?.multiSelectedIDs.count ?? 0) < 2 || isEditingSelectedTask)

            // ⌥⌘1/2/3 set a priority, ⌥⌘0 clears it — the selected task
            // or the whole multi-selection, like the context menu's
            // Priority submenu. Not ⌘0: that is the font size reset.
            Menu(L("task.priority", "Prioridad")) {
                ForEach([TaskPriority.high, .medium, .low, .none], id: \.self) { priority in
                    Button(PriorityShortcut.label(for: priority)) {
                        controller?.setPriorityOfSelection(priority)
                    }
                    .keyboardShortcut(PriorityShortcut.key(for: priority), modifiers: [.command, .option])
                }
            }
            .disabled(controller?.mode != .app || controller?.selectedTaskID == nil || isEditingSelectedTask)

            // Kanban only: columns are what "previous/next section" means
            // there. Also disabled while editing, where ⌘←/⌘→ are the text
            // field's own "jump to start/end of line".
            Button(L("task.moveToPreviousSection", "Mover a la sección anterior")) {
                if let controller, let id = controller.selectedTaskID {
                    controller.moveToAdjacentSection(taskID: id, direction: -1)
                }
            }
            .keyboardShortcut(.leftArrow, modifiers: .command)
            .disabled(controller?.mode != .app || controller?.viewStyle != .kanban
                      || controller?.selectedTaskID == nil || isEditingSelectedTask)

            Button(L("task.moveToNextSection", "Mover a la sección siguiente")) {
                if let controller, let id = controller.selectedTaskID {
                    controller.moveToAdjacentSection(taskID: id, direction: 1)
                }
            }
            .keyboardShortcut(.rightArrow, modifiers: .command)
            .disabled(controller?.mode != .app || controller?.viewStyle != .kanban
                      || controller?.selectedTaskID == nil || isEditingSelectedTask)

            Divider()

            Button(L("task.previous", "Tarea anterior")) {
                navigate(direction: -1, fieldCommand: #selector(NSResponder.moveUp(_:)))
            }
            .keyboardShortcut(.upArrow, modifiers: [])
            .disabled(controller?.mode != .app || isEditingSelectedTask)

            Button(L("task.next", "Tarea siguiente")) {
                navigate(direction: 1, fieldCommand: #selector(NSResponder.moveDown(_:)))
            }
            .keyboardShortcut(.downArrow, modifiers: [])
            .disabled(controller?.mode != .app || isEditingSelectedTask)

            Button(L("task.extendSelectionUp", "Ampliar selección hacia arriba")) {
                controller?.extendSelection(direction: -1)
            }
            .keyboardShortcut(.upArrow, modifiers: .shift)
            .disabled(controller?.mode != .app || controller?.selectedTaskID == nil || isEditingSelectedTask)

            Button(L("task.extendSelectionDown", "Ampliar selección hacia abajo")) {
                controller?.extendSelection(direction: 1)
            }
            .keyboardShortcut(.downArrow, modifiers: .shift)
            .disabled(controller?.mode != .app || controller?.selectedTaskID == nil || isEditingSelectedTask)

            Divider()

            Button(L("selection.clear", "Deseleccionar")) {
                controller?.selectedTaskID = nil
            }
            .keyboardShortcut(.cancelAction)
            .disabled(controller?.selectedTaskID == nil)
        }
    }
}

/// View menu: which view/mode (⌘1 Kanban, ⌘2 Outline, ⌘3 Free Mode — the
/// toolbar pickers had no key equivalents) and the font size. Its own
/// `Commands` so it can see the focused window's controller.
private struct ViewCommands: Commands {
    @FocusedObject private var controller: DocumentController?
    @ObservedObject private var settings = AppSettings.shared

    var body: some Commands {
        CommandMenu(L("menu.view", "Ver")) {
            Button {
                controller?.show(.kanban)
            } label: {
                Label(L("view.kanban", "Kanban"), systemImage: "rectangle.split.3x1")
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(controller == nil)

            Button {
                controller?.show(.outline)
            } label: {
                Label(L("view.outline", "Outline"), systemImage: "list.bullet.indent")
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(controller == nil)

            Button {
                controller?.mode = .freeEdit
            } label: {
                Label(L("view.freeMode", "Modo Libre"), systemImage: "doc.plaintext")
            }
            .keyboardShortcut("3", modifiers: .command)
            .disabled(controller == nil)

            Divider()

            Button {
                settings.increaseFontSize()
            } label: {
                Label(L("zoom.in", "Aumentar tamaño de fuente"), systemImage: "textformat.size.larger")
            }
            .keyboardShortcut("=", modifiers: .command)

            Button {
                settings.decreaseFontSize()
            } label: {
                Label(L("zoom.out", "Reducir tamaño de fuente"), systemImage: "textformat.size.smaller")
            }
            .keyboardShortcut("-", modifiers: .command)

            Button {
                settings.resetFontSize()
            } label: {
                Label(L("zoom.reset", "Restablecer tamaño de fuente"), systemImage: "textformat.size")
            }
            .keyboardShortcut("0", modifiers: .command)
        }
    }
}

/// Edit ▸ Undo / Redo (⌘Z / ⇧⌘Z), replacing the system items: those only see
/// the responder chain's `NSUndoManager`, and App Mode's changes (delete,
/// move, priority, check, ...) aren't registered with one — they live in
/// `ListoEditor`'s history.
///
/// Whoever is typing keeps their own undo: while a text field/editor is
/// first responder (a task title, the note popover) and in Free Mode, the
/// command is forwarded down the responder chain as the plain `undo:`/`redo:`
/// it would have been. Deliberately never `.disabled`: a disabled menu item
/// swallows its key equivalent, which would block that text undo whenever
/// the task history happened to be empty.
private struct UndoRedoCommands: Commands {
    @FocusedObject private var controller: DocumentController?

    private func perform(_ selector: Selector, redo: Bool = false, app: (DocumentController) -> Void) {
        // Only defer to a text view if it has something to undo/redo itself:
        // a leftover field editor with an empty history must not swallow ⌘Z
        // and leave the task history unreachable.
        let typing = (NSApp.keyWindow?.firstResponder as? NSText).map {
            redo ? ($0.undoManager?.canRedo ?? false) : ($0.undoManager?.canUndo ?? false)
        } ?? false
        if let controller, controller.mode == .app, !typing {
            app(controller)
        } else {
            NSApp.sendAction(selector, to: nil, from: nil)
        }
    }

    var body: some Commands {
        CommandGroup(replacing: .undoRedo) {
            Button(L("edit.undo", "Deshacer")) {
                perform(Selector(("undo:"))) { $0.undo() }
            }
            .keyboardShortcut("z", modifiers: .command)

            Button(L("edit.redo", "Rehacer")) {
                perform(Selector(("redo:")), redo: true) { $0.redo() }
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
        }
    }
}

/// Decides what the app shows when nothing is open.
///
/// - Launch: the most recently opened file that still exists is opened
///   straight away; with none, the start prompt asks for an existing file or
///   a new document.
/// - Closing the last document: the start prompt again, now also listing the
///   recent files.
///
/// `DocumentGroup` creates its own blank document at launch regardless of
/// `applicationShouldOpenUntitledFile`, so `applicationDidFinishLaunching`
/// swaps a blank, unedited one for the real choice.
/// Whether the first-launch welcome has been shown (or skipped as
/// unnecessary because the user already has lists).
enum WelcomeState {
    private static let key = "listo.welcome.hasSeen"
    static var hasSeen: Bool {
        get { UserDefaults.listo.bool(forKey: key) }
        set { UserDefaults.listo.set(newValue, forKey: key) }
    }
}

final class ListoAppDelegate: NSObject, NSApplicationDelegate {
    private var isTerminating = false
    /// True from launch until the launch routine has opened (or prompted),
    /// so closing the blank document it replaces doesn't trigger a second
    /// prompt.
    private var isLaunching = true
    private var isPrompting = false
    /// Opens in flight: the document isn't registered until the completion
    /// runs, so the "nothing is open" check must not fire meanwhile.
    private var pendingOpens = 0

    override init() {
        super.init()
        // `DocumentGroup` shows its own blank document before the launch
        // routine can replace it; keep that window invisible meanwhile.
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidUpdate(_:)),
            name: NSWindow.didUpdateNotification, object: nil)
    }

    @objc private func windowDidUpdate(_ notification: Notification) {
        guard isLaunching, let window = notification.object as? NSWindow,
              isBlankDocumentWindow(window) else { return }
        window.alphaValue = 0
    }

    private func isBlankDocumentWindow(_ window: NSWindow) -> Bool {
        guard let document = window.windowController?.document as? NSDocument else { return false }
        return document.fileURL == nil && !document.isDocumentEdited
    }

    private func showAllWindows() {
        NSApp.windows.forEach { $0.alphaValue = 1 }
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { DispatchQueue.main.async { [weak self] in self?.bringToFront() } }
        return false
    }

    /// The menu bar icon: Listo in front with a list focused, un-minimizing
    /// or asking for one if needed.
    func bringToFront() {
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        // A start prompt or open panel already up just comes forward.
        guard NSApp.modalWindow == nil else { return }
        let windows = NSApp.orderedWindows.filter { $0.windowController?.document != nil }
        if let window = windows.first(where: { $0.isVisible && !$0.isMiniaturized }) {
            window.makeKeyAndOrderFront(nil)
        } else if let window = NSDocumentController.shared.documents
            .flatMap(\.windowControllers).compactMap(\.window).first {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
        } else {
            ensureDocumentOpen()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowWillClose(_:)),
            name: NSWindow.willCloseNotification, object: nil)
        QuickAddController.shared.onOpenApp = { [weak self] in self?.bringToFront() }
        QuickAddController.shared.install()
        MenuBarLoginItem.shared.restoreIfNeeded()
        // A beat of delay so a file double-clicked in Finder (delivered just
        // after launch) wins over the "last file" logic.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.launchRoutine()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        isTerminating = true
    }

    private func launchRoutine() {
        let docs = NSDocumentController.shared.documents
        // Something real is already open (Finder double-click, restored
        // window): leave it. Never close a document the user typed into.
        guard docs.allSatisfy({ $0.fileURL == nil && !$0.isDocumentEdited }) else {
            isLaunching = false
            showAllWindows()
            return
        }
        docs.forEach { $0.close() }
        if let last = existingRecents().first {
            open(last)
            // The close above queued a "window closed" check; let it pass
            // while the guard is still up, then release it.
            DispatchQueue.main.async { [weak self] in self?.isLaunching = false }
        } else {
            isLaunching = false
            showAllWindows()
            if !WelcomeState.hasSeen {
                WelcomeState.hasSeen = true
                presentWelcome()
            } else {
                showStartPrompt(recents: [])
            }
        }
        // Someone who already has lists isn't new: don't show it after an
        // update either.
        if !existingRecents().isEmpty { WelcomeState.hasSeen = true }
    }

    /// Shows the welcome window, then carries on from the choice. Dismissing
    /// it with nothing open falls back to the start prompt, so the app is
    /// never left without a document. `isPrompting` is held while it's up:
    /// a "nothing open" check queued at launch would otherwise fire inside
    /// the modal session and stack the start prompt on top of it.
    func presentWelcome() {
        guard !isPrompting else { return }
        isPrompting = true
        let choice = WelcomeWindow.runModal()
        isPrompting = false
        switch choice {
        case .newDocument:
            NSDocumentController.shared.newDocument(nil)
        case .openFile:
            beginOpenPanel()
        case .dismissed:
            ensureDocumentOpen()
        }
    }

    @objc private func windowWillClose(_ notification: Notification) {
        // The welcome window decides what comes next itself (`presentWelcome`).
        if notification.object is WelcomeNSWindow { return }
        // Deferred a runloop turn: the closing document is still registered
        // with `NSDocumentController` while `willClose` fires.
        DispatchQueue.main.async { [weak self] in self?.ensureDocumentOpen() }
    }

    private func ensureDocumentOpen() {
        guard !isTerminating, !isLaunching, !isPrompting, pendingOpens == 0,
              NSDocumentController.shared.documents.isEmpty else { return }
        showStartPrompt(recents: existingRecents())
    }

    private func existingRecents() -> [URL] {
        RecentFilesStore.shared.recentURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func open(_ url: URL) {
        pendingOpens += 1
        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { [weak self] document, _, _ in
            self?.pendingOpens -= 1
            if document == nil, NSDocumentController.shared.documents.isEmpty {
                self?.showStartPrompt(recents: self?.existingRecents() ?? [])
            }
        }
    }

    /// A cancelled panel with nothing open goes back to the start prompt.
    private func beginOpenPanel() {
        NSDocumentController.shared.beginOpenPanel { [weak self] urls in
            guard let self else { return }
            guard let urls, !urls.isEmpty else {
                DispatchQueue.main.async { self.ensureDocumentOpen() }
                return
            }
            urls.forEach { self.open($0) }
        }
    }

    /// Existing file / recent file / new document, or quit. Looping on a
    /// cancelled open panel so the user is never left with an empty app.
    private func showStartPrompt(recents: [URL]) {
        guard !isPrompting else { return }
        isPrompting = true
        defer { isPrompting = false }

        let alert = NSAlert()
        alert.messageText = L("start.title", "Elegí una lista")
        alert.informativeText = recents.isEmpty
            ? L("start.message.noRecents", "Abrí un archivo de tareas existente o creá un documento nuevo.")
            : L("start.message.recents", "Abrí un archivo reciente, buscá uno existente o creá un documento nuevo.")

        var popup: NSPopUpButton?
        if !recents.isEmpty {
            let button = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 26), pullsDown: false)
            for url in recents {
                button.addItem(withTitle: url.lastPathComponent)
                button.lastItem?.toolTip = url.path
            }
            alert.accessoryView = button
            popup = button
            alert.addButton(withTitle: L("start.openRecent", "Abrir reciente"))
        }
        alert.addButton(withTitle: L("start.openFile", "Abrir archivo…"))
        alert.addButton(withTitle: L("start.new", "Nuevo documento"))
        alert.addButton(withTitle: L("start.quit", "Salir"))

        NSApp.activate(ignoringOtherApps: true)
        var response = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if popup == nil { response += 1 } // no "Abrir reciente" button
        switch response {
        case 0:
            if let index = popup?.indexOfSelectedItem, recents.indices.contains(index) {
                open(recents[index])
            }
        case 1:
            beginOpenPanel()
        case 2:
            NSDocumentController.shared.newDocument(nil)
        default:
            NSApp.terminate(nil)
        }
    }
}

/// One binary, two roles: the app, and (from the helper bundle inside it)
/// the menu bar helper, see `MenuBarHelper.swift`.
@main
enum Main {
    @MainActor static func main() {
        if AppRole.isHelper {
            MenuBarHelper.run()
        } else {
            ListoApp.main()
        }
    }
}

struct ListoApp: App {
    @NSApplicationDelegateAdaptor(ListoAppDelegate.self) private var appDelegate
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var recents = RecentFilesStore.shared

    var body: some Scene {
        DocumentGroup(newDocument: { ListoFileDocument() }) { file in
            ContentView(fileDocument: file.document, fileURL: file.fileURL)
                .environment(\.locale, settings.locale)
                .preferredColorScheme(settings.theme.colorScheme)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button {
                    NSDocumentController.shared.newDocument(nil)
                } label: {
                    Label(L("menu.newList", "Nueva lista"), systemImage: "doc.badge.plus")
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])

                Menu {
                    if recents.recentURLs.isEmpty {
                        Text(L("menu.recent.empty", "Sin archivos recientes"))
                    } else {
                        ForEach(recents.recentURLs, id: \.self) { url in
                            Button {
                                NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in }
                            } label: {
                                Label(url.lastPathComponent, systemImage: "doc.text")
                            }
                        }
                        Divider()
                        Button(L("menu.recent.clear", "Borrar recientes")) {
                            recents.clear()
                        }
                    }
                } label: {
                    Label(L("menu.recent", "Abrir reciente"), systemImage: "clock")
                }
            }
            ViewCommands()
            UndoRedoCommands()
            TaskCommands()
            // There's no Help Book, so the stock "Listo Help" item only said
            // help isn't available; the welcome pages take its place.
            CommandGroup(replacing: .help) {
                Button(L("menu.welcome", "Bienvenida a Listo")) {
                    appDelegate.presentWelcome()
                }
            }
        }

        Settings {
            SettingsView()
                .environment(\.locale, settings.locale)
                .preferredColorScheme(settings.theme.colorScheme)
        }
    }
}

/// Menu titles and keys for the ⌥⌘1/2/3/0 priority commands.
private enum PriorityShortcut {
    static func key(for priority: TaskPriority) -> KeyEquivalent {
        KeyEquivalent(Character(String(priority.rawValue)))
    }

    static func label(for priority: TaskPriority) -> String {
        switch priority {
        case .none: return L("priority.none", "Sin prioridad")
        case .low: return L("priority.low", "Baja") + " (!)"
        case .medium: return L("priority.medium", "Media") + " (!!)"
        case .high: return L("priority.high", "Alta") + " (!!!)"
        }
    }
}
