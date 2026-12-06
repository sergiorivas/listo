import SwiftUI
import AppKit
import ListoEngine

struct KanbanView: View {
    @ObservedObject var controller: DocumentController
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var layout = KanbanLayoutStore.shared
    @Namespace private var selectionNamespace
    /// The column being dragged by its header, and how far. A `GestureState`
    /// so a cancelled drag can't leave a column stuck mid-air.
    @GestureState(resetTransaction: Transaction(animation: Motion.snappy))
    private var columnDrag: ColumnDrag? = nil
    private static let boardSpace = "kanbanBoard"

    static let columnSpacing: CGFloat = 16
    static let horizontalPadding: CGFloat = 16

    /// The width that fits every column with no scrolling — used by
    /// `ContentView` to size the window so it opens exactly as wide as it
    /// needs to be, no wider. Reflects each column's actual (possibly
    /// user-resized or collapsed) width rather than a single fixed
    /// constant, since columns are no longer all the same size.
    static func idealContentWidth(controller: DocumentController) -> CGFloat {
        let sections = controller.document.sections
        guard !sections.isEmpty else {
            return KanbanLayoutStore.defaultColumnWidth + horizontalPadding * 2
        }
        let widths = sections.map { section in
            KanbanLayoutStore.shared.isCollapsed(documentKey: controller.documentKey, sectionTitle: section.title)
                ? KanbanLayoutStore.collapsedColumnWidth
                : KanbanLayoutStore.shared.width(documentKey: controller.documentKey, sectionTitle: section.title)
        }
        return widths.reduce(0, +) + CGFloat(widths.count) * columnSpacing + addColumnWidth + horizontalPadding * 2
    }

    /// The "+" tile after the last column.
    static let addColumnWidth: CGFloat = 36

    var body: some View {
        if controller.document.sections.isEmpty {
            EmptyBoardView { controller.addSection() }
                .background(Color(nsColor: .windowBackgroundColor))
        } else {
            board
                .selectionGlide(in: selectionNamespace)
        }
    }

    private var board: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: Self.columnSpacing) {
                    ForEach(controller.document.sections, id: \.id) { section in
                        let isDragged = columnDrag?.sectionID == section.id
                        let shift = columnShift(for: section)
                        KanbanColumn(
                            controller: controller,
                            section: section,
                            collapsedHeight: max(geometry.size.height - Self.horizontalPadding * 2, 0),
                            reorderGesture: reorderGesture(for: section)
                        )
                            .shadow(color: .black.opacity(isDragged ? 0.3 : 0), radius: 10, y: 4)
                            .offset(x: shift)
                            // The columns making room glide; the dragged one
                            // tracks the mouse.
                            .animation(isDragged ? nil : Motion.snappy, value: shift)
                            .zIndex(isDragged ? 1 : 0)
                            .id(section.id)
                            .transition(Motion.sectionTransition)
                    }
                    addColumnButton
                }
                .padding(Self.horizontalPadding)
                // Drags are measured against the board, not the column,
                // which moves under the pointer.
                .coordinateSpace(name: Self.boardSpace)
                // When the window is wider than the columns need (e.g.
                // maximized), center them instead of leaving all the slack
                // on the right; once content is wider than the visible
                // area this has no effect and normal scrolling takes over.
                .frame(minWidth: geometry.size.width, alignment: .center)
            }
            // Each column scrolls itself vertically to the selected card;
            // this scrolls the board sideways to that card's column (⌘N on
            // the first column while scrolled right, ⌘←/⌘→ or Move to… into
            // a column out of sight).
            .scrollsToSelection(of: controller, using: proxy) { id in
                column(containing: id)?.id
            }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: controller.selectedTaskID) { _, id in
            expandColumnIfCollapsed(containing: id)
        }
    }

    private var columnWidths: [CGFloat] {
        controller.document.sections.map { section in
            layout.isCollapsed(documentKey: controller.documentKey, sectionTitle: section.title)
                ? KanbanLayoutStore.collapsedColumnWidth
                : layout.width(documentKey: controller.documentKey, sectionTitle: section.title)
        }
    }

    private func dropIndex(sectionID: UUID, translation: CGFloat) -> (from: Int, to: Int)? {
        guard let from = controller.document.sections.firstIndex(where: { $0.id == sectionID }) else { return nil }
        return (from, ColumnReorder.targetIndex(
            from: from, widths: columnWidths, spacing: Self.columnSpacing, translation: translation))
    }

    /// How far `section` is drawn from its resting place during a column drag.
    private func columnShift(for section: ListoSection) -> CGFloat {
        guard let drag = columnDrag else { return 0 }
        if drag.sectionID == section.id { return drag.translation }
        guard let index = controller.document.sections.firstIndex(where: { $0.id == section.id }),
              let (from, to) = dropIndex(sectionID: drag.sectionID, translation: drag.translation)
        else { return 0 }
        let step = columnWidths[from] + Self.columnSpacing
        if from < index, index <= to { return -step }
        if to <= index, index < from { return step }
        return 0
    }

    private func reorderGesture(for section: ListoSection) -> AnyGesture<DragGesture.Value> {
        AnyGesture(
            DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.boardSpace))
                .updating($columnDrag) { value, state, _ in
                    state = ColumnDrag(sectionID: section.id, translation: value.translation.width)
                }
                .onEnded { value in
                    guard let (from, to) = dropIndex(sectionID: section.id, translation: value.translation.width),
                          from != to else { return }
                    controller.moveSection(sectionID: section.id, toIndex: to)
                }
        )
    }

    /// The top-level section (column) whose card — or subgroup card, or a
    /// card's subtask — is `taskID`.
    private func column(containing taskID: UUID) -> ListoSection? {
        controller.document.sections.first { section in
            section.allTasksRecursive.contains { $0.id == taskID }
        }
    }

    /// A selection that lands in a collapsed column (an undo, ⌘N) would be
    /// invisible, so that column opens. ↑/↓ already skip collapsed columns,
    /// so this never fights navigation. Moves are the exception: they drop
    /// the selection instead (`DocumentController.isInCollapsedColumn`), so the column
    /// the task was moved into stays collapsed.
    private func expandColumnIfCollapsed(containing taskID: UUID?) {
        guard let taskID, let section = column(containing: taskID),
              layout.isCollapsed(documentKey: controller.documentKey, sectionTitle: section.title) else { return }
        withAnimation(Motion.snappy) {
            layout.setCollapsed(false, documentKey: controller.documentKey, sectionTitle: section.title)
        }
    }
}

