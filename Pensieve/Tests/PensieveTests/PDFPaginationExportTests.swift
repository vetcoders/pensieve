import PDFKit
import XCTest

@testable import Pensieve

@MainActor
final class PDFPaginationExportTests: XCTestCase {
  func testPDFExportStylesheetContainsPrintPaginationRules() {
    let sampleHTML = """
      <!DOCTYPE html>
      <html><head><meta charset="utf-8"><style id="vc-preview-style"></style></head>
      <body><article class="markdown-body"><p>Hello</p></article></body></html>
      """
    let prepared = DocumentExport.prepareHTMLForPDF(sampleHTML)

    XCTAssertTrue(prepared.contains("<style id=\"vc-pdf-export-style\">"))
    XCTAssertTrue(prepared.contains("@media print"))
    XCTAssertTrue(prepared.contains("display: table-header-group"))
    XCTAssertTrue(prepared.contains("break-inside: avoid"))
    XCTAssertTrue(prepared.contains("page-break-inside: avoid"))
    XCTAssertTrue(prepared.contains("break-after: avoid"))
    XCTAssertTrue(prepared.contains("page-break-after: avoid"))

    let styleRange = prepared.range(of: "<style id=\"vc-pdf-export-style\">")
    let headCloseRange = prepared.range(of: "</head>")
    XCTAssertNotNil(styleRange)
    XCTAssertNotNil(headCloseRange)
    if let styleRange, let headCloseRange {
      XCTAssertLessThan(styleRange.lowerBound, headCloseRange.lowerBound)
    }
  }

  func testPageGeometrySwitchesToLandscapeOnlyWhenWideTableExceedsPortraitColumn() {
    let narrow = DocumentExport.resolvePageGeometry(maxTableWidth: 680, horizontalPadding: 56)
    XCTAssertFalse(narrow.isLandscape)
    XCTAssertEqual(narrow.pageWidth, Double(DocumentExport.pdfPortraitPageSize.width))
    XCTAssertEqual(narrow.pageHeight, Double(DocumentExport.pdfPortraitPageSize.height))

    // Exact portrait column width + subpixel rounding stays in portrait.
    let exactFit = DocumentExport.resolvePageGeometry(maxTableWidth: 740, horizontalPadding: 56)
    XCTAssertFalse(exactFit.isLandscape)

    // A wide 16-column table switches the document to A4 landscape.
    let wide = DocumentExport.resolvePageGeometry(maxTableWidth: 1480, horizontalPadding: 56)
    XCTAssertTrue(wide.isLandscape)
    XCTAssertEqual(wide.pageWidth, Double(DocumentExport.pdfLandscapePageSize.width))
    XCTAssertEqual(wide.pageHeight, Double(DocumentExport.pdfLandscapePageSize.height))
  }

  func testComputePageSlicesAvoidsCuttingTableRowsAndOrphanedHeadings() throws {
    // 1. Short document -> single full page slice.
    let shortSlices = DocumentExport.computePageSlices(
      contentHeight: 320,
      pageHeight: 1123,
      blocks: [
        DocumentExport.PDFPageBlock(top: 28, bottom: 72, keepWithNext: true),
        DocumentExport.PDFPageBlock(top: 84, bottom: 290, keepWithNext: false),
      ]
    )
    XCTAssertEqual(shortSlices.count, 1)
    XCTAssertEqual(shortSlices.first?.top, 0)
    XCTAssertEqual(shortSlices.first?.height, 1123)

    // 2. Table row straddling y = 1000 and an orphaned heading right above it.
    let blocks: [DocumentExport.PDFPageBlock] = [
      DocumentExport.PDFPageBlock(top: 20, bottom: 920, keepWithNext: false),
      // Heading sits near the bottom; next row crosses y = 1000.
      DocumentExport.PDFPageBlock(top: 940, bottom: 970, keepWithNext: true),
      DocumentExport.PDFPageBlock(top: 980, bottom: 1040, keepWithNext: false),
      DocumentExport.PDFPageBlock(top: 1040, bottom: 1500, keepWithNext: false),
    ]
    let multiSlices = DocumentExport.computePageSlices(
      contentHeight: 1520,
      pageHeight: 1000,
      blocks: blocks
    )
    XCTAssertEqual(multiSlices.count, 2)
    let firstBreak = try XCTUnwrap(multiSlices.first?.bottom)
    // Break must happen between the first block (920) and the heading (940),
    // so the heading moves onto page 2 together with its following row.
    XCTAssertGreaterThanOrEqual(firstBreak, 920)
    XCTAssertLessThanOrEqual(firstBreak, 940)
    XCTAssertEqual(multiSlices[1].top, firstBreak, accuracy: 0.01)

    // 3. Oversized single block taller than one full page still makes progress.
    let oversizedSlices = DocumentExport.computePageSlices(
      contentHeight: 2500,
      pageHeight: 1000,
      blocks: [DocumentExport.PDFPageBlock(top: 0, bottom: 2500, keepWithNext: false)]
    )
    XCTAssertEqual(oversizedSlices.count, 3)
    for slice in oversizedSlices {
      XCTAssertLessThanOrEqual(slice.height, 1000.5)
    }
  }

