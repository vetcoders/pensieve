import AppKit
import Foundation
import XCTest

@testable import Pensieve

final class DOCXTableExportTests: XCTestCase {
  func testStressSuiteMarkdownAndHTMLPathsEmitExpectedOOXMLTables() throws {
    let markdown = makeStressFixture()

    let markdownDocx = try DocumentTransfer.docxData(fromMarkdown: markdown)
    try assertStressSuiteDOCX(markdownDocx, label: "fromMarkdown")

    let renderedHTML =
      "<!doctype html><html><body>\(MarkdownRenderer().render(markdown).body)</body></html>"
    let htmlDocx = try DocumentTransfer.docxData(fromHTML: renderedHTML, baseURL: nil)
    try assertStressSuiteDOCX(htmlDocx, label: "fromHTML")
  }

  func testT01BasicGFMTableStructureAndHeaderMetadata() throws {
    let markdown = """
      | Name | Role |
      | --- | --- |
      | Ada | Architect |
      | Lin | Engineer |
      """

    let root = try parsedDocumentRoot(from: try DocumentTransfer.docxData(fromMarkdown: markdown))
    let tables = descendants(of: root, localName: "tbl")
    XCTAssertEqual(tables.count, 1)

    let table = try XCTUnwrap(tables.first)
    XCTAssertEqual(descendants(of: table, localName: "gridCol").count, 2)
    XCTAssertFalse(descendants(of: table, localName: "tblBorders").isEmpty)
    XCTAssertFalse(descendants(of: table, localName: "tblCellMar").isEmpty)

    let rows = directChildren(of: table, localName: "tr")
    XCTAssertEqual(rows.count, 3)
    XCTAssertFalse(descendants(of: rows[0], localName: "tblHeader").isEmpty)
    XCTAssertTrue(descendants(of: rows[1], localName: "tblHeader").isEmpty)
    XCTAssertEqual(descendants(of: table, localName: "cantSplit").count, 3)

    let headerCells = directChildren(of: rows[0], localName: "tc")
    XCTAssertEqual(headerCells.count, 2)
    XCTAssertFalse(descendants(of: headerCells[0], localName: "shd").isEmpty)
    try assertEveryCellHasParagraph(in: root)
  }

  func testT02ColumnAlignmentsEmitParagraphJustification() throws {
    let markdown = """
      | Left | Center | Right |
      | :--- | :---: | ---: |
      | L1 | C1 | R1 |
      """

    let root = try parsedDocumentRoot(from: try DocumentTransfer.docxData(fromMarkdown: markdown))
    let table = try XCTUnwrap(descendants(of: root, localName: "tbl").first)
    let rows = directChildren(of: table, localName: "tr")
    XCTAssertEqual(rows.count, 2)

    let bodyCells = directChildren(of: rows[1], localName: "tc")
    XCTAssertEqual(bodyCells.count, 3)
    XCTAssertEqual(firstAttributeValue(in: bodyCells[0], element: "jc", attribute: "val"), "left")
    XCTAssertEqual(firstAttributeValue(in: bodyCells[1], element: "jc", attribute: "val"), "center")
    XCTAssertEqual(firstAttributeValue(in: bodyCells[2], element: "jc", attribute: "val"), "right")
  }

