# Listo — decisions and history

Background on *why* the code looks the way it does: design decisions, bugs
fixed and their root causes, and rejected alternatives. See `README.md` for
the current structure, install/build/dev instructions, and known
limitations — this file is deliberately not needed to just use or build the
app.

## Two-level model: Task + Subtask

Listo's tree is deliberately just two levels: a **Task**, which may carry an
optional note, and its **Subtasks**, which may not — and which can't have
subtasks of their own. This is a simplification from an earlier version
that allowed arbitrarily nested subtasks (up to three levels) and notes at
any depth; in practice two flat levels cover the real use cases, and cut
out a category of UI/engine complexity (recursive indent math, notes
scattered at every depth) for no real benefit.

- `ListoEditor.maxSubtaskDepth = 1` — a top-level task can gain subtasks via
  ⇥/Tab, but a subtask can't be indented further; `indentTask` throws
  `maxDepthReached` if you try.
- `ListoEditor.setNote` throws `subtaskNoteNotSupported` if called on
  anything but a top-level task, and the note UI (the "add note" icon, the
  inline note preview, the context-menu entry) only ever appears on
  top-level rows in both Kanban and Outline.
- The engine's parser/model/serializer stay structurally generic (a task's
  `subtasks: [ListoTask]` is still a recursive array, and `note` is still a
  plain optional on any task) so a hand-edited Free Mode file with deeper
  nesting or a subtask note still parses and round-trips without losing
  content — the two-level rule is enforced at the App Mode action layer
  (`ListoEditor`) and in the UI, not by silently rewriting whatever is
  already on disk.

## Bugs fixed

- **Infinite loop / spinner on open or save**: `ListoApp` observes
  `RecentFilesStore` (for the Recent menu), and `ContentView.init` was
  calling `recordOpened` unconditionally — SwiftUI rebuilds `init` on every
  parent rerender, so as soon as a document had a real URL (on open, or on
  first save) this fed back on itself endlessly. `recordOpened` is now a
  no-op if the URL is already the most recent one, and the call moved to
  `.onAppear`/`.onChange` (tied to the view's stable identity, not to every
  rebuild).
- **Font size wasn't reflected**: nested views (`TaskChip`, `KanbanColumn`,
  `OutlineSection`, etc.) read `AppSettings.shared.font(...)` without
  declaring their own `@ObservedObject` over `AppSettings` — SwiftUI doesn't
  redraw a child view just because its parent re-rendered; it needs its own
  declared dependency. Every view using a relative font now observes
  `AppSettings.shared` directly.
- **Pasting a task in Free Mode got reverted**: the FSEvents watcher saw
  Cocoa's own autosave as an "external change" against a stale baseline and
  adopted an old version of the text on top of what had just been pasted.
  Instead of patching that race further, the watcher was removed entirely —
  see "Free Mode without a watcher" below.
- **Note indentation growing on every save**: `ListoTask.note` used to store
  the line *raw, exactly as it was in the file*, structural indentation
  included (e.g. `"  See the thread on GitHub"`). The edit popover was
  seeded with that value (the full `task.note`, indentation already baked
  in), and `ListoEditor.setNote` adds its own indentation on save — so
  reopening a note and saving it unchanged added one extra indent unit (2
  spaces) every time. `ListoParser.finalizeNote` now stores the note
  *dedented*: it strips exactly the one structural unit that marks it as
  "this task's note" (preserving any extra indentation the user put inside
  it, e.g. a nested list within the note), and `Serializer`/
  `ListoEditor.setNote` re-add it when writing. `task.note` is now clean
  logical content; the file still has the real indentation. Covered by
  tests that force several save cycles with no changes and verify the
  file's indentation doesn't grow.
- **Return-chained new tasks starting with the previous text**: type into a
  blank task, press Return, and the fresh blank sibling hashes to the same
  content-derived id the blank row had before it was renamed, so SwiftUI
  reuses the view and its `@State text`. The earlier guard (`.onAppear` +
  `.onChange(of: isEditing)`) can't catch it: `editingTaskID` goes X → X
  within a single event and `task.text` is `""` both times. Superseded:
  the title text now lives in the controller (next entry).
- **Typed title lost on Return/↑ (new task vanishing)**: in release builds
  the row's own `@State text` didn't reliably receive the title field's
  keystrokes, so Return/↑ read an empty title and `discardIfBlank` deleted
  the task just typed into. A debug build happened to work, and so did
  controller tests; only a logged release build showed `field=''` on every
  Return. The live title now lives in `DocumentController.editingText`,
  re-seeded from the task whenever `editingTaskID` is assigned. That also
  replaces the row-level re-sync hacks (`.onAppear`/`.onChange(of:
  isEditing)` and `text = ""` in `handleReturn`) for reused rows. An
  earlier attempt keyed blank tasks' `StableID` on the previous sibling
  (`after:<text>`), so a Return-chained blank no longer reuses the old
  blank's id; that is kept but was not the cause.
- **Leaving Free Mode without saving logged nothing**: `modeChanged` runs in
  `mode`'s `didSet`, so `mode` is already `.app` when it calls
  `handleSave`, whose `guard mode == .freeEdit` then skipped it. The board
  still caught up (a separate `loadExternalText`), so only the log lost the
  change. `handleSave(leavingFreeMode: true)` bypasses the guard for that call.
- **Can't edit a subtask's note** (historical, before subtasks lost note
  support entirely — see "Two-level model" above): each subtask row had its
  own `.popover(item:)` *nested inside* the parent `TaskChip`/
  `OutlineTaskRow`'s popover — nesting popovers is a known SwiftUI weak
  spot, and the inner one could simply fail to appear. Fixed by moving to a
  single popover per top-level card/row, with each subtask row bubbling its
  note-edit request up via a closure (`onEditNote`) instead of opening its
  own — see "Things-style row selection" below for how that structure is
  still used today.

## Priority (`!`, `!!`, `!!!`)

A task or subtask line may end with a priority marker: `- [ ] Pay rent !!!`
(`!` low, `!!` medium, `!!!` high). It is a *task-line* feature, not a note
one — subtasks have no notes, and the sort is over tasks.

- **Parsed off the title.** `TaskPriority.split` strips the marker into
  `ListoTask.priority`; `text` stays clean, so ids (`StableID`), the differ
  and every view see the plain title, and Kanban/Outline show a `PriorityBadge`
  (SF Symbol `exclamationmark`/`.2`/`.3`, coloured blue/orange/red) instead of
  the `!`s. Only Free Mode shows the raw marker (highlighted in
  `FreeEditView`). It must be the last whitespace-separated token and exactly
  1–3 `!`: `Call mom!`, `Wow !!!!` and `Hey !! there` stay plain text.
- **Sorting is display-only.** The file keeps the user's own order;
  `ListoSection.displayTasks` / `ListoTask.displaySubtasks` are a stable sort
  by priority (highest first) that the views iterate. Physically reordering
  the file on every priority change was rejected: Free Mode edits would leave
  it unsorted anyway, so the views need the display sort regardless, and it
  would rewrite the user's file order behind their back.