  func testShortDocumentExportsAsSinglePagePDF() async throws {
    let markdown = """
      # Short Export Note

      This concise document easily fits on one page without spilling onto a blank second sheet.

      | Key | Value |
      | --- | --- |
      | Mode | Single-Page |
      | Status | Verified |
      """

    let pdf = try await renderAndLoadPDF(markdown: markdown)

    XCTAssertEqual(pdf.pageCount, 1, "Short document must produce exactly 1 PDF page")
    let page = try XCTUnwrap(pdf.page(at: 0))
    let mediaBox = page.bounds(for: .mediaBox)
    XCTAssertLessThanOrEqual(mediaBox.height, 1200, "Page height must stay within standard bounds")
    XCTAssertGreaterThan(mediaBox.height, mediaBox.width, "Narrow document should stay portrait")

    for marker in ["Short Export Note", "Single-Page", "Verified"] {
      try assertMarkerVisibleOnPage(marker, in: pdf)
    }
  }

  func testMultiTableTallDocumentPaginatesIntoMultipleStandardHeightPages() async throws {
    var sections: [String] = ["# Multi-Table Stress Report\n\nSTART-MARKER-ALPHA"]
    for tableIndex in 1...12 {
      var section = "## Section \(tableIndex)\n\n"
      section += "Narrative intro for section \(tableIndex) verifying pagination flow.\n\n"
      section += "| Row | Metric | Owner | Notes |\n"
      section += "| --- | --- | --- | --- |\n"
      for rowIndex in 1...10 {
        let marker =
          (tableIndex == 6 && rowIndex == 5)
          ? "MIDDLE-MARKER-BETA"
          : "S\(tableIndex)-R\(rowIndex)"
        let metric = tableIndex * 100 + rowIndex
        section += "| \(marker) | \(metric) | Team-\(tableIndex) | Observation row \(rowIndex) |\n"
      }
      sections.append(section)
    }
    sections.append("## Closing Summary\n\nEND-MARKER-OMEGA")

    let markdown = sections.joined(separator: "\n\n")
    let pdf = try await renderAndLoadPDF(markdown: markdown)

    XCTAssertGreaterThan(
      pdf.pageCount, 2,
      "Tall multi-table document must paginate across multiple pages, not one poster"
    )

    for pageIndex in 0..<pdf.pageCount {
      let page = try XCTUnwrap(pdf.page(at: pageIndex))
      let mediaBox = page.bounds(for: .mediaBox)
      XCTAssertGreaterThan(mediaBox.width, 0)
      XCTAssertGreaterThan(mediaBox.height, 0)
      XCTAssertLessThanOrEqual(
        mediaBox.height, 1200,
        "Page \(pageIndex + 1) height \(mediaBox.height) exceeds standard page bound"
      )
    }

    let startPageIndex = try assertMarkerVisibleOnPage("START-MARKER-ALPHA", in: pdf)
    _ = try assertMarkerVisibleOnPage("MIDDLE-MARKER-BETA", in: pdf)
    let endPageIndex = try assertMarkerVisibleOnPage("END-MARKER-OMEGA", in: pdf)

    XCTAssertEqual(startPageIndex, 0, "Opening marker should appear on the first page")
    XCTAssertGreaterThan(
      endPageIndex, startPageIndex,
      "Closing marker should appear on a later page than the opening marker"
    )
  }