  func testT03InlineFormattingInsideTableCells() throws {
    let markdown = """
      | Style | Sample |
      | --- | --- |
      | Bold | **strong** |
      | Italic | *emphasis* |
      | Strike | ~~removed~~ |
      | Code | `inline_fn()` |
      | Link | [Docs](https://example.com/docs) |
      """

    let docx = try DocumentTransfer.docxData(fromMarkdown: markdown)
    let root = try parsedDocumentRoot(from: docx)
    let table = try XCTUnwrap(descendants(of: root, localName: "tbl").first)
    let rows = directChildren(of: table, localName: "tr")
    XCTAssertEqual(rows.count, 6)

    XCTAssertFalse(
      descendants(of: directChildren(of: rows[1], localName: "tc")[1], localName: "b").isEmpty)
    XCTAssertFalse(
      descendants(of: directChildren(of: rows[2], localName: "tc")[1], localName: "i").isEmpty)
    XCTAssertFalse(
      descendants(of: directChildren(of: rows[3], localName: "tc")[1], localName: "strike").isEmpty
    )

    let codeCell = directChildren(of: rows[4], localName: "tc")[1]
    XCTAssertEqual(
      firstAttributeValue(in: codeCell, element: "rFonts", attribute: "ascii"), "Menlo")
    XCTAssertFalse(descendants(of: codeCell, localName: "shd").isEmpty)

    let linkCell = directChildren(of: rows[5], localName: "tc")[1]
    XCTAssertFalse(descendants(of: linkCell, localName: "hyperlink").isEmpty)

    let relsData = try XCTUnwrap(
      OfficeOpenXMLDocument.partData(named: "word/_rels/document.xml.rels", from: docx))
    let relsXML = String(decoding: relsData, as: UTF8.self)
    XCTAssertTrue(relsXML.contains("https://example.com/docs"))
  }

  func testT04EscapedPipesRemainInsideSingleCell() throws {
    let markdown = """
      | Expression | Meaning |
      | --- | --- |
      | `a \\| b` | bitwise \\| or |
      """

    let root = try parsedDocumentRoot(from: try DocumentTransfer.docxData(fromMarkdown: markdown))
    let table = try XCTUnwrap(descendants(of: root, localName: "tbl").first)
    XCTAssertEqual(descendants(of: table, localName: "gridCol").count, 2)

    let bodyRow = directChildren(of: table, localName: "tr")[1]
    let cells = directChildren(of: bodyRow, localName: "tc")
    XCTAssertEqual(cells.count, 2)
    XCTAssertEqual(cells[0].stringValue, "a | b")
    XCTAssertEqual(cells[1].stringValue, "bitwise | or")
  }

  func testT07EmptyAndRaggedCellsAlwaysContainParagraph() throws {
    let markdown = """
      | A | B | C |
      | --- | --- | --- |
      | | middle | |
      | only-first |
      """

    let root = try parsedDocumentRoot(from: try DocumentTransfer.docxData(fromMarkdown: markdown))
    let table = try XCTUnwrap(descendants(of: root, localName: "tbl").first)
    XCTAssertEqual(descendants(of: table, localName: "gridCol").count, 3)

    let rows = directChildren(of: table, localName: "tr")
    XCTAssertEqual(rows.count, 3)
    for row in rows {
      XCTAssertEqual(directChildren(of: row, localName: "tc").count, 3)
    }
    try assertEveryCellHasParagraph(in: root)
  }

  func testT10WideSixteenColumnTablePreservesAllColumns() throws {
    let headers = (1...16).map { "Col\($0)" }
    let separator = Array(repeating: "---", count: 16)
    let values = (1...15).map { "V\($0)" } + ["END-16"]
    let markdown = [headers, separator, values]
      .map { "| " + $0.joined(separator: " | ") + " |" }
      .joined(separator: "\n")

    let root = try parsedDocumentRoot(from: try DocumentTransfer.docxData(fromMarkdown: markdown))
    let table = try XCTUnwrap(descendants(of: root, localName: "tbl").first)
    XCTAssertEqual(descendants(of: table, localName: "gridCol").count, 16)

    let bodyCells = directChildren(
      of: directChildren(of: table, localName: "tr")[1], localName: "tc")
    XCTAssertEqual(bodyCells.count, 16)
    XCTAssertEqual(bodyCells.last?.stringValue, "END-16")
  }