extension KanbanView {
    private var addColumnButton: some View {
        Button {
            controller.addSection()
        } label: {
            Image(systemName: "plus")
                .foregroundStyle(.secondary)
                .frame(width: Self.addColumnWidth, height: Self.addColumnWidth)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L("section.add", "Agregar columna"))
        .accessibilityLabel(L("section.add", "Agregar columna"))
    }
}

private struct ColumnDrag: Equatable {
    let sectionID: UUID
    let translation: CGFloat
}

/// Where a dragged column would land.
enum ColumnReorder {
    /// The index the column ends up at: it passes a neighbour once its
    /// leading edge (in the drag's direction) crosses that neighbour's middle.
    static func targetIndex(from: Int, widths: [CGFloat], spacing: CGFloat, translation: CGFloat) -> Int {
        var target = from
        var distance: CGFloat = 0 // from the dragged edge to the near edge of the next neighbour
        if translation > 0 {
            for index in widths.indices where index > from {
                distance += spacing
                guard translation > distance + widths[index] / 2 else { break }
                target = index
                distance += widths[index]
            }
        } else {
            for index in widths.indices.reversed() where index < from {
                distance += spacing
                guard -translation > distance + widths[index] / 2 else { break }
                target = index
                distance += widths[index]
            }
        }
        return target
    }
}

private struct KanbanColumn: View {
    @ObservedObject var controller: DocumentController
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var layout = KanbanLayoutStore.shared
    let section: ListoSection
    /// Height of a collapsed column: the full height of the board, so every
    /// collapsed column is the same fixed strip whatever its title or count.
    let collapsedHeight: CGFloat
    /// Dragging the header (or the collapsed strip) reorders the columns.
    let reorderGesture: AnyGesture<DragGesture.Value>
    @State private var isHeaderHovering = false
    /// Width while a drag on the resize handle is in progress — laid over
    /// the persisted width so the column tracks the mouse smoothly; only
    /// written back to `KanbanLayoutStore` (and to disk) once the drag ends.
    @State private var dragWidth: CGFloat?
    /// The column's own width when the current drag started — the base the
    /// live drag translation is added to, since `DragGesture.translation`
    /// is always relative to the drag's start, not the previous frame.
    @State private var dragBaseWidth: CGFloat?
    /// A task card is being dragged over this column (`dropDestination`).
    @State private var isDropTargeted = false
    @State private var isChevronHovering = false

