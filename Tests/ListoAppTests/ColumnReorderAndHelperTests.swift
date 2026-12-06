import XCTest
import ListoEngine
@testable import ListoApp

@MainActor
final class ColumnReorderAndHelperTests: XCTestCase {
    private func target(_ from: Int, _ translation: CGFloat, widths: [CGFloat] = [100, 100, 40]) -> Int {
        ColumnReorder.targetIndex(from: from, widths: widths, spacing: 10, translation: translation)
    }

    func testColumnPassesANeighbourAtItsMiddle() {
        XCTAssertEqual(target(0, 0), 0)
        XCTAssertEqual(target(0, 59), 0)
        XCTAssertEqual(target(0, 61), 1)
        XCTAssertEqual(target(0, 141), 2, "past the collapsed column's middle: 10+100+10+20")
        XCTAssertEqual(target(0, 9999), 2)
        XCTAssertEqual(target(2, -61), 1)
        XCTAssertEqual(target(2, -9999), 0)
    }

    /// The helper adds to the file as it is on disk now, not to the copy it
    /// read when the panel opened.
    func testHelperAddWritesOnTopOfTheCurrentFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("list.md")
        try "# Today\n\n- [ ] A\n".write(to: url, atomically: true, encoding: .utf8)

        let document = ListoFileDocument()
        document.text = "# Today\n\n"
        let controller = DocumentController(fileDocument: document, fileURL: url)
        XCTAssertTrue(MenuBarHelper.add("B", to: controller))

        let written = ListoParser.parse(try String(contentsOf: url, encoding: .utf8))
        XCTAssertEqual(written.sections.map(\.title), ["Today"])
        XCTAssertEqual(written.sections[0].tasks.map(\.text), ["A", "B"])
    }
}