  func testT12AndT13TablesInsideBlockQuoteAndListStayRealTables() throws {
    let markdown = """
      > Quoted lead-in
      >
      > | Q1 | Q2 |
      > | --- | --- |
      > | qA | qB |

      - List lead-in

        | L1 | L2 |
        | --- | --- |
        | lA | lB |
      """

    let root = try parsedDocumentRoot(from: try DocumentTransfer.docxData(fromMarkdown: markdown))
    let tables = descendants(of: root, localName: "tbl")
    XCTAssertEqual(tables.count, 2)
    XCTAssertFalse(descendants(of: tables[0], localName: "tblInd").isEmpty)
    XCTAssertFalse(descendants(of: tables[1], localName: "tblInd").isEmpty)
    XCTAssertTrue(tables[0].stringValue?.contains("qB") == true)
    XCTAssertTrue(tables[1].stringValue?.contains("lB") == true)
  }

  func testT14TableInsideFencedCodeBlockDoesNotBecomeWordTable() throws {
    let markdown = """
      Before code.

      ```markdown
      | Fake | Table |
      | --- | --- |
      | 1 | 2 |
      ```

      After code.
      """

    let fromMarkdownRoot = try parsedDocumentRoot(
      from: try DocumentTransfer.docxData(fromMarkdown: markdown)
    )
    XCTAssertEqual(descendants(of: fromMarkdownRoot, localName: "tbl").count, 0)
    XCTAssertTrue(fromMarkdownRoot.stringValue?.contains("| Fake | Table |") == true)

    let html =
      "<!doctype html><html><body>\(MarkdownRenderer().render(markdown).body)</body></html>"
    let fromHTMLRoot = try parsedDocumentRoot(
      from: try DocumentTransfer.docxData(fromHTML: html, baseURL: nil)
    )
    XCTAssertEqual(descendants(of: fromHTMLRoot, localName: "tbl").count, 0)
    XCTAssertTrue(fromHTMLRoot.stringValue?.contains("| Fake | Table |") == true)
  }

  func testT17LineBreaksAndRawHTMLTableColspanRowspan() throws {
    let markdown = """
      | Multiline | Note |
      | --- | --- |
      | Line 1<br>Line 2 | ok |

      <table>
        <thead>
          <tr><th colspan="2">Summary</th><th>Status</th></tr>
        </thead>
        <tbody>
          <tr><td rowspan="2">Group A</td><td style="text-align:center">Item 1</td><td align="right">OK</td></tr>
          <tr><td>Item 2</td><td>Done</td></tr>
        </tbody>
      </table>
      """

    let root = try parsedDocumentRoot(from: try DocumentTransfer.docxData(fromMarkdown: markdown))
    let tables = descendants(of: root, localName: "tbl")
    XCTAssertEqual(tables.count, 2)

    // First table: <br> inside GFM cell becomes <w:br/>
    XCTAssertFalse(descendants(of: tables[0], localName: "br").isEmpty)

    // Second table: raw HTML table with colspan="2" and rowspan="2"
    let htmlTable = tables[1]
    XCTAssertEqual(descendants(of: htmlTable, localName: "gridCol").count, 3)

    let rows = directChildren(of: htmlTable, localName: "tr")
    XCTAssertEqual(rows.count, 3)
    XCTAssertFalse(descendants(of: rows[0], localName: "tblHeader").isEmpty)

    let headerCells = directChildren(of: rows[0], localName: "tc")
    XCTAssertEqual(headerCells.count, 2)
    XCTAssertEqual(
      firstAttributeValue(in: headerCells[0], element: "gridSpan", attribute: "val"), "2")

    let firstBodyCells = directChildren(of: rows[1], localName: "tc")
    XCTAssertEqual(firstBodyCells.count, 3)
    XCTAssertEqual(
      firstAttributeValue(in: firstBodyCells[0], element: "vMerge", attribute: "val"),
      "restart"
    )
    XCTAssertEqual(
      firstAttributeValue(in: firstBodyCells[1], element: "jc", attribute: "val"),
      "center"
    )
    XCTAssertEqual(
      firstAttributeValue(in: firstBodyCells[2], element: "jc", attribute: "val"),
      "right"
    )

    let secondBodyCells = directChildren(of: rows[2], localName: "tc")
    XCTAssertEqual(secondBodyCells.count, 3)
    let continuationVMerge = descendants(of: secondBodyCells[0], localName: "vMerge")
    XCTAssertEqual(continuationVMerge.count, 1)
    XCTAssertNil(attributeValue(named: "val", on: continuationVMerge[0]))

    try assertEveryCellHasParagraph(in: root)
  }