- **Custom order = order within a priority.** ⌘↑/⌘↓ (`reorderTask`) moves
  among the *displayed* siblings and only swaps with one of the same
  priority (otherwise `noSiblingInDirection`, a silent no-op); crossing
  priorities is what the context menu's Priority submenu is for. Indent uses
  the sibling above *on screen*, and ↑/↓ navigation follows display order
  (`allTasksInDisplayOrder`).
- **Completing drops the marker.** `toggle` to done rewrites the line
  without its priority (a finished task has nothing left to prioritise);
  reopening does not restore it, since the marker is gone from the file.
  Toggling a task with no priority still edits only the checkbox and keeps
  the rest of the line verbatim. Only the App Mode action does this — a
  Free Mode edit that ticks a box leaves the marker as typed.
- **Other writers must preserve the marker.** `renameTask` keeps the
  existing priority since the edit field shows the clean title — unless the
  new text itself ends in a marker, which sets it (type `Buy milk !!` into
  the title field). Line building goes through `ListoSerializer.taskLine`.
- **Log.** New `priority_changed` event kind. Its `text` is the task text
  with the new marker appended, or bare if the priority was cleared
  (`LogFormatter` tells them apart by that trailing token, which a task's
  own text can never end with). Free Mode changes are detected by the
  differ; the LLM prompt knows the kind too.

## Undo banner

After a delete (non-blank), batch delete, split, group, section delete or
batch move, a capsule at the bottom of the window says what happened with an
Undo button (`DocumentController.undoToast`, `UndoToastView` in
`ContentView`). Its Undo is one ⌘Z; any ⌘Z/⇧⌘Z hides it; it disappears after
5s, and a newer one replaces it (generation counter, like `flash`). Not for
moves, reorders or priority changes — too frequent to deserve a banner, and
the flash already marks where the row went. Not run in the live GUI.

## Shortcuts for priority and views

⌥⌘1/⌥⌘2/⌥⌘3 set low/medium/high priority and ⌥⌘0 clears it (Task ▸
Priority; multi-selection aware via `setPriority`). Not ⌘0, which is the
font size reset, and not bare ⌘1–3, which went to the views: ⌘1 Kanban, ⌘2
Outline (both switch back to App Mode), ⌘3 Free Mode — the toolbar pickers
had no key equivalents. The View menu moved into `ViewCommands` so it can
see the focused controller. Due-date shortcuts were not added; the context
menu's Due date submenu stays the way to set one.

## Settings in tabs

Settings is a `TabView` (General / Appearance / Shortcuts / Assistant)
instead of one long form. Reset buttons sit next to the control they reset
(kept in layout at opacity 0 when there's nothing to reset, so rows don't
jump). Shortcuts also shows a read-only reference of the board's keys.

- **Done section names are a setting** (`AppSettings.doneSectionNames`,
  comma-separated, case- and accent-insensitive substring match). The
  keywords used to be hardcoded English (`done`/`completed`/`finished`), so
  in a Spanish list a "Hecho" column never got the Done move; the default
  now includes Hecho/Terminado/Completado/Finalizado. A per-document
  "pick the target column" was rejected: it would need storing a column
  choice per file outside the file, and names already cover it.
- **Test connection** sends one tiny prompt (`LLMClient.testConnection`,
  8 max tokens for Anthropic; OpenRouter tries its free models in order)
  with the key *in the field*, saved or not, and shows Works or the error
  body. Before, a bad key only surfaced later as an `unresolved` log entry.

## Free Mode without a watcher

The FSEvents watcher (active while editing in Free Mode, comparing the file
before/after each write) was removed entirely — it was the source of the
paste-revert race above, and it wasn't needed: Free Mode is now only
interpreted **on save**. The text is edited freely with nothing diffing it
in between; only when the user saves (⌘S, the "Save" button that appears in
the toolbar in Free Mode, or macOS's autosave) does
`ListoFileDocument.onWillSave` trigger `DocumentController.handleSave`,
which compares against the text from the last time it was interpreted and
logs the result — heuristically if it's simple, via LLM if it's ambiguous,
`unresolved` if no key is configured. It's also interpreted when leaving
Free Mode without having saved, so Kanban/Outline reflect the latest text.
`Sources/ListoEngine/FileWatcher.swift` was removed from the engine.

## Stable IDs across reparses

Every App Mode action reparses the whole document
(`ListoEditor.commit()`), and until now every `ListoTask`/`ListoSection` got
a random `UUID()` on every parse. That broke SwiftUI's view identity:
`ForEach(id: \.id)` saw "everything deleted, everything inserted" on *every*
action, no matter how small the change — so a row's `@State` (an open note
popover, an in-progress rename) was lost as soon as *anything else* in the
document changed. That explained, for instance, why a just-saved note would
appear empty on reopen: by the time it reopened, the row had already been
destroyed and recreated by some other action in between.

`Sources/ListoEngine/StableID.swift` replaces that with a deterministic
UUID (truncated SHA-256) derived from content: section → `level + title +
parent`; task → `section + text` (or `parent task + text` for a subtask),
with a counter to disambiguate exact duplicates. As long as a task's
content and relative position don't change, its id stays the same across
reparses — even if some other task elsewhere in the document was just
edited. This stays purely in-memory (spec §09: never written to the file).

## Other decisions

- Renaming a section/column title (Kanban and Outline) — previously only
  tasks could be renamed. `ListoEditor.renameSection` rewrites just the
  heading line, preserving its level (`#`/`##`/`###`).
- Adding/editing a note in Outline (it used to only exist in Kanban) — same
  popover with a `TextEditor`, same indicator when a task already has a
  note.