    private var documentKey: String { controller.documentKey }
    private var isCollapsed: Bool {
        layout.isCollapsed(documentKey: documentKey, sectionTitle: section.title)
    }
    private var storedWidth: CGFloat {
        layout.width(documentKey: documentKey, sectionTitle: section.title)
    }
    private var currentWidth: CGFloat {
        isCollapsed ? KanbanLayoutStore.collapsedColumnWidth : (dragWidth ?? storedWidth)
    }
    /// Position-based, not title-based: the first/last column in document
    /// order, regardless of what they're named — conventionally Today/Focus
    /// and Done respectively, but nothing here checks the actual title (see
    /// `AppSettings.firstSectionBackgroundColor`/`lastSectionBackgroundColor`).
    /// With exactly one section, first wins rather than layering both tints.
    private var columnBackground: Color {
        let sections = controller.document.sections
        if settings.firstSectionBackgroundEnabled, sections.first?.id == section.id {
            return settings.firstSectionBackgroundColor.opacity(0.18)
        }
        if settings.lastSectionBackgroundEnabled, sections.count > 1, sections.last?.id == section.id {
            return settings.lastSectionBackgroundColor.opacity(0.18)
        }
        return Color.gray.opacity(0.12)
    }

    var body: some View {
        Group {
            if isCollapsed {
                collapsedStrip
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    header
                    taskList
                        .transition(.opacity)
                }
            }
        }
        .padding(10)
        .frame(width: currentWidth, height: isCollapsed ? collapsedHeight : nil, alignment: .top)
        .background(columnBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onTapGesture {
            // A collapsed column is a small target: any click on the strip
            // expands it, not just the chevron.
            if isCollapsed { toggleCollapsed() }
        }
        .overlay(alignment: .trailing) {
            if !isCollapsed {
                resizeHandle
            }
        }
        .dropTargetHighlight(isDropTargeted)
        .dropDestination(for: String.self) { items, _ in
            guard let idString = items.first, let uuid = UUID(uuidString: idString) else { return false }
            controller.move(taskID: uuid, toSectionID: section.id)
            return true
        } isTargeted: { isDropTargeted = $0 }
    }

    private var header: some View {
        HStack(spacing: 4) {
            collapseButton

            SectionTitleField(
                controller: controller,
                section: section,
                font: settings.font(.headline, design: .monospaced, weight: .semibold)
            )

            SectionCountBadge(count: controller.filter.count(in: section))

            Spacer(minLength: 0)

            // The whole header drags except the title, which is a text
            // field and takes the mouse for itself; the grip shows it can.
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .frame(width: 20, height: 24)
                .contentShape(Rectangle())
                .opacity(isHeaderHovering ? 1 : 0)
                .animation(Motion.quick, value: isHeaderHovering)
                .help(L("column.drag", "Arrastrá para mover la columna"))
                .accessibilityHidden(true)

            SectionHeaderActions(
                isVisible: isHeaderHovering,
                onAdd: { controller.addTaskAndEdit(toSectionID: section.id) },
                onDelete: { controller.deleteSection(sectionID: section.id) }
            )
        }
        .contentShape(Rectangle())
        .onHover { isHeaderHovering = $0 }
        .gesture(reorderGesture)
    }

