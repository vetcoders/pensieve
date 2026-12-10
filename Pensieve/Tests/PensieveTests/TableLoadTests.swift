import XCTest

@testable import Pensieve

final class TableLoadTests: XCTestCase {
  func testTallWideAndAdjacentTablesPreserveEveryRowAndColumn() {
    func table(rows: Int, columns: Int, label: String) -> String {
      func row(_ cells: [String]) -> String { "| " + cells.joined(separator: " | ") + " |" }
      let header = row((1...columns).map { "H\($0)" })
      let delimiter = row(Array(repeating: "---", count: columns))
      let body = (1...rows).map { r in row((1...columns).map { "\(label)-\(r)-\($0)" }) }
      return ([header, delimiter] + body).joined(separator: "\n")
    }

    let small = (1...100).map { table(rows: 2, columns: 3, label: "small-\($0)") }
    let fixtures =
      [table(rows: 1000, columns: 12, label: "tall"), table(rows: 20, columns: 64, label: "wide")]
      + small
    let source = fixtures.joined(separator: "\n\n")
    XCTAssertEqual(TableNormalizer.normalize(source), source)
    let html = MarkdownRenderer().render(source).body
    XCTAssertEqual(html.components(separatedBy: "<table>").count - 1, 102)
    XCTAssertEqual(html.components(separatedBy: "</tr>").count - 1, 1_322)
    XCTAssertEqual(html.components(separatedBy: "</td>").count - 1, 13_880)
    for marker in ["tall-1000-12", "wide-20-64", "small-100-2-3"] {
      XCTAssertTrue(html.contains(">\(marker)</td>"), marker)
    }
  }
}