  func testWordDocumentParserSafelyReadsExportedTables() throws {
    let markdown = """
      # Report

      | Metric | Value |
      | :--- | ---: |
      | Latency | **12ms** |
      | Errors | 0 |
      """

    let docx = try DocumentTransfer.docxData(fromMarkdown: markdown)
    let roundTripped = try OfficeOpenXMLDocument.readMarkdown(docx)

    XCTAssertTrue(roundTripped.contains("# Report"), roundTripped)
    XCTAssertTrue(roundTripped.contains("| Metric | Value |"), roundTripped)
    XCTAssertTrue(roundTripped.contains("| :--- | ---: |"), roundTripped)
    XCTAssertTrue(roundTripped.contains("| Latency | **12ms** |"), roundTripped)
    XCTAssertTrue(roundTripped.contains("| Errors | 0 |"), roundTripped)
  }

  func testAttributedStringWriterStillSupportsNSTextTableBlock() throws {
    let table = NSTextTable()
    table.numberOfColumns = 2

    func makeCellParagraph(_ text: String, row: Int, col: Int) -> NSAttributedString {
      let block = NSTextTableBlock(
        table: table,
        startingRow: row,
        rowSpan: 1,
        startingColumn: col,
        columnSpan: 1
      )
      let style = NSMutableParagraphStyle()
      style.textBlocks = [block]
      return NSAttributedString(
        string: text + "\n",
        attributes: [.paragraphStyle: style, .font: NSFont.systemFont(ofSize: 12)]
      )
    }

    let attributed = NSMutableAttributedString()
    attributed.append(makeCellParagraph("Header A", row: 0, col: 0))
    attributed.append(makeCellParagraph("Header B", row: 0, col: 1))
    attributed.append(makeCellParagraph("Value 1", row: 1, col: 0))
    attributed.append(makeCellParagraph("Value 2", row: 1, col: 1))

    let docx = try OfficeOpenXMLDocument.write(attributed)
    let root = try parsedDocumentRoot(from: docx)
    let tables = descendants(of: root, localName: "tbl")
    XCTAssertEqual(tables.count, 1)
    XCTAssertEqual(descendants(of: tables[0], localName: "gridCol").count, 2)
    try assertEveryCellHasParagraph(in: root)
  }

  func testRowspanCoveredEmptyRowAndEmptyTableBehavior() throws {
    let html = """
      <table>
        <tr><td rowspan="2">A</td></tr>
        <tr></tr>
        <tr><td>B</td></tr>
      </table>
      """
    let root = try parsedDocumentRoot(
      from: try DocumentTransfer.docxData(fromHTML: html, baseURL: nil))
    let tables = descendants(of: root, localName: "tbl")
    XCTAssertEqual(tables.count, 1)

    let table = try XCTUnwrap(tables.first)
    XCTAssertEqual(descendants(of: table, localName: "gridCol").count, 1)

    let rows = directChildren(of: table, localName: "tr")
    XCTAssertEqual(rows.count, 3)

    let row0Cells = directChildren(of: rows[0], localName: "tc")
    XCTAssertEqual(row0Cells.count, 1)
    XCTAssertEqual(row0Cells[0].stringValue, "A")
    XCTAssertEqual(
      firstAttributeValue(in: row0Cells[0], element: "vMerge", attribute: "val"), "restart")

    let row1Cells = directChildren(of: rows[1], localName: "tc")
    XCTAssertEqual(row1Cells.count, 1)
    let row1Merge = descendants(of: row1Cells[0], localName: "vMerge")
    XCTAssertEqual(row1Merge.count, 1)
    XCTAssertNil(attributeValue(named: "val", on: row1Merge[0]))

    let row2Cells = directChildren(of: rows[2], localName: "tc")
    XCTAssertEqual(row2Cells.count, 1)
    XCTAssertEqual(row2Cells[0].stringValue, "B")
    try assertEveryCellHasParagraph(in: root)

    // A table with only empty <tr></tr> and no columns must still emit no table.
    let emptyRoot = try parsedDocumentRoot(
      from: try DocumentTransfer.docxData(fromHTML: "<table><tr></tr></table>", baseURL: nil))
    XCTAssertTrue(descendants(of: emptyRoot, localName: "tbl").isEmpty)
  }