    /// The collapsed column: a fixed-width, full-board-height strip with the
    /// chevron and count on top and the title running down the side (like
    /// Trello/Jira). The old collapsed state squeezed the horizontal header
    /// into 44pt, so the title truncated and the badge wrapped, and the
    /// column's height depended on both. Here nothing can wrap: the title is
    /// rotated inside a frame of the remaining height and truncates at the end.
    private var collapsedStrip: some View {
        VStack(spacing: 8) {
            collapseButton
            SectionCountBadge(count: controller.filter.count(in: section))
                .fixedSize()
            GeometryReader { geo in
                let lineHeight = geo.size.width
                Text(section.title)
                    .font(settings.font(.headline, design: .monospaced, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: geo.size.height, height: lineHeight, alignment: .leading)
                    .rotationEffect(.degrees(90), anchor: .topLeading)
                    .offset(x: lineHeight)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .gesture(reorderGesture)
        // The whole strip expands on click (see `body`), so it all shows the hand.
        .pointingHandCursor()
    }

    private func toggleCollapsed() {
        withAnimation(Motion.snappy) {
            layout.setCollapsed(!isCollapsed, documentKey: documentKey, sectionTitle: section.title)
        }
    }

    private var collapseButton: some View {
        Button {
            toggleCollapsed()
        } label: {
            Image(systemName: "chevron.down")
                .rotationEffect(.degrees(isCollapsed ? -90 : 0))
                .foregroundStyle(isChevronHovering ? .primary : .secondary)
                .frame(width: 20, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.primary.opacity(isChevronHovering ? 0.1 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .onHover { isChevronHovering = $0 }
        .pointingHandCursor()
        .help(isCollapsed ? L("column.expand", "Expandir columna") : L("column.collapse", "Colapsar columna"))
        .accessibilityLabel(isCollapsed ? L("column.expand", "Expandir columna") : L("column.collapse", "Colapsar columna"))
    }

    private var taskList: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                if section.tasks.isEmpty, section.subsections.isEmpty, !controller.filter.isActive {
                    Text(L("column.empty", "Sin tareas. Suelta una aquí o pulsa +"))
                        .font(settings.font(.caption))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .transition(.opacity)
                }
                ForEach(controller.filter.visible(section.displayTasks), id: \.id) { task in
                    TaskChip(controller: controller, task: task)
                        .taskFlight(controller, taskID: task.id)
                        .id(task.id)
                        .transition(Motion.rowTransition)
                }
                ForEach(section.subsections, id: \.id) { sub in
                    KanbanSubgroup(controller: controller, section: sub)
                        .transition(Motion.sectionTransition)
                }
            }
        }
        .scrollsToSelection(of: controller, using: proxy)
        }
    }

    /// A thin draggable strip on the column's trailing edge; dragging it
    /// resizes just this column (persisted per-document in
    /// `KanbanLayoutStore`, keyed by section title).
    private var resizeHandle: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 8)
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .local)
                    .onChanged { value in
                        if dragBaseWidth == nil { dragBaseWidth = storedWidth }
                        let proposed = (dragBaseWidth ?? storedWidth) + value.translation.width
                        dragWidth = min(max(proposed, KanbanLayoutStore.minColumnWidth), KanbanLayoutStore.maxColumnWidth)
                    }
                    .onEnded { _ in
                        if let dragWidth {
                            layout.setWidth(dragWidth, documentKey: documentKey, sectionTitle: section.title)
                        }
                        dragWidth = nil
                        dragBaseWidth = nil
                    }
            )
    }
}

private struct KanbanSubgroup: View {
    @ObservedObject var controller: DocumentController
    @ObservedObject private var settings = AppSettings.shared
    let section: ListoSection
    @State private var isDropTargeted = false
    @State private var isHeaderHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                SectionTitleField(
                    controller: controller,
                    section: section,
                    font: settings.font(.caption, weight: .bold),
                    color: .secondary
                )

                SectionCountBadge(count: controller.filter.count(in: section))

                Spacer(minLength: 0)

                SectionHeaderActions(
                    isVisible: isHeaderHovering,
                    onAdd: { controller.addTaskAndEdit(toSectionID: section.id) },
                    onDelete: { controller.deleteSection(sectionID: section.id) }
                )
            }
            .contentShape(Rectangle())
            .onHover { isHeaderHovering = $0 }
            ForEach(controller.filter.visible(section.displayTasks), id: \.id) { task in
                TaskChip(controller: controller, task: task)
                    .taskFlight(controller, taskID: task.id)
                    .id(task.id)
                    .transition(Motion.rowTransition)
            }
            ForEach(section.subsections, id: \.id) { sub in
                KanbanSubgroup(controller: controller, section: sub)
                    .transition(Motion.sectionTransition)
            }
        }
        .dropTargetHighlight(isDropTargeted, cornerRadius: 6)
        .dropDestination(for: String.self) { items, _ in
            guard let idString = items.first, let uuid = UUID(uuidString: idString) else { return false }
            controller.move(taskID: uuid, toSectionID: section.id)
            return true
        } isTargeted: { isDropTargeted = $0 }
    }
}