- A note's content is now always shown on the card/row (Kanban and
  Outline), no click needed — tapping it opens the popover to edit it. This
  replaces the original spec §04 decision ("just an indicator, no
  preview"), at explicit request.
- Deleting a whole section (with its tasks and subsections) from its
  heading's "..." menu, with confirmation — `ListoEditor.deleteSection`.
- Deleting a single subtask via the context menu (previously it could only
  be toggled from the card; `ListoEditor.deleteTask` already supported
  subtasks, the UI entry was just missing).
- The "..." button for deleting a section was a `Menu` with a single
  option — macOS adds its own disclosure indicator on top of the chosen
  icon, so it showed two icons (dots + chevron) for one action. Replaced
  with a plain trash button with a direct confirmation.
- The note editor moved from `.popover(isPresented:)` plus a separately
  managed text `@State` to `.popover(item:)` (`NoteEditTarget`,
  `NoteEditorPopover` in `NoteEditor.swift`): the popover's content is built
  fresh every time it opens, instead of reusing an instance that could be
  left with stale text.
- Reopening the last file on launch is now more robust: besides the
  standard hook (`applicationShouldOpenUntitledFile`),
  `applicationDidFinishLaunching` checks whether the only open window is a
  blank, unedited document and, if so, replaces it with the real file — in
  case `DocumentGroup`'s lifecycle doesn't always go through the first
  hook.
- `LocalizationTable.swift` hardcodes es/en translations in code instead of
  a `.xcstrings` String Catalog, because `swift build` doesn't compile
  `.xcstrings` outside Xcode — `NSLocalizedString` against the original
  String Catalog was a silent no-op.
- Logs always stay in English: `LogFormatter.describe` (engine) and the
  source/interpretation labels in `LogPanelView` (app) used to generate
  Spanish text depending on the UI language. The log is a stable record
  meant for grep/external tools, not part of the localized UI — it stays
  fixed in English regardless of the language chosen in Settings. The
  user's own task content (`text`, titles) is never translated, as §07
  already established for the rest of the app.
- **Start prompt instead of a blank list.** `ListoAppDelegate` never lets an
  untitled document appear on its own. Launch: open the most recent file that
  still exists, else show an `NSAlert` (existing file / new document / quit).
  Closing the last window (`NSWindow.willCloseNotification`, a runloop turn
  later) or a Dock click with no windows: the same alert, plus a popup of the
  recent files. `DocumentGroup` still makes a blank document at launch, so the
  launch routine (0.25s delayed so a Finder double-click wins) closes a blank,
  unedited one; `isLaunching` stops that close from prompting. A cancelled open
  panel re-prompts so the app is never left empty; Quit is exempt
  (`isTerminating`). Replaced the earlier "reopen a different recent file on
  close" behaviour. Not verified with a live GUI run.

- **First-launch welcome** (`WelcomeView.swift`): four short pages (the
  file is plain Markdown, the three views, keyboard + `!!!`/`@date`/`#tag`
  tokens, the quick-add hotkey), ending in Create a list / Open file….
  Shown once (`WelcomeState.hasSeen`), only when there are no existing
  recent files, so people upgrading with lists never see it; Help ▸
  Welcome to Listo reopens it (replacing the stock Help item, which only
  said no help was available). An app-modal window, not a sheet, because at
  launch there is no document window to hang it on. Skip/close falls back
  to the start prompt. It holds `isPrompting` while up, and the delegate
  ignores its close (`WelcomeNSWindow`), so the "nothing open" check can't
  stack the start prompt on top. Picked over a sample tutorial board,
  a shortcuts cheat sheet and contextual hints. Not run in the live GUI.

- Release distribution is ad-hoc signed + `xattr -cr`, not notarized:
  getting a real Developer ID would mean a paid Apple Developer account
  (~$99/year). Ad-hoc signing plus stripping the download's Gatekeeper
  quarantine flag is enough for the app to open, without that cost — see
  `Scripts/publish_cask.sh`. If a Developer ID is ever set up, this is
  the path to swap for a signed/notarized one.

- **Task-count badge on every section header** (Kanban column, Kanban
  subgroup, Outline heading; `SectionCountBadge`). `ListoSection.taskCount`
  counts the section's tasks plus its subsections' tasks, *not* subtasks —
  they live inside their parent's card/row, so counting them would make the
  badge disagree with the cards on screen. It's the total (open + done) and
  shows `0` for an empty section. The collapsed Kanban column used to print
  `allTasksRecursive.count` (subtasks included) as plain text; it now uses
  the same badge and count so collapsed and expanded agree.

## Subtask log text and Delete-on-empty

- **Log text carries the parent.** Any logged action on a subtask writes
  `text` as `<task> > <subtask>` (`ListoDocument.logText(for:)`, also used by
  `ListoDiffer` for Free Mode), so a log line like `completed: "Buy milk"`
  doesn't lose *which* task's "Buy milk" it was. Top-level tasks log plain
  text, as before. Indent/outdent (`reindented`) log under whichever parent
  is involved — the new one on indent, the one it just left on outdent — so
  the line always names the relationship. The LLM interpretation prompt asks
  for the same format. The wire schema is unchanged; it's just the `text`
  value.
- **Delete/Backspace on an empty task or subtask deletes it**, in both
  Kanban and Outline, whether the row is being edited (empty field) or
  merely selected (empty title) — `DocumentController.deleteEmpty`. Focus
  moves to the previous task (or the next, if it was first) and stays in
  edit mode if it was editing. Two guards: it ignores key *repeats* (holding
  Backspace to clear a title must not carry on and delete the task), and it
  refuses when the task has a note or subtasks (`deleteTask` removes the
  whole block, and an empty title isn't evidence the user wants that
  content gone).

## Undo / redo (⌘Z / ⇧⌘Z)

`ListoEditor` keeps an undo/redo history of Modo App actions; ⌘Z / ⇧⌘Z
(Edit menu, `UndoRedoCommands`) step through it via
`DocumentController.undo()/redo()`.

- **Whole-file snapshots, not inverse operations.** Each entry is
  `(text before, text after, logged event)`. An inverse per action was
  rejected: undoing a delete has to bring back the note and subtasks
  verbatim, and undoing a check has to bring back the priority marker that
  completing dropped — snapshots get all of that for free and can't drift
  from what the forward action wrote.
- **Every App Mode action is undoable, not just delete/move/priority/check.**
  A partial history is wrong, not just incomplete: restoring a snapshot
  from before a delete would silently discard a rename made after it.
  Capture point is `ListoEditor.record(_:)` (replaces the bare
  `logWriter.append` at the end of each action; `commit()` stashes the
  before/after text for it). `moveTaskToAdjacentSection` delegates to
  `moveTask`, so it's one step. History is capped at
  `maxUndoDepth` (100); a new action clears redo.
- **Free Mode edits drop the history** (`loadExternalText`, only if the text
  actually changed): snapshots predate the outside edit and restoring one
  would throw it away. Free Mode keeps the text view's own undo. Binding a
  new document to its first file URL rebuilds the editor, so that also
  starts a fresh history.
- **Log.** New `undone` / `redone` kinds, plus an optional `reverts` field
  (the reverted action's kind; omitted from every other event, and old log
  lines without it still decode). They copy the original's `task_id`,
  `section_path` and `text`; `LogFormatter` renders them as e.g.
  `undone — deleted: "Buy milk"`. The log stays append-only: undo adds a
  line, it never rewrites earlier ones. The log isn't what restores state —
  the in-memory snapshots are, so history doesn't survive closing the window.
- **Text fields keep their own ⌘Z.** The Edit ▸ Undo/Redo items replace the
  system ones and forward `undo:`/`redo:` down the responder chain when an
  `NSText` is first responder (task title, note popover) or in Free Mode.
  They're never `.disabled`: a disabled item swallows its key equivalent and
  would block that text undo whenever the task history was empty.
- Checking a task can be followed by the delayed move to a "Done" section
  (`scheduleDoneMoveIfNeeded`); that move is its own history step, so
  undoing a completion after the move takes two ⌘Z.

## Reordering with ⌘↑ / ⌘↓

With a task or subtask selected, ⌘↑/⌘↓ swap it with its previous/next
sibling (`ListoEditor.reorderTask`, moving the whole block — note and
subtasks included). A subtask never leaves its parent and a top-level task
never leaves its section; first/last is a silent no-op
(`noSiblingInDirection`, silenced in `DocumentController.reorder`) — moving
across sections stays the job of "Move to…" / drag & drop.

- Wired as Task-menu commands in `TaskCommands`, like indent/outdent, and
  disabled while the selected row's title is a live text field: there ⌘↑/⌘↓
  are the text field's own "jump to start/end" and must not reorder.
- Logged as a new `reordered` event kind rather than reusing `reindented`
  (which the log formatter renders as "changed indentation level"). Free Mode
  doesn't detect pure reorders — the Differ/LLM prompt are unchanged.

## Splitting a task with ⌘T

`ListoEditor.splitTask` replaces a top-level task that has subtasks with one
top-level task per subtask, named `Parent > Subtask` (the same format the log
uses for subtask text), in the original's place. Task-menu command plus
context-menu entry in Kanban and Outline; a task without subtasks throws
`noSubtasksToSplit`, silenced in `DocumentController.split` and disabled in
the context menu. Also disabled while the title is a live text field.

- **State and priority carry over per subtask.** Each new task keeps its
  subtask's done/open state. Priority is the subtask's own, else the
  parent's; done ones get none, consistent with "Completing drops the
  marker".
- **The parent's note is copied onto every new task** rather than dropped
  or given to only the first. Duplicating is noisy, but losing content
  silently is worse, and the user can delete the copies they don't want.
  Not confirmed with the user; revisit if it annoys.
- **One undo step, one `split` log event** (`text` = the original task),
  rather than a delete plus N creates, so ⌘Z restores the original in a
  single press. Free Mode doesn't detect it: the Differ sees a delete and
  creates, as for any hand edit.

## Moving between Kanban columns with ⌘← / ⌘→

With a top-level task selected (not editing) in Kanban, ⌘←/⌘→ move it to the
end of the previous/next column (`ListoEditor.moveTaskToAdjacentSection`,
which resolves the neighbor among `document.sections` and delegates to
`moveTask`, so it lands where drag & drop / "Move to…" would and logs the
same `movedSection` event).

- "Column" means a top-level section; a task inside a column's subgroup
  counts as being in that column and goes to the neighbor column's own tasks.
- First/last column and subtasks throw `noSectionInDirection`, silenced in
  `DocumentController.moveToAdjacentSection` like `noSiblingInDirection`.
- Task-menu commands like ⌘↑/⌘↓, additionally disabled outside Kanban
  (Outline has no columns) and while the title is a live text field, where
  ⌘←/⌘→ are the field's own "jump to start/end of line".
- "End of the column" is the end of file order; since views sort by
  priority, the task shows at the end of its priority group.

## Things-style row selection

`DocumentController.selectedTaskID` (shared between Kanban and Outline, so
it survives switching views). With a row selected, ⇥/⇧⇥ indent or outdent
without touching the mouse; right-click opens the context menu (including
the note option) for whichever row is clicked, and selects it too.

The first version of this relied almost entirely on a
`.simultaneousGesture(TapGesture())` on the row to mark the selection:

- Marking the selection doesn't depend on a single gesture: the checkbox
  button and the note icon already set it directly in their own action
  (guaranteed, since they're real buttons), and the text field has its own
  `@FocusState` (`isTextFieldFocused`) that sets it via `.onChange` as soon
  as it gains focus — covering "click to edit the text" without depending
  on a gesture competing with the `TextField`'s own native
  click-to-place-cursor. `.simultaneousGesture` + `.focusable()`/
  `@FocusState` (`isRowFocused`) is still there as a fallback for clicking
  empty space in the row.
- The selection is a plain background highlight
  (`.background(isSelected ? Color.accentColor.opacity(0.22) : Color.clear)`)
  — no border/stroke. An earlier version added an
  `.overlay(RoundedRectangle().stroke(...))` on top of the highlight to
  make selection read more clearly, similar to a Finder/Things list, but
  the background change alone reads clearly enough on its own and a
  stroked border around every row felt visually noisy, so the overlay was
  removed.
- `.contentShape(Rectangle())` was added so the whole row area (padding
  included, not just where there's text/icons) responds to clicks.

## ↑/↓ with nothing selected

↓ selects the board's first task, ↑ its last (`boardEdgeTaskID`): the bottom
of the Outline, or the last task of the last column in Kanban. Filtered rows,
folded Outline sections and collapsed Kanban columns are skipped. Before this,
the ↑/↓ menu commands were disabled with no selection, so the key went to
macOS's focus loop: ↓ happened to land on the first row, and ↑ on the last row
of the first column. The commands now stay enabled. A first attempt handed
the arrow to whatever text field had focus when nothing was selected, which
broke the launch case it was meant to fix: the toolbar `.searchable` field
takes focus when the window opens, so every arrow went into it. Now ↑/↓ from
the search field enter the board and resign the field (so Space etc. reach
the selection afterwards); only other text fields (a section title being
renamed) keep their arrow. That still wasn't the real cause: at launch
AppKit gives focus to the window's first editable field, which turned out to
be the first column's title (shown selected), not the search field.
`InitialFocusGuard` (ContentView) resigns a focused field editor right after
the window first becomes key, and again 0.3s later in case SwiftUI hands
focus over late; later activations are left alone so a rename in progress
survives ⌘⇥. Not run in the live GUI.

## Window: adjusted initial width and centered columns

The window now opens exactly wide enough to show every Kanban column
without scrolling (`KanbanView.idealContentWidth`, capped at 1400pt),
instead of an arbitrary fixed size. If it's maximized or grown beyond what
the columns need, they center (`GeometryReader` +
`.frame(minWidth:alignment:.center)`) instead of staying pinned to the left
with all the free space on the right; once there are more columns than fit,
it scrolls normally again with no centering effect.

## Window frame across launches

`WindowFrameKeeper` (on `ContentView`) stores the window's frame in
UserDefaults (`listo.window.frame`) on every resize, move and close, and
restores it when a window opens, so the app reopens at the size it was
closed at. This overrides the column-fitted ideal width above whenever a
frame is stored; that width is now only the first-ever size.

- **One frame for the app, not per file**: a new list opens like the last
  one did, and there is no file path yet for an untitled document. Two
  windows opened together land on the same frame.
- **Not `setFrameAutosaveName`**: an autosave name must be unique per
  window, and `DocumentGroup` applies the SwiftUI ideal size after AppKit's
  autosaved frame. The restore waits a runloop turn for the same reason, and
  saving starts only after it, so the initial size can't overwrite the
  stored one.
- A frame no longer on any screen (monitor unplugged) keeps its size, shrunk
  to fit, centred on the main screen (`WindowFrameStore.placement`). Full
  screen isn't stored. Not run in the live GUI.

## Native focus ring on the title field

Clicking a task's/section's title `TextField` showed macOS's native blue
focus ring *in addition to* the app's own selection border — two
indicators competing. `.focusEffectDisabled()` was added to every `.plain`
`TextField` (task title, section title) and to each row's `.focusable()`
container, so the background highlight described above is the only visible
selection indicator.

## Animations

Everything goes through `Motion.swift` (shared timings, transitions, and the
`RowHighlight` / `DropTargetHighlight` / `TaskCheckboxIcon` pieces). Each
accessor returns `nil` under the system's Reduce Motion setting, which
SwiftUI reads as "no animation" — so there is no separate Settings toggle.

- **Animation is opt-in per action, not an `.animation` on the lists.**
  Rename, indent/outdent and move give a task a new content-derived id
  (`StableID`), which SwiftUI sees as "row removed, row inserted". An
  always-on list animation would fade the row out and back in on every
  committed rename. `DocumentController.perform(animation:)` wraps the
  tree/selection update in `withAnimation` only for the actions that
  should animate (add, delete, toggle, note, priority, reorder, indent,
  outdent, move, delete section). Rename, section rename and a Free Mode
  save (`handleSave`) stay instant — a save reloads the whole tree from
  text, and animating that would replay a mass shuffle. The App ⇄ Free
  Mode switch fades the whole view (`.animation(Motion.fade, value: mode)`):
  the board being shown is inserted fresh, so there are no old rows for the
  reloaded tree to shuffle against.
- **Rows use `Motion.rowTransition`** (fade + slight scale from the top),
  columns/sections `Motion.sectionTransition`.
- **Moves fly** (`TaskFlight`): ⌘←/⌘→, Move to… and drop-onto-task give
  the task a new id, so on its own that was a fade-out/fade-in. For the
  move's transaction `DocumentController.flightIDs` maps new id → old id,
  and each top-level card keys a `matchedGeometryEffect` on
  `flightKey(for:)`, so the leaving and arriving cards share a geometry;
  the map clears after 0.6s. Single-task moves only (a batch has no one
  mapping), top-level cards only. Kanban columns are separate clipping
  scroll views, so across columns the card is seen sliding in from its new
  column's edge rather than crossing the gap (`.scrollClipDisabled` was
  rejected: a long column would spill over the header mid-flight). Not run
  in the live GUI.
- **`Motion.fade` stays on under Reduce Motion** — an opacity-only
  crossfade, Apple's suggested replacement for motion. Used for the
  checkbox (which under Reduce Motion now crossfades instead of swapping
  with no feedback; a local animation on the glyph only), the App ⇄ Free
  Mode switch, the undo banner and Settings' test result. Never wrap a
  tree update in it — that would glide rows.
- **`flashTaskID`**: after priority change, move and indent/outdent the row
  gets a brief accent flash (`RowHighlight`), because those can move a row
  far. Reorder (⌘↑/⌘↓) doesn't flash — it's a one-slot glide.
- **Strikethrough isn't animated.** A checked title's colour fades and the
  checkbox swaps with a symbol transition + bounce, but the native
  `.strikethrough` stays: faking it with a growing overlay line only draws
  correctly for a single line, and Kanban's `.wrap` title mode can span
  several.
- **Not animated on purpose**: entering/leaving title edit mode (the
  Text ↔ TextField swap is tied to the focus workarounds above), column
  resize dragging (must track the mouse), typing.
- **Collapsed Kanban column is a separate fixed-size strip** (`collapsedStrip`),
  not the header squeezed into 44pt: the old shared header let the title
  truncate and the count badge wrap, so the collapsed height varied with
  both. It's now full board height (passed from `KanbanView`'s
  `GeometryReader`) with chevron + count on top and the title rotated down
  the side. The trade-off: the chevron is a different view in each state, so
  it crossfades instead of rotating.
- **Return-chained blank rows** reuse the same view (X → X id, see the bug
  above), so no insertion transition fires for them — the chained case is
  instant by construction.
- **Kanban collapse chevron shows a pointing hand** and a faint rounded
  hover background (the whole collapsed strip shows the hand too, since any
  click on it expands). `pointingHandCursor()` pushes/pops `NSCursor`
  because `.pointerStyle` needs macOS 15; it also pops on disappear, since
  the chevron is a different view in each state and would otherwise leave
  the hand stuck. Not run in the live GUI.
- Drag hover feedback (`dropTargetHighlight`) on columns, subgroups and
  Outline sections; previously a dragged card gave no sign of where it
  would land.

## Homebrew distribution: Formula → Cask

`brew install sergiorivas/tap/listo` failed on a clean machine with
`Errno::ENOENT: No such file or directory - Listo.app`, even though the
release zip genuinely contained it. Two independent bugs, the first
masking the second:

- The release zip (`ditto -c -k --keepParent Listo.app foo.zip`) had
  exactly one top-level entry: `Listo.app` itself, a directory. Homebrew's
  stage step auto-cd's into an archive's sole top-level directory before
  running `install` — a heuristic for tarballs like `mypkg-1.2.3/` that
  wrap the real payload — so it unwrapped `Listo.app` and ran `install`
  from *inside* it, where the formula's `prefix.install "Listo.app"` line
  found nothing by that name. Fixed (while this was still a Formula) by
  staging the app alongside a second top-level file before zipping, so
  the single-top-level-directory heuristic never triggers.
- With that fixed, `install` got further and hit a second, previously
  hidden failure: `ln -sf ... /Applications/Listo.app` — `Operation not
  permitted`. A Formula's `install` (and `post_install`) runs inside a
  sandbox that only allows writes under `HOMEBREW_PREFIX` and a handful
  of Homebrew-owned paths; there is no formula-level opt-in to extend
  that allowlist to `/Applications`, by design. No amount of patching the
  `install` method can make a Formula write there.

Rather than punting the `/Applications` step to a manual caveat, this
moved the whole distribution off Formula and onto a Cask
(`Casks/listo.rb` in the tap, generated by `Scripts/publish_cask.sh`,
replacing `Scripts/publish_formula.sh`) — the mechanism Homebrew actually
provides for placing a `.app` in `/Applications`, and not subject to the
Formula sandbox. The `app "Listo.app"` stanza handles the move; a
`postflight do ... end` block runs `xattr -cr` on the installed app
(equivalent to the old formula's `xattr -cr .` before `prefix.install`,
just performed after the cask's own install phase instead of before it).
Users now run `brew install --cask` and `brew trust --cask` instead of
the bare/`--formula` forms.

## Multi-selection with ⇧↑ / ⇧↓

⇧↑/⇧↓ extend the selection from an anchor, one row of the **same level** at a
time: start on a task and only tasks get selected, start on a subtask and only
subtasks (`DocumentController.extendSelection`, Task-menu commands like the
other shortcuts, disabled while a title is a live field where ⇧↑/⇧↓ select
text). Scope follows ↑/↓ navigation (the column in Kanban, the whole document
in Outline); subtasks may span several parents.

- **State.** `selectedTaskID` stays the cursor; `multiSelectedIDs` holds the
  whole range (empty for a single selection). Any outside assignment to
  `selectedTaskID` (click, plain ↑/↓, Esc) collapses it — only the code that
  builds a multi-selection sets `keepsMultiSelection` around its assignment.
- **Actions are multi-aware at the controller, not in the views.** `indent`,
  `outdent`, `reorder`, `split`, `move`, `moveToAdjacentSection`,
  `setPriority`, `delete` call `targets(for:)` and run as a batch when the
  task they were invoked on is part of the multi-selection — so the Task menu,
  the context menus and drag & drop all got it without view changes.
- **One undo step.** `ListoEditor.performBatch` merges the batch's history
  entries into one (each action still logs its own event; the `undone`/
  `redone` line names the batch's first action).
- **Order matters.** Reorder starts from the leading edge and skips a task
  whose neighbour is a selected one that couldn't move, so the block moves
  together and stops at the edge. Outdent runs bottom-up (each lands right
  after its parent, which would otherwise reverse them). Indent runs top-down.
- Checkbox toggle and the note remain per-row. Not run in the live GUI.

## No blank tasks survive losing focus

A task/subtask may be empty while its title is a live field, but is deleted
as soon as editing moves elsewhere (click away, ↑/↓ while typing, Return or
Esc on an empty title): `DocumentController.discardIfBlank`, called from each
row's `commitEditing`/`cancelEditing` and from `selectAdjacent`. Unlike
`deleteEmpty` it doesn't move selection (the user already chose where to
go), and it likewise refuses when the task has a note or subtasks. Not run in
the live GUI.

## Grouping tasks with ⌘G

With two or more top-level tasks multi-selected (⇧↑/⇧↓), ⌘G (Task menu, and
the context menu on a selected row) merges them into one task whose subtasks
are the originals (`ListoEditor.groupTasks`, the inverse of `splitTask`).

- **Name** = longest common prefix of whole words, trailing separators
  (`>`, `:`, `-`) trimmed, so `Parent > A` / `Parent > B` regroups as
  `Parent`; no shared prefix → `Grouped Task`, and the controller then puts
  the new row straight into title editing so it can be renamed.
- Subtasks lose the prefix (a task that *is* the prefix keeps its full
  text), keep their own state and priority. The group sits where the first
  task (file order) was; it is done only if all members were; no priority.
- **Refuses** (`cannotGroup`, `groupedTaskHasContent`) tasks from different
  sections, subtasks, or tasks with a note/subtasks — a subtask can't hold
  either, and dropping content silently is worse than an error alert.
- One undo step, one `grouped` log event (`text` = group name). Free Mode
  doesn't detect it. Not run in the live GUI.

## Due dates and tags (`@2026-11-03`, `#work`)

Written in the task title and **left in `ListoTask.text`**, unlike the
priority marker, which is split off. Splitting them off was rejected: every
writer (rename, toggle, split, group, the differ, the log) would have to
carry two more fields the way it carries priority. `TaskMetadata` instead
*reads* them back out of the text (`ListoTask.dueDate` / `tags` /
`displayTitle`), so ids, undo, Free Mode and the log work unchanged and a
hand-typed token is already a due date.

- A due date is `@YYYY-MM-DD`, a real calendar day, anywhere in the title;
  only the first counts. A tag is `#` + a letter + letters/digits/`_`/`-`
  (`#123`, `C#` and a bare `#` stay text). The views show a badge/chip
  instead of the raw token (`TaskMetaBadges`); the title field and Free Mode
  show it raw. A title made only of tokens keeps showing them.
- The context menu's Due date submenu rewrites the title through
  `TaskMetadata.settingDue` + `rename`, so the priority marker is kept.
  Today/Tomorrow/In a week/Clear only; a date picker was not built.
- **Not built: sorting by due date.** Views sort by priority and ⌘↑/⌘↓
  swap only within a priority; a second sort key would change what "same
  position group" means for reorder, drop and indent. The date is shown,
  highlighted when overdue (a done task is never red), and filterable.

## Search and filter (⌘F)

`TaskFilter` (engine, pure): text (all words, case/diacritic-insensitive,
searches notes too), open/done, minimum priority, tag, due bucket.
`DocumentController.filter` is display-only — the file and every editor
action still see all tasks. A top-level task shows if it or a subtask
matches; a matching parent shows all its subtasks, a non-matching one only
the matching subtasks. Section count badges count what shows. ↑/↓ and
⇧↑/⇧↓ walk the *filtered* order (`TaskFilter.displayOrder`), so they never
land on a hidden row. Clicking a tag chip filters by it. A consequence:
"No date" also keeps a dated parent that has undated subtasks. Not run in
the live GUI.

## Drag onto a task: reorder and nest

Dropping on a task row (`TaskDropTarget`, a `DropDelegate`) moves the
dragged one next to it or under it — `ListoEditor.moveTask(relativeTo:
placement:)`: `.before` / `.after` / `.asSubtask`. Dropping on a column or
heading still moves to the end of that section.

- **`DropRule` decides what is offered**, from the pointer's position in the
  row: top/bottom third = before/after, middle = nest. It refuses drops that
  would have no visible effect (views sort by priority, so reordering
  between *different* priorities in one list is invisible — crossing a
  section or parent is not), nesting a task that has a note or subtasks, a
  top-level task between subtasks, and a task onto itself/its own subtask.
  The bottom of a row with visible subtasks means "inside". The engine
  enforces the structural rules too (`invalidMove`, `taskHasContent`).
- The dragged id is kept in `DocumentController.draggingTaskID` (set by
  `.onDrag`), because the pasteboard payload only loads asynchronously on
  drop and the hover indicator needs it earlier. This replaced
  `.draggable(String)`; in Outline the drag source moved from the top-level
  block to each row, so subtasks are draggable there as in Kanban.
- One undo step. Logged as `reordered` (same section and parent),
  `moved_section` (across sections) or `reindented` (parent changed).
- Single task only: a multi-selection is not dragged as a batch. The
  engine and `DropRule` are covered by tests; the SwiftUI hover/drop
  behaviour was **not run in the live GUI**.

## External file changes

`DocumentController.diskBaseline` is what the file held when this window
last read or saved it. When the app or window becomes active,
`checkForExternalChange` compares disk, baseline and the in-memory text
(`ExternalChange.resolve`): file unchanged → nothing; our own save landed →
move the baseline; only the file changed → reload silently (drops undo
history and Free Mode's diff baseline, like any outside edit); both changed
→ alert (Reload / Keep my version). No log entry is written for a reload —
interpreting it like a Free Mode save would invite an unasked LLM call.
`NSDocument.fileModificationDate` is refreshed afterwards so Cocoa's own
"modified by another application" prompt doesn't fire for a change already
handled. Not verified against Cocoa's own revert behaviour in a live run.

## Done move for tasks checked outside App Mode

The delayed move to the "Done" section (`scheduleDoneMoveIfNeeded`) used to
be scheduled only from App Mode's toggle, so a task ticked in another app
(picked up by `checkForExternalChange`) or typed `[x]` in Free Mode stayed in
its column. `scheduleDoneMovesForNewlyCompleted(since:)` now runs after an
external reload and on leaving Free Mode (against the tree as it was on
entry, `documentBeforeFreeMode`), for tasks that were open before and are
done now. That's not every done task in the file, so ones the user
deliberately left done in another column are left alone. Not on a Free Mode
save: the move would rewrite the text while the user is typing, and the
delayed move itself now bails out if Free Mode is active when it fires.
A task completed while the file wasn't open in Listo has no "before" and
isn't moved.

## Outdent absorbing following siblings (opt-in)

Settings ▸ "When outdenting, following subtasks become its subtasks"
(`outdentAbsorbsSiblings`, off by default): outdent keeps the task where it
is in the file and just dedents it, so the subtasks after it end up under
it (`outdentTask(absorbingFollowingSiblings:)`). Single-task outdent only —
the multi-selection batch runs bottom-up expecting the default semantics.

## Code layout after the split

`Editor.swift` (state, history, internals) + `Editor+Tasks.swift` (add,
toggle, rename, priority, note, insert) + `Editor+Structure.swift` (indent,
outdent, reorder, split, group, move, delete); members the extensions
touch lost `private` (internal). `DocumentController` gained
`+Selection` (navigation, multi-selection, batches), `+DoneMove`,
`+External`, and `SoundPlayer`. `TitleEditing` holds the title-field flow
(commit/cancel/Return/Tab/↑↓) both row views used to duplicate, and
`SectionButtons` the add/delete section buttons. The app target now has a
test target (`ListoAppTests`, `@testable import ListoApp`) covering the
controller; `saveIfPossible` uses `NSApp?` because there is no NSApplication
under XCTest.

## UI polish pass (empty states, hover actions, filter bar)

- **Add column** (`ListoEditor.addSection`, `DocumentController.addSection`):
  appends a top-level heading at the existing top-level level and focuses
  its title (`focusSectionID`, claimed by `SectionTitleField`). Kanban has a
  "+" tile after the last column (counted in `idealContentWidth`); Outline a
  button at the end. A file with no sections shows `EmptyBoardView`.
- **Hover-revealed actions.** Section `+`/trash (`SectionHeaderActions`) and
  the row's add-note icon (`AddNoteButton`: hovered or selected) are
  `opacity 0` + non-hit-testable when idle, not removed, so layout never
  jumps and VoiceOver still sees them.
- **Notes clamp to 3 lines** with Show more/less (`TaskNoteText`); the
  popover has Cancel, Delete note and ⌘↩ to save.
- **Filter bar** (`FilterBar`): removable chips + "N of M tasks" (subtasks
  included in both) under the toolbar; `NoMatchesView` offers Clear.
- **Kanban/Outline row sharing.** `TaskRowParts.swift` holds what both rows
  duplicated (title field + key handling, context menu, checkbox, note
  pieces). The row shells (selection, focus, Return/Delete handling) still
  differ and remain separate. Outline titles now wrap; Kanban's follow the
  truncate/wrap setting and always have a full-title tooltip.
- A cancelled drag leaves `draggingTaskID` set (only a drop clears it), so
  no "dim the dragged card" effect was built on it. None of this was run in
  the live GUI.
- **Header count badge sits after the title.** `SectionTitleField` used to
  stretch across the header, so the badge after it landed at an arbitrary
  spot mid-header (next to the hover buttons' reserved, invisible space).
  The field now hugs its text (sized by a hidden `Text` copy of the title),
  so the badge reads as part of the title, and the `+`/trash sit at the
  trailing edge.
- **More motion** (all via `Motion`, all off under Reduce Motion): count
  badges and subtask progress `pulse(on:)` when their number changes
  (progress pops harder when the last subtask is checked, and rolls its
  digits); icon buttons/checkboxes use `.pressable` (press-down scale);
  header actions slide in as well as fade; Kanban cards lift on hover; the
  filter bar slides down and its chips pop in/out; Kanban ⇄ Outline
  crossfades (Free Mode switches stay instant). Not run in the live GUI.
- **Row badges follow the title, and the selection glides.** Same fix as
  the header for `0/2`, priority and metadata badges: the title `Text`
  hugs its text and the row puts a `Spacer` before the add-note icon. Side
  effect: double-clicking the empty space right of a title no longer
  starts editing (the title text, or Return, still does). The cursor's
  highlight (`RowHighlight`, `isCursor`) is one `matchedGeometryEffect`
  shape per board (`selectionGlide(in:)`), so it springs from the old row
  to the new one; driven per row, not by a board-wide animation, so a
  rename (new id, selection follows) stays instant. Rows no longer
  `clipShape` — the highlight is a rounded shape itself, since a clip would
  hide it mid-flight. Kanban columns still clip, so a glide across columns
  cuts out at the column edge. Not run in the live GUI.
- **Selecting a row pops it.** When a row becomes the cursor (click, ↑/↓,
  ⇧↑/⇧↓) it swells to 1.035× and its highlight brightens, then both spring
  back (`SelectionPop` in `RowHighlight`). It fires on a *change* to
  `isCursor` only, so a row that appears already selected (a rename's new
  id, a Return-chained blank) doesn't pop. Off under Reduce Motion. Not run
  in the live GUI.

## Space to check/uncheck

With a task or subtask selected (not editing), Space toggles it
(`TaskCommands`, calling `DocumentController.toggle` like the checkbox:
sound, undo step, delayed Done move). Per-row like the checkbox, so it
ignores a multi-selection. A bare key equivalent is matched before the first
responder sees the key, so if another text field in the window has focus
(e.g. the filter search) the command inserts the space there instead. Not run
in the live GUI.

## Collapsible Outline sections

Each Outline heading has a chevron that folds the section (its tasks and
subsections) accordion-style; the count badge stays visible.

- **State is presentation, kept out of the file** — `OutlineLayoutStore`
  (UserDefaults), separate from Kanban's collapsed columns so folding one
  view doesn't fold the other. Keyed by document path + the section's
  `StableID` (level + title + parent), which persists across launches and,
  unlike Kanban's title-only key, distinguishes same-named subsections.
  Renaming a section unfolds it.
- **Navigation skips folded rows**: `TaskFilter.displayOrder(hiding:)`, so
  ↑/↓ and ⇧↑/⇧↓ in Outline never land on a hidden task. Folding a section
  that holds the selection clears it, so the Task menu can't act on an
  invisible row.
- Adding a task to a folded section (its `+`, ⌘N) unfolds it and its
  ancestors first (`revealOutlineSection`). Other moves into a folded
  section (Move to…, drag) don't — the task just goes in out of sight.
  Not run in the live GUI.

## Keeping the selection on screen

Rows carry `.id(task.id)` and each scroll view (every Kanban column, the
Outline list) sits in a `ScrollViewReader` that scrolls to `selectedTaskID`
whenever it changes (`scrollsToSelection`, in `Motion.swift`): ⌘N adding at
the end of a long column, ↑/↓ past the edge, a move landing out of sight.
Anchor `nil` (scroll only as far as needed), deferred a runloop turn so a
just-inserted row is laid out. Not run in the live GUI.

That first version only scrolled each Kanban column *vertically*: nothing
scrolled the board sideways, so in a narrow window ⌘N (first column) while
scrolled right, or ⌘←/⌘→ / Move to… into an off-screen column, lost the task.
The board's horizontal `ScrollView` now has its own reader, scrolling to the
selected task's column (columns carry `.id(section.id)`). The modifier also
fires when the tree changes under an unchanged selection (Return-chained
blanks reuse their id), and runs a second pass 0.4s later, once insert and
flight transitions have settled and the row's frame is final. A selection
landing in a collapsed column (an undo, ⌘N) expands it; ↑/↓ already skip
collapsed columns, so this never fights navigation. Not run in the live GUI.

**Moves into a collapsed column leave it collapsed.** ⌘←/⌘→, Move to…, drag
& drop (onto the column or a card in it) and the delayed Done move used to
open it, because the selection followed the task and the column opens for
whatever is selected. Collapsing is a deliberate choice (a Done column kept
out of the way is the usual case), so now the move goes through and the
selection is dropped instead (`keepsColumnsCollapsed` on `perform`/
`performBatch`, checked with `DocumentController.isInCollapsedColumn`;
Kanban only; multi-selection included). Expanding on select is kept for undo
and ⌘N, where the user is about to look at or type into the row. Dropping
rather than keeping an invisible selection also stops the Task menu acting on
a row nobody can see.

The first version deselected *after* the move, which still opened the column
for the Done move, Move to… and drops (⌘←/⌘→ happened to work): those
flash the row, and `flash`'s own `withAnimation` flushes pending state into a
render first, so one frame saw the task selected in the collapsed column.
Now the selection never points there at all — the decision is made before
assigning it. The test records every published `selectedTaskID`, not just
the final one.

## Menu bar quick-add (⌃⌥⌘T, configurable)

A menu bar icon plus one system-wide shortcut (⌃⌥⌘T by default) open the same
small panel on the first column of the frontmost open document
(`QuickAdd.swift`): its top 3 tasks and a focused field to add one. Esc, a
click elsewhere, or the shortcut again close it without adding.

- **Carbon `RegisterEventHotKey`**, not an `NSEvent` global monitor: no
  Accessibility permission, and the keystroke isn't also delivered to the
  frontmost app.
- **Non-activating `NSPanel`, not `NSPopover`**: a popover only takes typing
  once the app is activated, which raises every Listo window. The panel gets
  key focus while Listo stays behind; it closes on Return, Esc or a click
  elsewhere (`windowDidResignKey`).
- **Target document**: `DocumentController.live` (weak registry), matched
  against `NSApp.orderedWindows`' document URLs; falls back to any open one.
  Disabled with a message in Free Mode, with no document, or no columns.
- **Preview**: the first 3 tasks of that first column in board order
  (`displayTasks`, priority first; done ones included, dimmed), plus "and N
  more". A snapshot taken when the panel opens — it closes on add, so it
  never needs to update live.
- **The icon shows the panel; the panel opens Listo.** Clicking the preview
  or "Open Listo" calls `bringToFront`; right-click has both too. The icon
  briefly opened Listo directly, but that lost the preview of the top tasks,
  which the user wanted back.
- **One entry point, not three.** An earlier version had ⌃⌥⌘T (field only),
  ⌃⌥⌘N (preview only) and the icon (both); collapsed at explicit request
  into one panel that always shows both.
- **Shortcut in Settings ▸ Menu bar** (`AppSettings.quickAddShortcut`,
  `HotKeyShortcut` = Carbon key code + modifier bits, two UserDefaults
  ints). `HotKeyRecorder`: click, press a combination; it must include ⌘, ⌥
  or ⌃ (else a beep), Esc cancels. The hot key is unregistered while
  recording — Carbon catches it before any local monitor, so the current
  combination would otherwise open the panel. `QuickAddController`
  re-registers on every change; if registration fails (another app owns the
  combination) `hotKeyUnavailable` shows a warning in Settings. The key's
  label comes from the current keyboard layout (`UCKeyTranslate`).
- **Animated like a menu opening.** The window drops 10pt from under the
  menu bar while fading in (`NSAnimationContext`, 0.2s), and fades/rises out
  on close (0.14s) — Esc, click-away, the shortcut and an add all go through
  `close()`. A generation counter keeps a fade-out finishing late from
  hiding a panel reopened mid-fade; the shortcut during a fade-out reopens.
  The content settles from 0.97 scale (`Motion.panelSpring`) and the preview
  rows cascade in. On Return the `+` swaps to a green bouncing check for
  0.4s before closing. All of it is off under Reduce Motion.
- **Follows the app's look.** The panel isn't a SwiftUI scene, so
  `preferredColorScheme` doesn't reach it: `show` sets `panel.appearance`
  from Settings ▸ Theme (`AppTheme.nsAppearance`, nil = follow macOS). The
  preview reuses the board's pieces — `TaskCheckboxIcon`, `PriorityBadge`,
  `TaskMetaBadges`, `SectionCountBadge`, `AppSettings.font`, the
  first-column tint — with hit testing off so a tag chip can't filter the
  board from the panel.
- Not run in the live GUI.

## Return continues task lines in Free Mode

In `FreeEditView`, Return on a task/subtask line inserts a newline plus
`- [ ] ` at the same indentation (`TaskLineContinuation`, via the text
view's `doCommandBy`). The new checkbox is always open, even after a `[x]`
line. Return on a line that is only an empty checkbox clears it instead
(ends the list, the usual Markdown-editor convention). A caret inside the
prefix, a selection, and non-task lines (headings, notes, plain bullets) get
a plain newline. One native undo step. Not run in the live GUI.

## Menu bar helper as a login item

Settings ▸ General ▸ "Menu bar icon at login" registers
`Listo.app/Contents/Library/LoginItems/ListoMenuBar.app`
(`SMAppService.loginItem`), so the icon and quick-add key outlive the app.

- **Same binary, other bundle id** (`AppRole.isHelper`; `Main` branches to
  `MenuBarHelper.run()`), not a second target: the panel reuses the board's
  views, settings and `DocumentController`, which would otherwise have to be
  split into a library. Costs a second copy of the binary in the bundle.
- **Only one process owns the icon and key.** The app yields both while the
  helper runs and takes them back when it exits (a `DispatchSource` on its
  pid; workspace launch notifications don't fire for `LSUIElement` apps). The
  first version used KVO on `NSRunningApplication.isTerminated` without
  retaining the object, which crashed Listo at every launch with the helper
  running. They talk by distributed notifications
  (`HelperMessage`).
- **Only one process writes the file.** With Listo running, the helper asks
  it to show the panel. Otherwise the helper re-reads the most recent file,
  adds the task and writes it itself (there is no NSDocument to save through).
- **Preferences**: everything goes through `UserDefaults.listo`, which in the
  helper is the main app's domain. Never `UserDefaults.standard`.
- Ad-hoc signing changes every build, so an update can drop the
  registration; `restoreIfNeeded` re-registers at launch if it was on.
  Turning it on offers to open System Settings ▸ Login Items.

## Dragging columns

A column's header (or collapsed strip) drags to reorder columns
(`ListoEditor.moveSection`, logged `reordered`, one undo step). Not from the
title: that's a text field and takes the mouse.

- **A `DragGesture`, not drag & drop**: cards, subgroups and columns are all
  text drop targets, so a system drag of a column would land on them as a
  task; a cancelled system drag also never reports back. Trade-off: the board
  doesn't auto-scroll at its edges during the drag.
- Blank lines between sections keep their position instead of moving with a
  block. A move that would nest one column under another (mixed heading
  levels) is refused. Not run in the live GUI.
