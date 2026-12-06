import XCTest
@testable import ListoEngine

final class UndoTests: XCTestCase {
    var tempDir: URL!
    var fileURL: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        fileURL = tempDir.appendingPathComponent("backlog.md")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    let text = "# a\n- [ ] Buy milk !!\n  a note\n  - [ ] Whole\n  - [ ] Oat\n- [ ] Pay rent\n\n# b\n- [ ] Call mom\n"

    func makeEditor() -> ListoEditor {
        ListoEditor(fileURL: fileURL, initialText: text, autoPersist: false)
    }

    private func task(_ editor: ListoEditor, _ title: String) -> ListoTask {
        editor.document.allTasksRecursive.first { $0.text == title }!
    }

    /// Runs `action`, then checks undo restores the exact original text and
    /// redo re-applies the exact result.
    private func assertRoundTrip(_ editor: ListoEditor, _ action: () throws -> LogEvent, file: StaticString = #filePath, line: UInt = #line) throws {
        let before = editor.currentText
        let event = try action()
        let after = editor.currentText
        XCTAssertNotEqual(before, after, file: file, line: line)

        let undone = try XCTUnwrap(editor.undo(), file: file, line: line)
        XCTAssertEqual(editor.currentText, before, file: file, line: line)
        XCTAssertEqual(undone.event, .undone, file: file, line: line)
        XCTAssertEqual(undone.reverts, event.event, file: file, line: line)
        XCTAssertEqual(undone.taskID, event.taskID, file: file, line: line)
        XCTAssertEqual(undone.text, event.text, file: file, line: line)

        let redone = try XCTUnwrap(editor.redo(), file: file, line: line)
        XCTAssertEqual(editor.currentText, after, file: file, line: line)
        XCTAssertEqual(redone.event, .redone, file: file, line: line)
        XCTAssertEqual(redone.reverts, event.event, file: file, line: line)
        try XCTUnwrap(editor.undo(), file: file, line: line)
    }

    func testMoveSectionCarriesItsContentAndUndoes() throws {
        let editor = makeEditor()
        let b = editor.document.sections[1].id
        let event = try editor.moveSection(sectionID: b, toIndex: 0)
        XCTAssertEqual(event.event, .reordered)
        XCTAssertEqual(editor.currentText, "# b\n- [ ] Call mom\n\n# a\n- [ ] Buy milk !!\n  a note\n  - [ ] Whole\n  - [ ] Oat\n- [ ] Pay rent\n")
        XCTAssertEqual(editor.document.sections[0].id, b)
        try editor.undo()
        XCTAssertEqual(editor.currentText, text)
        try assertRoundTrip(editor) { try editor.moveSection(sectionID: b, toIndex: 0) }
    }

    func testMoveSectionTakesSubsectionsAlong() throws {
        let editor = ListoEditor(fileURL: fileURL, initialText: "intro\n# a\n## s\n- [ ] x\n# b\n# c", autoPersist: false)
        try editor.moveSection(sectionID: editor.document.sections[0].id, toIndex: 2)
        XCTAssertEqual(editor.currentText, "intro\n# b\n# c\n# a\n## s\n- [ ] x")
    }

    func testMoveSectionRefusesToNestOneColumnInAnother() {
        let mixed = "## a\n\n# b\n"
        let editor = ListoEditor(fileURL: fileURL, initialText: mixed, autoPersist: false)
        XCTAssertThrowsError(try editor.moveSection(sectionID: editor.document.sections[0].id, toIndex: 1)) {
            XCTAssertEqual($0 as? ListoEditorError, .invalidMove)
        }
        XCTAssertEqual(editor.currentText, mixed)
        XCTAssertFalse(editor.canUndo)
    }

    func testUndoDeleteTaskRestoresNoteAndSubtasks() throws {
        let editor = makeEditor()
        try assertRoundTrip(editor) { try editor.deleteTask(taskID: self.task(editor, "Buy milk").id) }
    }

    func testUndoDeleteSubtask() throws {
        let editor = makeEditor()
        try assertRoundTrip(editor) { try editor.deleteTask(taskID: self.task(editor, "Whole").id) }
    }

    func testUndoMove() throws {
        let editor = makeEditor()
        let target = editor.document.sections[1].id
        try assertRoundTrip(editor) { try editor.moveTask(taskID: self.task(editor, "Pay rent").id, toSectionID: target) }
    }

    func testUndoMoveToAdjacentSectionRecordsOneStep() throws {
        let editor = makeEditor()
        let before = editor.currentText
        try editor.moveTaskToAdjacentSection(taskID: task(editor, "Pay rent").id, direction: 1)
        try editor.undo()
        XCTAssertEqual(editor.currentText, before)
        XCTAssertFalse(editor.canUndo)
    }

    func testUndoPriorityChange() throws {
        let editor = makeEditor()
        try assertRoundTrip(editor) { try editor.setPriority(taskID: self.task(editor, "Pay rent").id, priority: .high) }
        try assertRoundTrip(editor) { try editor.setPriority(taskID: self.task(editor, "Buy milk").id, priority: .none) }
    }