/// A Kanban card for one top-level task. Owns the single popover used for
/// editing this task's note — only a top-level task can have one (Listo's
/// tree is deliberately just task + subtask, and subtasks don't carry
/// notes), so `TaskRow` never attaches its own popover; it just bubbles a
/// `NoteEditTarget` up through `onEditNote` for its own row.
private struct TaskChip: View {
    @ObservedObject var controller: DocumentController
    let task: ListoTask
    @State private var noteEdit: NoteEditTarget?
    @State private var isHovering = false

    var body: some View {
        TaskRow(controller: controller, task: task, depth: 0, allowMove: true) { target in
            noteEdit = target
        }
        .padding(8)
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        // Hairline + soft shadow so a card still separates from its column
        // in dark mode, where white-on-gray alone barely does.
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(isHovering ? 0.18 : 0.1), lineWidth: 0.5))
        // Hovering lifts the card a little (deeper shadow, brighter edge).
        .shadow(color: .black.opacity(isHovering ? 0.22 : 0.12), radius: isHovering ? 5 : 1.5, y: isHovering ? 3 : 1)
        .onHover { isHovering = $0 }
        .animation(Motion.quick, value: isHovering)
        .popover(item: $noteEdit) { target in
            NoteEditorPopover(target: target) { newText in
                controller.setNote(taskID: target.id, note: newText.isEmpty ? nil : newText)
                noteEdit = nil
            }
        }
    }
}

/// One task or subtask row. `depth` 0 is the top-level task, which can
/// carry a note and be indented into a subtask; `depth` 1 is a subtask,
/// which cannot — both rules are enforced here (disabling the action/
/// hiding the note UI) and in `ListoEditor` (`maxSubtaskDepth`, `setNote`).
private struct TaskRow: View {
    @ObservedObject var controller: DocumentController
    @ObservedObject private var settings = AppSettings.shared
    let task: ListoTask
    let depth: Int
    /// Only a genuine top-level task can move to a different section.
    let allowMove: Bool
    let onEditNote: (NoteEditTarget) -> Void
    @State private var isHovering = false
    @FocusState private var isRowFocused: Bool