  func testHTMLRowspanZeroAndPositiveSpansStayWithinOwnRowGroup() throws {
    let html = """
      <table>
        <tbody>
          <tr><td rowspan="0">A</td><td>B</td></tr>
          <tr><td>C</td></tr>
        </tbody>
        <tbody>
          <tr><td>D</td><td>E</td></tr>
        </tbody>
      </table>
      """
    let root = try parsedDocumentRoot(
      from: try DocumentTransfer.docxData(fromHTML: html, baseURL: nil))
    let table = try XCTUnwrap(descendants(of: root, localName: "tbl").first)
    XCTAssertEqual(descendants(of: table, localName: "gridCol").count, 2)

    let rows = directChildren(of: table, localName: "tr")
    XCTAssertEqual(rows.count, 3)

    let row1Cells = directChildren(of: rows[1], localName: "tc")
    XCTAssertEqual(row1Cells.count, 2)
    XCTAssertEqual(descendants(of: row1Cells[0], localName: "vMerge").count, 1)
    XCTAssertEqual(row1Cells[1].stringValue, "C")

    let row2Cells = directChildren(of: rows[2], localName: "tc")
    XCTAssertEqual(row2Cells.count, 2)
    XCTAssertTrue(descendants(of: row2Cells[0], localName: "vMerge").isEmpty)
    XCTAssertEqual(row2Cells[0].stringValue, "D")
    XCTAssertEqual(row2Cells[1].stringValue, "E")
    try assertEveryCellHasParagraph(in: root)
  }

  func testHTMLInlineCodePreservesMultipleSpacesAndFullNamedEntitiesDecode() throws {
    let html = """
      <table>
        <tr><th>Code</th><th>Entities</th><th>Image</th></tr>
        <tr>
          <td><code>a  b</code></td>
          <td>&copy; &eacute; &Eacute;</td>
          <td><img alt="&copy; caf&eacute;" src="x.png"></td>
        </tr>
      </table>
      """
    let root = try parsedDocumentRoot(
      from: try DocumentTransfer.docxData(fromHTML: html, baseURL: nil))
    let table = try XCTUnwrap(descendants(of: root, localName: "tbl").first)
    let bodyRow = directChildren(of: table, localName: "tr")[1]
    let cells = directChildren(of: bodyRow, localName: "tc")
    XCTAssertEqual(cells.count, 3)
    XCTAssertEqual(cells[0].stringValue, "a  b")
    XCTAssertEqual(cells[1].stringValue, "© é É")
    XCTAssertEqual(cells[2].stringValue, "© café")
  }