  func testWideSixteenColumnTableKeepsAllColumnsWithoutClippingOnPaginatedPDF() async throws {
    let columnCount = 16
    let header = ["Row"] + (2..<columnCount).map { String(format: "C%02d", $0) } + ["Tail"]
    let separator = Array(repeating: "---", count: columnCount)
    var rows: [[String]] = [header, separator]
    for rowIndex in 1...3 {
      let rowID = String(format: "R%02d", rowIndex)
      let tailID = String(format: "END-%02d", rowIndex)
      let middle = (2..<columnCount).map { col in
        String(format: "V%02d-%02d-DATA", rowIndex, col)
      }
      rows.append([rowID] + middle + [tailID])
    }

    let tableMarkdown = rows.map { "| " + $0.joined(separator: " | ") + " |" }.joined(
      separator: "\n")
    let markdown = """
      # T10 Wide Table Export

      Prose paragraph above the 16-column matrix verifying readable layout without dead right margin.

      \(tableMarkdown)

      Closing paragraph after the 16-column table.
      """

    let pdf = try await renderAndLoadPDF(markdown: markdown)

    XCTAssertGreaterThanOrEqual(pdf.pageCount, 1)
    let firstPage = try XCTUnwrap(pdf.page(at: 0))
    let mediaBox = firstPage.bounds(for: .mediaBox)
    XCTAssertGreaterThan(
      mediaBox.width, mediaBox.height,
      "16-column wide table should switch PDF orientation to landscape"
    )
    XCTAssertLessThanOrEqual(mediaBox.width, 1200, "Landscape page width should stay A4-bounded")
    XCTAssertLessThanOrEqual(mediaBox.height, 1200, "Landscape page height should stay A4-bounded")

    for marker in [
      "R01", "R02", "R03", "C08", "END-01", "END-02", "END-03",
      "Closing paragraph after the 16-column table.",
    ] {
      try assertMarkerVisibleOnPage(marker, in: pdf)
    }
  }

  // MARK: - Helpers

  private func renderAndLoadPDF(
    markdown: String,
    skin: PensieveTheme = .graphite
  ) async throws -> PDFDocument {
    let output = FileManager.default.temporaryDirectory
      .appendingPathComponent("PensievePDFPagination-\(UUID().uuidString).pdf")
    defer { try? FileManager.default.removeItem(at: output) }

    let bodyHTML = MarkdownRenderer().render(markdown).body
    let document = PreviewDocument.make(
      body: bodyHTML,
      css: "",
      fontSize: 16,
      skin: skin,
      baseURL: nil
    )

    let complete = expectation(description: "Paginated PDF export completed")
    var exportError: Error?
    DocumentExport.writePDF(document: document, to: output) { result in
      if case .failure(let error) = result { exportError = error }
      complete.fulfill()
    }
    await fulfillment(of: [complete], timeout: 45)
    if let exportError { throw exportError }

    return try XCTUnwrap(PDFDocument(url: output), "Failed to open exported PDF at \(output.path)")
  }

  @discardableResult
  private func assertMarkerVisibleOnPage(
    _ marker: String,
    in pdf: PDFDocument,
    file: StaticString = #filePath,
    line: UInt = #line
  ) throws -> Int {
    let preview = String((pdf.string ?? "").prefix(400))
      .replacingOccurrences(of: "\n", with: " ⏎ ")
    let selection = try XCTUnwrap(
      pdf.findString(marker).first,
      "Missing PDF text: \(marker). Pages: \(pdf.pageCount). Text preview: \(preview)",
      file: file,
      line: line
    )
    let page = try XCTUnwrap(selection.pages.first, file: file, line: line)
    let bounds = selection.bounds(for: page)
    XCTAssertFalse(bounds.isEmpty, "Empty bounds for \(marker)", file: file, line: line)
    XCTAssertTrue(
      page.bounds(for: .mediaBox).contains(bounds),
      "\(marker) bounds \(bounds) extend outside mediaBox \(page.bounds(for: .mediaBox))",
      file: file,
      line: line
    )
    return pdf.index(for: page)
  }
}