    private var isSelected: Bool { controller.isSelected(task.id) }
    /// Whether the title is currently a live `TextField`. Click only
    /// selects the row (see `ownRow`'s doc comment below); this is what
    /// keeps a plain click from also dropping you into rename mode, which
    /// is what made right-click and Tab/⇧Tab-on-select unreliable before.
    ///
    /// Backed by the controller, not row-local `@State` — see
    /// `DocumentController.editingTaskID`'s doc comment. Return/Tab/⇧Tab all
    /// give this task a new id, and the `ForEach`s above are keyed by id, so
    /// the row that replaces this one is a fresh view with fresh `@State`;
    /// only shared controller state survives that swap to keep the new row
    /// in edit mode too.
    private var isEditing: Bool { controller.editingTaskID == task.id }
    /// Only a top-level task can carry a note — Listo's tree is
    /// deliberately just task + subtask (see `ListoEditor.setNote`).
    private var canHaveNote: Bool { depth == 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: depth == 0 ? 4 : 2) {
            ownRow

            if !task.subtasks.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(controller.filter.visibleSubtasks(of: task), id: \.id) { sub in
                        TaskRow(controller: controller, task: sub, depth: depth + 1, allowMove: false, onEditNote: onEditNote)
                            .id(sub.id)
                            .transition(Motion.rowTransition)
                    }
                }
                .padding(.leading, depth == 0 ? 18 : 14)
                .subtaskGuide()
            }
        }
    }

    /// Just this task's own line + inline note — selectable/focusable/
    /// draggable/context-menu independent of its rendered subtasks, à la
    /// Things: a single click only selects the row (⇥/⇧⇥ then re-indents
    /// it, Return starts renaming it); double-clicking the title (or
    /// Return while selected) is what starts renaming. Right-click acts on
    /// whichever row you click, opening the menu for it without needing it
    /// to already be selected.
    private var ownRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if depth > 0 {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }

                TaskCheckboxButton(isDone: task.state == .done) {
                    controller.selectedTaskID = task.id
                    isRowFocused = true
                    controller.toggle(taskID: task.id)
                }

                // Two settings-driven behaviors when a title is wider than
                // the column: clip it to one line (`.truncate`), or let it
                // wrap and grow the row's (and so the column's) height
                // (`.wrap`) — see `KanbanTitleOverflow`.
                TaskTitleField(
                    controller: controller,
                    task: task,
                    depth: depth,
                    lineLimit: settings.kanbanTitleOverflow == .truncate ? 1 : nil,
                    onBeginEditing: beginEditing
                )

                if depth == 0 { SubtaskProgressBadge(task: task) }
                PriorityBadge(priority: task.priority, dimmed: task.state == .done)
                TaskMetaBadges(controller: controller, task: task)

                Spacer(minLength: 0)

                if canHaveNote, task.note == nil {
                    AddNoteButton(isVisible: isHovering || isSelected) {
                        controller.selectedTaskID = task.id
                        isRowFocused = true
                        onEditNote(NoteEditTarget(id: task.id, initialText: ""))
                    }
                }
            }

            // Note content shown directly, no click needed — editing still
            // happens via the (shared, owned by TaskChip) popover, opened
            // by tapping the note itself. Top-level tasks only; subtasks
            // don't carry notes.
            if canHaveNote, let note = task.note, !note.isEmpty {
                TaskNoteText(note: note) {
                    controller.selectedTaskID = task.id
                    onEditNote(NoteEditTarget(id: task.id, initialText: note))
                }
            }
        }
        .padding(4)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .rowHighlight(
            isSelected: isSelected,
            isCursor: controller.selectedTaskID == task.id,
            isFlashing: controller.flashTaskID == task.id
        )
        .focusable()
        .focusEffectDisabled()
        .focused($isRowFocused)
        // `.simultaneousGesture` so selecting never steals the click from
        // the checkbox/note buttons; guarded against `isEditing` so a click
        // meant to place the cursor in an already-open text field doesn't
        // fight with it.
        .simultaneousGesture(TapGesture().onEnded {
            guard !isEditing else { return }
            controller.selectedTaskID = task.id
            isRowFocused = true
        })
        .onKeyPress { press in
            // Handles Return when the row is merely selected (not
            // text-editing) — the text field has its own handler for while
            // it's actively focused. Tab/Shift+Tab used to be handled here
            // too, but a `@FocusState` flip from inside a tap gesture (how
            // a row becomes "selected") doesn't reliably acquire real
            // AppKit focus, so this never reliably fired for those; the
            // Task menu (ListoApp.swift's `TaskCommands`, via
            // `@FocusedValue`) is the real, verified mechanism now.
            guard isRowFocused, !isEditing else { return .ignored }
            switch press.key {
            case .return:
                beginEditing()
                return .handled
            case .delete, .deleteForward:
                // A blank task/subtask (nothing typed yet) goes away on
                // Delete, same as while editing it.
                guard press.phase == .down, task.text.isEmpty else { return .ignored }
                return controller.deleteEmpty(taskID: task.id, keepEditing: false) ? .handled : .ignored
            default:
                return .ignored
            }
        }
        .taskDragAndDrop(controller: controller, task: task, showsSubtasks: !controller.filter.visibleSubtasks(of: task).isEmpty)
        .contextMenu {
            TaskContextMenuContent(controller: controller, task: task, depth: depth, allowMove: allowMove, onEditNote: onEditNote)
        }
    }

    private func beginEditing() {
        controller.selectedTaskID = task.id
        controller.editingTaskID = task.id
    }
}

/// Shows the pointing-hand cursor while hovering, for click targets that
/// don't look like buttons (the column chevron, the collapsed strip).
/// `.pointerStyle(.link)` would do this but needs macOS 15; this pushes and
/// pops `NSCursor` instead, and pops on disappear too, since the chevron is
/// replaced by a different view when the column collapses/expands under the
/// mouse — otherwise the hand would stick.
private struct PointingHandCursor: ViewModifier {
    @State private var isPushed = false

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                if hovering, !isPushed {
                    NSCursor.pointingHand.push()
                    isPushed = true
                } else if !hovering, isPushed {
                    NSCursor.pop()
                    isPushed = false
                }
            }
            .onDisappear {
                if isPushed {
                    NSCursor.pop()
                    isPushed = false
                }
            }
    }
}

extension View {
    func pointingHandCursor() -> some View {
        modifier(PointingHandCursor())
    }
}