  func testDOCXImportHandlesGridBeforeAndCodeRunsContainingBackticks() throws {
    let xml = """
      <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
      <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        <w:body>
          <w:tbl>
            <w:tr>
              <w:tc><w:p><w:r><w:t>Name</w:t></w:r></w:p></w:tc>
              <w:tc><w:p><w:r><w:t>Amount</w:t></w:r></w:p></w:tc>
            </w:tr>
            <w:tr>
              <w:trPr><w:gridBefore w:val="1"/></w:trPr>
              <w:tc><w:p><w:r><w:t>42</w:t></w:r></w:p></w:tc>
            </w:tr>
          </w:tbl>
          <w:p>
            <w:r>
              <w:rPr><w:rFonts w:ascii="Menlo" w:hAnsi="Menlo"/></w:rPr>
              <w:t xml:space="preserve">a`b</w:t>
            </w:r>
            <w:r><w:t xml:space="preserve"> and </w:t></w:r>
            <w:r>
              <w:rPr><w:rFonts w:ascii="Menlo" w:hAnsi="Menlo"/></w:rPr>
              <w:t xml:space="preserve">`edge`</w:t>
            </w:r>
          </w:p>
          <w:p>
            <w:r>
              <w:rPr><w:rFonts w:ascii="Menlo" w:hAnsi="Menlo"/></w:rPr>
              <w:t xml:space="preserve">a</w:t>
            </w:r>
            <w:r>
              <w:rPr><w:rFonts w:ascii="Menlo" w:hAnsi="Menlo"/><w:b/></w:rPr>
              <w:t xml:space="preserve">b</w:t>
            </w:r>
          </w:p>
          <w:p>
            <w:r>
              <w:rPr><w:rFonts w:ascii="Menlo" w:hAnsi="Menlo"/></w:rPr>
              <w:t xml:space="preserve"> spaced </w:t>
            </w:r>
          </w:p>
        </w:body>
      </w:document>
      """
    let imported = try OfficeOpenXMLDocument.readMarkdown(documentXML: Data(xml.utf8))
    XCTAssertTrue(imported.contains("| Name | Amount |"), imported)
    XCTAssertTrue(imported.contains("|  | 42 |"), imported)
    XCTAssertTrue(imported.contains("``a`b``"), imported)
    XCTAssertTrue(imported.contains("`` `edge` ``"), imported)
    XCTAssertTrue(imported.contains("`ab`"), imported)
    XCTAssertFalse(imported.contains("`a``b`"), imported)
    XCTAssertTrue(imported.contains("`  spaced  `"), imported)
  }

  // MARK: - Stress Fixture & XML Assertions

  private func makeStressFixture() -> String {
    let t10Header = (1...16).map { "C\($0)" }.joined(separator: " | ")
    let t10Sep = Array(repeating: "---", count: 16).joined(separator: " | ")
    let t10Row = ((1...15).map { "v\($0)" } + ["END-16"]).joined(separator: " | ")

    return """
      # Table Stress T01-T18

      ## T01 Basic
      | Key | Value |
      | --- | --- |
      | Alpha | 1 |

      ## T02 Alignment
      | Left | Center | Right |
      | :--- | :---: | ---: |
      | a | b | c |

      ## T03 Inline
      | Kind | Text |
      | --- | --- |
      | Mix | **bold** *italic* ~~strike~~ `code` [link](https://example.com) |

      ## T04 Escaped Pipe
      | Pattern | Note |
      | --- | --- |
      | a \\| b | pipe kept |

      ## T07 Empty Cells
      | H1 | H2 | H3 |
      | --- | --- | --- |
      | | filled | |

      ## T10 Wide 16 Columns
      | \(t10Header) |
      | \(t10Sep) |
      | \(t10Row) |

      ## T12 Table in Blockquote
      > Quote text
      >
      > | Q1 | Q2 |
      > | --- | --- |
      > | x | y |

      ## T13 Table in List
      - List item

        | L1 | L2 |
        | --- | --- |
        | m | n |

      ## T14 Table Inside Code Block (Must Not Become w:tbl)
      ```markdown
      | CodeCol1 | CodeCol2 |
      | --- | --- |
      | not | table |
      ```

      ---

      ## T17 Multiline and Raw HTML Table
      | Cell | Detail |
      | --- | --- |
      | First<br>Second | ok |

      <table>
        <thead>
          <tr><th colspan="2">Merged Header</th><th>State</th></tr>
        </thead>
        <tbody>
          <tr><td rowspan="2">SpanRow</td><td>R1C2</td><td>Active</td></tr>
          <tr><td>R2C2</td><td>Closed</td></tr>
        </tbody>
      </table>
      """
  }