    func testUndoCheckTaskAlsoRestoresDroppedPriority() throws {
        let editor = makeEditor()
        // Completing drops the `!!` marker; undo must bring it back.
        try assertRoundTrip(editor) { try editor.toggle(taskID: self.task(editor, "Buy milk").id) }
        XCTAssertEqual(task(editor, "Buy milk").priority, .medium)
    }

    func testUndoCheckSubtask() throws {
        let editor = makeEditor()
        try assertRoundTrip(editor) { try editor.toggle(taskID: self.task(editor, "Oat").id) }
    }

    func testUndoStepsBackThroughSeveralActionsThenRedoForward() throws {
        let editor = makeEditor()
        let start = editor.currentText
        try editor.toggle(taskID: task(editor, "Pay rent").id)
        let afterToggle = editor.currentText
        try editor.deleteTask(taskID: task(editor, "Call mom").id)
        let afterDelete = editor.currentText

        try editor.undo()
        XCTAssertEqual(editor.currentText, afterToggle)
        try editor.undo()
        XCTAssertEqual(editor.currentText, start)
        XCTAssertNil(try editor.undo())

        try editor.redo()
        try editor.redo()
        XCTAssertEqual(editor.currentText, afterDelete)
        XCTAssertNil(try editor.redo())
    }

    func testNewActionClearsRedo() throws {
        let editor = makeEditor()
        try editor.toggle(taskID: task(editor, "Pay rent").id)
        try editor.undo()
        XCTAssertTrue(editor.canRedo)
        try editor.toggle(taskID: task(editor, "Call mom").id)
        XCTAssertFalse(editor.canRedo)
    }

    func testExternalChangeDropsHistoryButUnchangedReloadKeepsIt() throws {
        let editor = makeEditor()
        try editor.toggle(taskID: task(editor, "Pay rent").id)
        editor.loadExternalText(editor.currentText)
        XCTAssertTrue(editor.canUndo)
        editor.loadExternalText(editor.currentText + "- [ ] Typed in free mode\n")
        XCTAssertFalse(editor.canUndo)
        XCTAssertFalse(editor.canRedo)
    }

    func testHistoryIsBounded() throws {
        let editor = makeEditor()
        let id = task(editor, "Pay rent").id
        for _ in 0..<(ListoEditor.maxUndoDepth + 20) { try editor.toggle(taskID: id) }
        var steps = 0
        while try editor.undo() != nil { steps += 1 }
        XCTAssertEqual(steps, ListoEditor.maxUndoDepth)
    }

    func testUndoRedoAreLoggedAndFormatted() throws {
        let editor = makeEditor()
        try editor.deleteTask(taskID: task(editor, "Pay rent").id)
        try editor.undo()
        try editor.redo()
        let log = try editor.readLog()
        XCTAssertEqual(log.map(\.event), [.deleted, .undone, .redone])
        XCTAssertEqual(LogFormatter.describe(log[1]), "undone — deleted: \"Pay rent\"")
        XCTAssertEqual(LogFormatter.describe(log[2]), "redone — deleted: \"Pay rent\"")
    }

    func testRevertsFieldRoundTripsAndOldLinesStillDecode() throws {
        let event = LogEvent(ts: Date(timeIntervalSince1970: 1_700_000_000), file: "x.md", event: .undone, taskID: "t_1", sectionPath: .path(["a"]),
                             text: "T", source: .app, interpretedBy: .userAction, reverts: .completed)
        let data = try JSONEncoder().encode(event)
        XCTAssertEqual(try JSONDecoder().decode(LogEvent.self, from: data), event)

        let legacy = try JSONEncoder().encode(LogEvent(file: "x.md", event: .deleted, taskID: "t_1", sectionPath: nil,
                                                       text: "T", source: .app, interpretedBy: .userAction))
        XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("reverts"))
        XCTAssertNil(try JSONDecoder().decode(LogEvent.self, from: legacy).reverts)
    }
}

final class BatchTests: XCTestCase {
    let text = "# a\n- [ ] One\n- [ ] Two\n- [ ] Three\n- [ ] Four\n"

    func testBatchIsOneUndoStep() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).md")
        let editor = ListoEditor(fileURL: url, initialText: text, autoPersist: false)
        let ids = editor.document.allTasksRecursive.filter { ["Two", "Three"].contains($0.text) }.map(\.id)
        try editor.performBatch { for id in ids { try editor.deleteTask(taskID: id) } }
        XCTAssertEqual(editor.currentText, "# a\n- [ ] One\n- [ ] Four\n")
        try editor.undo()
        XCTAssertEqual(editor.currentText, text)
        XCTAssertFalse(editor.canUndo)
        try editor.redo()
        XCTAssertEqual(editor.currentText, "# a\n- [ ] One\n- [ ] Four\n")
    }

    func testDisplayNeighbor() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).md")
        let editor = ListoEditor(fileURL: url, initialText: text, autoPersist: false)
        let tasks = editor.document.allTasksRecursive
        XCTAssertEqual(editor.displayNeighbor(of: tasks[1].id, direction: -1), tasks[0].id)
        XCTAssertNil(editor.displayNeighbor(of: tasks[0].id, direction: -1))
    }
}
