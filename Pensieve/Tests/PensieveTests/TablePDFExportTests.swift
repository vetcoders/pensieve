import PDFKit
import XCTest

@testable import Pensieve

@MainActor
final class TablePDFExportTests: XCTestCase {
  func testWideTablesKeepTheirLastColumnAndFollowingParagraphInNativePDF() async throws {
    let output = FileManager.default.temporaryDirectory
      .appendingPathComponent("PensieveTables-\(UUID().uuidString).pdf")
    defer { try? FileManager.default.removeItem(at: output) }
    var tableMarkdown = ""
    for width in [16, 64] {
      let header = (1...width).map { "Column-\($0)" }
      let separator = Array(repeating: "---", count: width)
      let values = Array(repeating: "12345678", count: width - 1) + ["END-\(width)"]
      for row in [header, separator, values] {
        tableMarkdown += "| " + row.joined(separator: " | ") + " |\n"
      }
      tableMarkdown += "\n"
    }
    let rawCells = String(repeating: "<td>12345678</td>", count: 32)
    tableMarkdown += """
      <div><section><table><tr>\(rawCells)<td><table><tr><td>RAWCELLEND</td></tr></table></td></tr></table></section></div>

      After all tables.
      """
    let html = MarkdownRenderer().render(tableMarkdown).body
    let document = PreviewDocument.make(
      body: html, css: "", fontSize: 16, skin: .graphite, baseURL: nil)
    let complete = expectation(description: "Native WebKit generated PDF")
    var exportError: Error?
    DocumentExport.writePDF(document: document, to: output) { result in
      if case .failure(let error) = result { exportError = error }
      complete.fulfill()
    }
    await fulfillment(of: [complete], timeout: 45)
    if let exportError { throw exportError }
    let pdf = try XCTUnwrap(PDFDocument(url: output))
    for marker in ["END-16", "END-64", "RAWCELLEND", "After all tables."] {
      let selection = try XCTUnwrap(
        pdf.findString(marker).first,
        "Missing PDF text: \(marker). Page: \(String(describing: pdf.page(at: 0)?.bounds(for: .mediaBox))). Text: \(pdf.string ?? "")"
      )
      let page = try XCTUnwrap(selection.pages.first)
      let bounds = selection.bounds(for: page)
      XCTAssertFalse(bounds.isEmpty)
      XCTAssertTrue(page.bounds(for: .mediaBox).contains(bounds), "\(marker) outside the page")
    }
  }
}