  private func assertStressSuiteDOCX(_ docx: Data, label: String) throws {
    XCTAssertEqual(Array(docx.prefix(2)), [0x50, 0x4B], "\(label): must be ZIP")
    let root = try parsedDocumentRoot(from: docx)

    // 10 real tables: T01, T02, T03, T04, T07, T10, T12, T13, T17 (GFM), T17 (HTML).
    // T14 is inside a fenced code block and MUST NOT be counted as a <w:tbl>.
    let tables = descendants(of: root, localName: "tbl")
    XCTAssertEqual(tables.count, 10, "\(label): expected 10 tables, got \(tables.count)")

    XCTAssertGreaterThanOrEqual(
      descendants(of: root, localName: "tblHeader").count,
      10,
      "\(label): every table header row must carry <w:tblHeader/>"
    )
    XCTAssertTrue(
      descendants(of: root, localName: "jc").contains {
        attributeValue(named: "val", on: $0) == "center"
      },
      "\(label): missing center alignment"
    )
    XCTAssertTrue(
      descendants(of: root, localName: "jc").contains {
        attributeValue(named: "val", on: $0) == "right"
      },
      "\(label): missing right alignment"
    )
    XCTAssertTrue(
      descendants(of: root, localName: "gridSpan").contains {
        attributeValue(named: "val", on: $0) == "2"
      },
      "\(label): missing gridSpan=2"
    )
    XCTAssertTrue(
      descendants(of: root, localName: "vMerge").contains {
        attributeValue(named: "val", on: $0) == "restart"
      },
      "\(label): missing vMerge restart"
    )
    XCTAssertTrue(
      descendants(of: root, localName: "vMerge").contains {
        attributeValue(named: "val", on: $0) == nil
      },
      "\(label): missing vMerge continuation"
    )
    XCTAssertFalse(
      tables.contains { $0.stringValue?.contains("CodeCol1") == true },
      "\(label): T14 fenced code block must never become a <w:tbl>"
    )
    XCTAssertTrue(
      root.stringValue?.contains("CodeCol1") == true,
      "\(label): T14 code block text must still be preserved"
    )

    try assertEveryCellHasParagraph(in: root)
  }

  private func parsedDocumentRoot(from docx: Data) throws -> XMLElement {
    let xmlData = try XCTUnwrap(
      OfficeOpenXMLDocument.partData(named: "word/document.xml", from: docx))
    let document = try XMLDocument(data: xmlData, options: [])
    return try XCTUnwrap(document.rootElement())
  }

  private func assertEveryCellHasParagraph(in root: XMLElement) throws {
    let cells = descendants(of: root, localName: "tc")
    XCTAssertFalse(cells.isEmpty)
    for cell in cells {
      let paragraphs = directChildren(of: cell, localName: "p")
      XCTAssertFalse(paragraphs.isEmpty, "OOXML forbids empty <w:tc> without a <w:p> child")
    }
  }

  private func nodeLocalName(_ node: XMLNode) -> String {
    if let local = node.localName, !local.isEmpty { return local }
    return node.name?.split(separator: ":").last.map(String.init) ?? ""
  }

  private func directChildren(of element: XMLElement, localName name: String) -> [XMLElement] {
    (element.children ?? []).compactMap { child in
      guard let childElement = child as? XMLElement, nodeLocalName(childElement) == name else {
        return nil
      }
      return childElement
    }
  }

  private func descendants(of element: XMLElement, localName name: String) -> [XMLElement] {
    var matches: [XMLElement] = []
    for child in element.children ?? [] {
      guard let childElement = child as? XMLElement else { continue }
      if nodeLocalName(childElement) == name {
        matches.append(childElement)
      }
      matches.append(contentsOf: descendants(of: childElement, localName: name))
    }
    return matches
  }

  private func attributeValue(named name: String, on element: XMLElement) -> String? {
    element.attributes?.first { nodeLocalName($0) == name }?.stringValue
  }

  private func firstAttributeValue(
    in element: XMLElement,
    element targetLocalName: String,
    attribute attributeName: String
  ) -> String? {
    descendants(of: element, localName: targetLocalName)
      .compactMap { attributeValue(named: attributeName, on: $0) }
      .first
  }
}
