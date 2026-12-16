import AppKit
import PDFKit
import UniformTypeIdentifiers
import WebKit

@MainActor
enum DocumentExport {
  static func exportHTML(
    session: DocumentSession,
    theme: ThemeManager.Theme,
    fontSize: CGFloat,
    themeManager: ThemeManager
  ) {
    guard session.hasEditableBuffer else { return }

    let panel = NSSavePanel()
    panel.allowedContentTypes = [.html]
    panel.canCreateDirectories = true
    panel.nameFieldStringValue = defaultExportFileName(for: session, fileExtension: "html")
    panel.prompt = "Export"

    guard panel.runModal() == .OK, let url = panel.url else { return }

    guard
      let document = renderDocument(
        session: session, theme: theme, fontSize: fontSize, themeManager: themeManager,
        htmlDestination: url)
    else { return }

    do {
      try document.html.write(to: url, atomically: true, encoding: .utf8)
    } catch {
      showExportFailure(title: "HTML Export Failed", error: error)
    }
  }

  static func exportPDF(
    session: DocumentSession,
    theme: ThemeManager.Theme,
    fontSize: CGFloat,
    themeManager: ThemeManager
  ) {
    guard
      let document = renderDocument(
        session: session,
        theme: theme,
        fontSize: fontSize,
        themeManager: themeManager
      )
    else { return }

    let panel = NSSavePanel()
    panel.allowedContentTypes = [.pdf]
    panel.canCreateDirectories = true
    panel.nameFieldStringValue = defaultExportFileName(for: session, fileExtension: "pdf")
    panel.prompt = "Export"

    guard panel.runModal() == .OK, let url = panel.url else { return }

    writePDF(document: document, to: url) { result in
      if case .failure(let error) = result {
        showExportFailure(title: "PDF Export Failed", error: error)
      }
    }
  }

  static func exportDOCX(
    session: DocumentSession,
    theme: ThemeManager.Theme,
    fontSize: CGFloat,
    themeManager: ThemeManager
  ) {
    guard
      let document = renderDocument(
        session: session,
        theme: theme,
        fontSize: fontSize,
        themeManager: themeManager
      )
    else { return }

    let panel = NSSavePanel()
    panel.allowedContentTypes = [UTType(filenameExtension: "docx") ?? .data]
    panel.canCreateDirectories = true
    panel.nameFieldStringValue = defaultExportFileName(for: session, fileExtension: "docx")
    panel.prompt = "Export"

    guard panel.runModal() == .OK, let outputURL = panel.url else { return }
    let html = document.html
    let baseURL = document.baseURL

    Task.detached(priority: .userInitiated) {
      let scopedAccess = outputURL.startAccessingSecurityScopedResource()
      defer {
        if scopedAccess { outputURL.stopAccessingSecurityScopedResource() }
      }
      do {
        let data = try DocumentTransfer.docxData(fromHTML: html, baseURL: baseURL)
        try data.write(to: outputURL, options: .atomic)
      } catch {
        await MainActor.run {
          showExportFailure(title: "Word Export Failed", error: error)
        }
      }
    }
  }

  static func renderDocument(
    session: DocumentSession,
    theme: ThemeManager.Theme,
    fontSize: CGFloat,
    themeManager: ThemeManager,
    htmlDestination: URL? = nil
  ) -> PreviewDocument? {
    guard session.hasEditableBuffer else { return nil }

    // `skin` carries a default so the pre-skin constructors kept compiling —
    // which silently made EVERY export a `.default` one. Two things followed
    // from that single omitted argument: the exported HTML carried the default
    // skin's CSS block (so Typewriter, Ink and Parchment reached no export path
    // at all — not PDF, not HTML, not DOCX), and `PreviewDocument.skin` came
    // back `.default`, whose `exportAppearanceName` is nil, so `PDFExportJob`
    // pinned nothing and the PDF followed the EXPORTING MAC's light/dark
    // setting. The skin the operator is reading is the skin she exports.
    let request = PreviewRenderRequest(
      markdown: session.text,
      fontSize: fontSize,
      theme: theme,
      skin: themeManager.skin,
      documentURL: session.url
    )
    let renderer = MarkdownRenderer(
      exportLinks: HTMLExportLinks(source: session.url, destination: htmlDestination))
    return PreviewPipeline(themeManager: themeManager, renderer: renderer)
      .makeDocument(for: request, standaloneHTML: htmlDestination != nil)
  }

  nonisolated static func defaultExportFileName(
    for session: DocumentSession,
    fileExtension: String
  ) -> String {
    let rawBase =
      session.url?.deletingPathExtension().lastPathComponent
      ?? (session.displayTitle as NSString).deletingPathExtension
    let trimmed = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)
    let fallback = trimmed.isEmpty ? "Untitled" : trimmed
    let sanitized =
      fallback
      .components(separatedBy: CharacterSet(charactersIn: "/:"))
      .joined(separator: "-")
    return "\(sanitized).\(fileExtension)"
  }

  /// Standard A4 portrait page dimensions in PDF points (210 × 297 mm at 72 pt/in).
  nonisolated static let pdfPortraitPageSize = CGSize(width: 595.28, height: 841.89)
  /// Standard A4 landscape page dimensions in PDF points used automatically
  /// when a wide table exceeds portrait content width.
  nonisolated static let pdfLandscapePageSize = CGSize(width: 841.89, height: 595.28)
  /// CSS layout viewport dimensions matching A4 at 96 DPI (scaled uniformly
  /// onto physical A4 PDF-point sheets during page assembly).
  nonisolated static let pdfPortraitLayoutSize = CGSize(width: 794, height: 1123)
  /// CSS layout viewport dimensions matching A4 landscape at 96 DPI.
  nonisolated static let pdfLandscapeLayoutSize = CGSize(width: 1123, height: 794)
  /// Floor for per-table CSS zoom when fitting extreme-column tables onto a
  /// landscape page; beyond this floor the page widens as a safety net so right
  /// columns are never clipped.
  nonisolated static let pdfMinimumTableScale: Double = 0.15

  struct PDFPageGeometry: Equatable, Sendable {
    let pageWidth: Double
    let pageHeight: Double
    let layoutWidth: Double
    let layoutHeight: Double
    let isLandscape: Bool
  }

  struct PDFPageBlock: Equatable, Sendable {
    let top: Double
    let bottom: Double
    let keepWithNext: Bool
  }

  struct PDFPageSlice: Equatable, Sendable {
    let top: Double
    let height: Double

    var bottom: Double { top + height }
  }

  enum PDFExportError: LocalizedError, Sendable {
    case invalidPDFSlice
    case failedToEncodePDF

    var errorDescription: String? {
      switch self {
      case .invalidPDFSlice:
        return "WebKit returned invalid PDF data for a paginated page slice."
      case .failedToEncodePDF:
        return "Failed to encode the combined multi-page PDF document."
      }
    }
  }

  /// Export-only stylesheet injected into the offscreen WebView before PDF
  /// capture. Carries print pagination rules (`@media print` as well as direct
  /// rules for `WKWebView.createPDF`, which renders screen media), removes the
  /// fixed-position skin backdrop so every page inherits the page background,
  /// expands `.markdown-body` to fill the chosen page width without dead right
  /// margins, and opens horizontal table scroll wrappers so no column clips.
  nonisolated static let pdfExportStylesheet = """
    html,
    body {
      background: var(--vc-preview-page-background) !important;
      height: auto !important;
      min-height: 0;
      overflow: visible !important;
    }

    body {
      padding: 28px !important;
    }

    body::before {
      display: none !important;
    }

    .markdown-body {
      max-width: none !important;
      margin: 0 !important;
      width: 100% !important;
    }

    .markdown-body .vc-table-scroll,
    .markdown-body div[data-vc-block]:has(table) {
      overflow: visible !important;
      max-width: none !important;
    }

    thead {
      display: table-header-group;
    }

    .markdown-body table th,
    .markdown-body thead th {
      letter-spacing: normal !important;
    }

    tfoot {
      display: table-footer-group;
    }

    tr,
    img,
    pre,
    blockquote {
      break-inside: avoid;
      page-break-inside: avoid;
    }

    h1,
    h2,
    h3,
    h4,
    h5,
    h6 {
      break-after: avoid;
      page-break-after: avoid;
    }

    @media print {
      thead {
        display: table-header-group;
      }

      tfoot {
        display: table-footer-group;
      }

      tr,
      img,
      pre,
      blockquote {
        break-inside: avoid;
        page-break-inside: avoid;
      }

      h1,
      h2,
      h3,
      h4,
      h5,
      h6 {
        break-after: avoid;
        page-break-after: avoid;
      }
    }
    """

  /// Injects `pdfExportStylesheet` into rendered preview HTML before loading it
  /// into the PDF export WebView so layout and pagination rules apply on the
  /// initial pass.
  nonisolated static func prepareHTMLForPDF(_ html: String) -> String {
    let styleBlock = "<style id=\"vc-pdf-export-style\">\n\(pdfExportStylesheet)\n</style>"
    if let headClose = html.range(of: "</head>", options: .caseInsensitive) {
      var prepared = html
      prepared.insert(contentsOf: "\n\(styleBlock)\n", at: headClose.lowerBound)
      return prepared
    }
    return "\(styleBlock)\n\(html)"
  }

  /// Picks A4 portrait for ordinary documents and switches to A4 landscape when
  /// the widest table exceeds the portrait CSS layout content column (with a
  /// 2 px subpixel-rounding tolerance).
  nonisolated static func resolvePageGeometry(
    maxTableWidth: Double,
    horizontalPadding: Double
  ) -> PDFPageGeometry {
    let portraitLayoutWidth = Double(pdfPortraitLayoutSize.width)
    let portraitLayoutHeight = Double(pdfPortraitLayoutSize.height)
    let clampedPadding = max(0, horizontalPadding)
    let portraitContentWidth = max(1, portraitLayoutWidth - clampedPadding)

    if maxTableWidth > portraitContentWidth + 2.0 {
      return PDFPageGeometry(
        pageWidth: Double(pdfLandscapePageSize.width),
        pageHeight: Double(pdfLandscapePageSize.height),
        layoutWidth: Double(pdfLandscapeLayoutSize.width),
        layoutHeight: Double(pdfLandscapeLayoutSize.height),
        isLandscape: true
      )
    }

    return PDFPageGeometry(
      pageWidth: Double(pdfPortraitPageSize.width),
      pageHeight: Double(pdfPortraitPageSize.height),
      layoutWidth: portraitLayoutWidth,
      layoutHeight: portraitLayoutHeight,
      isLandscape: false
    )
  }

  /// Partitions vertical document space `[0, contentHeight]` into consecutive
  /// page slices of height `<= pageHeight` that avoid cutting through atomic
  /// blocks (`tr`, headings, paragraphs, code blocks, images) and avoid leaving
  /// `keepWithNext` headers (`h1`–`h4`, `thead` rows) orphaned at page bottoms.
  nonisolated static func computePageSlices(
    contentHeight: Double,
    pageHeight: Double,
    blocks: [PDFPageBlock]
  ) -> [PDFPageSlice] {
    let safePageHeight = max(1.0, pageHeight)
    let safeContentHeight = max(1.0, contentHeight)

    if safeContentHeight <= safePageHeight + 1.0 {
      return [PDFPageSlice(top: 0, height: safePageHeight)]
    }

    let sortedBlocks =
      blocks
      .compactMap { block -> PDFPageBlock? in
        let top = max(0.0, block.top)
        let bottom = min(safeContentHeight, block.bottom)
        guard bottom > top else { return nil }
        return PDFPageBlock(top: top, bottom: bottom, keepWithNext: block.keepWithNext)
      }
      .sorted { lhs, rhs in
        if lhs.top != rhs.top { return lhs.top < rhs.top }
        return lhs.bottom < rhs.bottom
      }

    var slices: [PDFPageSlice] = []
    var currentTop = 0.0
    let epsilon = 0.5

    while currentTop + epsilon < safeContentHeight {
      let idealBottom = currentTop + safePageHeight
      if idealBottom >= safeContentHeight - epsilon {
        slices.append(PDFPageSlice(top: currentTop, height: safeContentHeight - currentTop))
        break
      }

      var candidateCut = idealBottom

      // If any atomic block straddles the ideal page boundary and starts below
      // the current page top, move the cut ahead of the earliest such block.
      let straddlingTops =
        sortedBlocks
        .filter { block in
          block.top > currentTop + epsilon
            && block.top < idealBottom - epsilon
            && block.bottom > idealBottom + epsilon
        }
        .map(\.top)
      if let earliestTop = straddlingTops.min() {
        candidateCut = earliestTop
      }

      // Avoid orphaning headings (h1-h4) or table headers at the bottom of a
      // page: if the last kept block wants to stay with the next block, pull
      // the page break above it (as long as the page still makes progress).
      while true {
        guard
          let lastKept = sortedBlocks.last(where: { block in
            block.top >= currentTop - epsilon && block.bottom <= candidateCut + epsilon
          }),
          lastKept.keepWithNext,
          lastKept.top > currentTop + epsilon
        else {
          break
        }
        candidateCut = lastKept.top
      }

      // Re-check for overlapping blocks after a keepWithNext pullback.
      let reStraddlingTops =
        sortedBlocks
        .filter { block in
          block.top > currentTop + epsilon
            && block.top < candidateCut - epsilon
            && block.bottom > candidateCut + epsilon
        }
        .map(\.top)
      if let earliestTop = reStraddlingTops.min() {
        candidateCut = earliestTop
      }

      // When breaking in a gap between blocks, place the cut cleanly inside the
      // whitespace gap (up to 12 pt) so neither page hugs the edge.
      var cutY = candidateCut
      if let previousBottom =
        sortedBlocks
        .filter({ $0.bottom <= candidateCut + epsilon })
        .map(\.bottom)
        .max(),
        candidateCut - previousBottom >= 2.0
      {
        cutY = previousBottom + min((candidateCut - previousBottom) / 2.0, 12.0)
      }

      // Guarantee forward progress even for a single oversized block taller
      // than one full page.
      if cutY <= currentTop + 1.0 {
        cutY = min(idealBottom, safeContentHeight)
      }

      slices.append(PDFPageSlice(top: currentTop, height: cutY - currentTop))
      currentTop = cutY
    }

    return slices
  }

  /// Places each captured WebKit PDF slice (in CSS-pixel coordinates) onto a
  /// fixed physical PDF-point page (`pageSize`, e.g. A4 `595.28 × 841.89 pt`)
  /// using one uniform, non-stretching scale derived from the layout sheet
  /// dimensions. Shorter slices (such as pages pulled back above a table row or
  /// the final page) stay top-aligned with the remaining lower area filled by
  /// `backgroundColor`, so every page keeps identical MediaBox dimensions and
  /// consistent typography without duplicating content from the next page.
  nonisolated static func composeFixedPagesPDF(
    slicePDFDatas: [Data],
    pageSize: CGSize,
    layoutWidth: Double,
    layoutHeight: Double,
    backgroundColor: CGColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
  ) throws -> Data {
    guard !slicePDFDatas.isEmpty, pageSize.width > 0, pageSize.height > 0 else {
      throw PDFExportError.invalidPDFSlice
    }

    let outputData = NSMutableData()
    var mediaBox = CGRect(origin: .zero, size: pageSize)
    guard
      let consumer = CGDataConsumer(data: outputData as CFMutableData),
      let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)
    else {
      throw PDFExportError.failedToEncodePDF
    }

    let safeLayoutWidth = max(1.0, layoutWidth)
    let safeLayoutHeight = max(1.0, layoutHeight)
    var renderedPages = 0

    for sliceData in slicePDFDatas {
      guard
        let provider = CGDataProvider(data: sliceData as CFData),
        let cgDocument = CGPDFDocument(provider),
        cgDocument.numberOfPages > 0
      else {
        throw PDFExportError.invalidPDFSlice
      }
      let pdfKitDocument = PDFDocument(data: sliceData)

      for pageNumber in 1...cgDocument.numberOfPages {
        guard let cgPage = cgDocument.page(at: pageNumber) else { continue }
        let sliceBox = cgPage.getBoxRect(.mediaBox)
        guard sliceBox.width > 0, sliceBox.height > 0 else {
          throw PDFExportError.invalidPDFSlice
        }

        context.beginPDFPage(nil)

        context.saveGState()
        context.setFillColor(backgroundColor)
        context.fill(mediaBox)
        context.restoreGState()

        let referenceWidth = max(safeLayoutWidth, Double(sliceBox.width))
        let referenceHeight = max(safeLayoutHeight, Double(sliceBox.height))
        let scale = min(
          Double(pageSize.width) / referenceWidth,
          Double(pageSize.height) / referenceHeight
        )
        let drawnHeight = Double(sliceBox.height) * scale
        let originY = max(0.0, Double(pageSize.height) - drawnHeight)

        context.saveGState()
        context.translateBy(x: 0, y: originY)
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -sliceBox.minX, y: -sliceBox.minY)
        context.drawPDFPage(cgPage)
        context.restoreGState()

        // `CGContext.drawPDFPage` copies page graphics/text but not `/Annots`.
        // Re-emit link annotations transformed into the fixed A4 sheet space so
        // hyperlinks remain clickable at their exact visual bounds.
        if let sourcePage = pdfKitDocument?.page(at: pageNumber - 1) {
          for annotation in sourcePage.annotations {
            guard let url = annotation.url ?? (annotation.action as? PDFActionURL)?.url else {
              continue
            }
            let srcBounds = annotation.bounds
            let destRect = CGRect(
              x: (srcBounds.minX - sliceBox.minX) * scale,
              y: originY + (srcBounds.minY - sliceBox.minY) * scale,
              width: srcBounds.width * scale,
              height: srcBounds.height * scale
            )
            let clipped = destRect.intersection(mediaBox)
            guard !clipped.isNull, !clipped.isEmpty else { continue }
            context.setURL(url as CFURL, for: clipped)
          }
        }

        context.endPDFPage()
        renderedPages += 1
      }
    }

    context.closePDF()

    guard renderedPages > 0, outputData.length > 0 else {
      throw PDFExportError.failedToEncodePDF
    }
    return outputData as Data
  }

  /// Parses a computed CSS `rgb(...)` / `rgba(...)` string into an sRGB
  /// `CGColor`, falling back to opaque white for transparent or unrecognized
  /// values.
  nonisolated static func parseCSSBackgroundColor(_ cssColor: String?) -> CGColor {
    let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    guard let raw = cssColor?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
      return white
    }
    guard let open = raw.firstIndex(of: "("), let close = raw.lastIndex(of: ")"), open < close
    else {
      return white
    }
    let prefix = raw[..<open].trimmingCharacters(in: .whitespaces)
    guard prefix == "rgb" || prefix == "rgba" else { return white }

    let inner = raw[raw.index(after: open)..<close]
    let parts =
      inner
      .replacingOccurrences(of: "/", with: " ")
      .split(whereSeparator: { $0 == "," || $0.isWhitespace })
      .compactMap { Double($0) }
    guard parts.count >= 3 else { return white }

    let alpha = parts.count >= 4 ? max(0.0, min(1.0, parts[3])) : 1.0
    guard alpha > 0.001 else { return white }

    let red = max(0.0, min(1.0, parts[0] / 255.0))
    let green = max(0.0, min(1.0, parts[1] / 255.0))
    let blue = max(0.0, min(1.0, parts[2] / 255.0))
    return CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
  }

  /// Renders `document` into a paginated PDF at `outputURL` using an offscreen
  /// `WKWebView` and `PDFKit.PDFDocument`.
  ///
  /// - Note: Platform limitation — `WKWebView.createPDF(configuration:)` always
  ///   emits an untagged PDF (`Tagged: no`). Lack of a PDF/UA structure tree
  ///   for assistive technologies is a limitation of WebKit's `createPDF` API
  ///   itself rather than an export configuration choice.
  static func writePDF(
    document: PreviewDocument,
    to outputURL: URL,
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    let job = PDFExportJob(document: document, outputURL: outputURL)
    activePDFJobs.append(job)
    job.start { result in
      activePDFJobs.removeAll { $0 === job }
      completion(result)
    }
  }

  private static var activePDFJobs: [PDFExportJob] = []

  private static func showExportFailure(title: String, error: Error) {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = error.localizedDescription
    alert.alertStyle = .warning
    alert.addButton(withTitle: "OK")
    alert.runModal()
  }
}

/// Offscreen WebKit PDF exporter.
///
/// Paginates tall documents by measuring DOM block/row bounds in JavaScript,
/// capturing non-overlapping page slices via `WKPDFConfiguration.rect`, and
/// combining them into a multi-page `PDFDocument` without requiring an
/// `NSWindow` or `NSPrintOperation`.
///
/// Known WebKit limitation: PDFs produced by `WKWebView.createPDF(configuration:)`
/// report `Tagged: no` (no PDF/UA tag tree for screen readers); WebKit does not
/// expose a tagged-PDF option on `WKPDFConfiguration`.
@MainActor
private final class PDFExportJob: NSObject, WKNavigationDelegate {
  private let document: PreviewDocument
  private let outputURL: URL
  private let webView: WKWebView
  private var completion: ((Result<Void, Error>) -> Void)?
  private var didFinish = false

  init(document: PreviewDocument, outputURL: URL) {
    self.document = document
    self.outputURL = outputURL
    self.webView = WKWebView(
      frame: NSRect(origin: .zero, size: DocumentExport.pdfPortraitLayoutSize))
    super.init()
    // An export is a sheet of paper, not a window. Left unpinned this offscreen
    // WebView follows the exporting MACHINE's setting, so the same document
    // printed from a dark Mac and a light one came out differently — and a
    // paired skin, whose page is white on both sides, would export a dark PDF
    // purely because of where it was exported from.
    webView.appearance = WindowChromeRecipe.exportAppearance(for: document.skin)
    webView.navigationDelegate = self
  }

  func start(completion: @escaping (Result<Void, Error>) -> Void) {
    self.completion = completion
    let preparedHTML = DocumentExport.prepareHTMLForPDF(document.html)
    webView.loadHTMLString(preparedHTML, baseURL: document.baseURL)
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard !didFinish else { return }
    didFinish = true

    Task { @MainActor in
      do {
        try await paginateAndWritePDF()
        finish(.success(()))
      } catch {
        finish(.failure(error))
      }
    }
  }

  private func paginateAndWritePDF() async throws {
    // Step 1: Wait for bundled/system fonts and measure widest top-level table
    // at A4 portrait width to decide portrait vs. landscape orientation.
    let initialMetrics = try await measureInitialTableMetrics()
    let geometry = DocumentExport.resolvePageGeometry(
      maxTableWidth: initialMetrics.maxTableWidth,
      horizontalPadding: initialMetrics.horizontalPadding
    )

    // Step 2: Resize the offscreen WebView when switching to landscape and wait
    // for WebContent to complete its layout pass at the new width.
    if geometry.isLandscape {
      try await resizeWebView(width: geometry.layoutWidth, height: geometry.layoutHeight)
    }

    // Step 3: Scale any top-level table wider than the page content column so
    // every column stays visible without stretching prose into a giant right
    // margin, then measure vertical content bounds and atomic block geometry.
    let layout = try await fitWideTablesAndMeasureLayout(geometry: geometry)

    // Step 4: Safety net for extreme tables that hit `pdfMinimumTableScale`
    // and still exceed the landscape layout width — lock body width to the
    // measured column so block heights stay valid, then widen the canvas so no
    // right column is ever clipped.
    if layout.effectivePageWidth > webView.frame.width + 0.5 {
      try await lockBodyWidth(geometry.layoutWidth)
      try await resizeWebView(width: layout.effectivePageWidth, height: geometry.layoutHeight)
    }

    // Step 5: Compute safe page slices in CSS layout space that never bisect
    // table rows or leave headings orphaned at page bottoms.
    let slices = DocumentExport.computePageSlices(
      contentHeight: layout.contentHeight,
      pageHeight: geometry.layoutHeight,
      blocks: layout.blocks
    )

    // Extend `body` min-height so the final slice capture never falls short of
    // its requested bounds.
    let requiredDocumentHeight = max(
      layout.contentHeight,
      (slices.last?.bottom ?? geometry.layoutHeight)
    )
    try await applyMinimumDocumentHeight(requiredDocumentHeight)

    // Step 6: Capture only each safe content slice from WebKit, then assemble
    // every slice (including single-page exports) onto fixed physical A4
    // PDF-point sheets without stretching or duplicating overflow content.
    var slicePDFDatas: [Data] = []
    slicePDFDatas.reserveCapacity(slices.count)
    for slice in slices {
      let rect = CGRect(
        x: 0,
        y: slice.top,
        width: layout.effectivePageWidth,
        height: slice.height
      )
      let sliceData = try await createPDFData(rect: rect)
      slicePDFDatas.append(sliceData)
    }

    let pageSize = CGSize(width: geometry.pageWidth, height: geometry.pageHeight)
    let outputData = try DocumentExport.composeFixedPagesPDF(
      slicePDFDatas: slicePDFDatas,
      pageSize: pageSize,
      layoutWidth: layout.effectivePageWidth,
      layoutHeight: geometry.layoutHeight,
      backgroundColor: layout.backgroundColor
    )
    guard PDFDocument(data: outputData) != nil else {
      throw DocumentExport.PDFExportError.failedToEncodePDF
    }
    try outputData.write(to: outputURL, options: .atomic)
  }

  private struct InitialTableMetrics {
    let maxTableWidth: Double
    let horizontalPadding: Double
  }

  private struct MeasuredLayout {
    let effectivePageWidth: Double
    let contentHeight: Double
    let blocks: [DocumentExport.PDFPageBlock]
    let backgroundColor: CGColor
  }

  private func measureInitialTableMetrics() async throws -> InitialTableMetrics {
    let result = try await webView.callAsyncJavaScript(
      """
      await document.fonts.ready;
      const body = document.body;
      const bodyStyle = getComputedStyle(body);
      const horizontalPadding =
        (parseFloat(bodyStyle.paddingLeft) || 0) + (parseFloat(bodyStyle.paddingRight) || 0);
      const topLevelTables = Array.from(document.querySelectorAll(".markdown-body table"))
        .filter((table) => !table.parentElement || !table.parentElement.closest("table"));

      let maxTableWidth = 0;
      for (const table of topLevelTables) {
        const rect = table.getBoundingClientRect();
        maxTableWidth = Math.max(maxTableWidth, rect.width, table.scrollWidth);
      }

      return {
        maxTableWidth: Math.ceil(maxTableWidth),
        horizontalPadding: horizontalPadding
      };
      """,
      arguments: [:],
      in: nil,
      contentWorld: .defaultClient
    )

    guard let dictionary = result as? [String: Any] else {
      return InitialTableMetrics(maxTableWidth: 0, horizontalPadding: 56)
    }
    let maxTableWidth = (dictionary["maxTableWidth"] as? NSNumber)?.doubleValue ?? 0
    let horizontalPadding = (dictionary["horizontalPadding"] as? NSNumber)?.doubleValue ?? 56
    return InitialTableMetrics(maxTableWidth: maxTableWidth, horizontalPadding: horizontalPadding)
  }

  private func resizeWebView(width: Double, height: Double) async throws {
    webView.setFrameSize(NSSize(width: width, height: height))
    webView.layoutSubtreeIfNeeded()
    // Poll clientWidth with setTimeout rather than requestAnimationFrame:
    // offscreen WKWebViews without an attached NSWindow (such as headless unit
    // tests) can throttle or suspend rAF callbacks.
    _ = try await webView.callAsyncJavaScript(
      """
      for (let attempt = 0; attempt < 25; attempt++) {
        if (Math.abs(document.documentElement.clientWidth - expectedWidth) <= 2) {
          break;
        }
        await new Promise((resolve) => setTimeout(resolve, 10));
      }
      void document.body.offsetHeight;
      return document.documentElement.clientWidth;
      """,
      arguments: ["expectedWidth": width],
      in: nil,
      contentWorld: .defaultClient
    )
  }

  private func fitWideTablesAndMeasureLayout(
    geometry: DocumentExport.PDFPageGeometry
  ) async throws -> MeasuredLayout {
    let result = try await webView.callAsyncJavaScript(
      """
      document.body.style.removeProperty("min-height");
      const bodyStyle = getComputedStyle(document.body);
      const padLeft = parseFloat(bodyStyle.paddingLeft) || 0;
      const padRight = parseFloat(bodyStyle.paddingRight) || 0;
      const padBottom = parseFloat(bodyStyle.paddingBottom) || 0;
      const availableWidth = Math.max(1, targetPageWidth - padLeft - padRight);
      const maxAtomicHeight = targetPageHeight * 0.85;

      const topLevelTables = Array.from(document.querySelectorAll(".markdown-body table"))
        .filter((table) => !table.parentElement || !table.parentElement.closest("table"));

      const tableScaleMap = new Map();
      for (const table of topLevelTables) {
        const rect = table.getBoundingClientRect();
        const naturalWidth = Math.max(rect.width, table.scrollWidth);
        if (naturalWidth > availableWidth + 0.5) {
          let scale = Math.max(minTableScale, availableWidth / naturalWidth);
          table.style.minWidth = "0";
          table.style.maxWidth = "none";
          table.style.width = Math.ceil(naturalWidth) + "px";
          table.style.zoom = String(scale);
          void table.offsetHeight;

          const scaledRect = table.getBoundingClientRect();
          if (scaledRect.width > availableWidth + 0.5 && scale > minTableScale) {
            scale = Math.max(minTableScale, scale * (availableWidth / scaledRect.width));
            table.style.zoom = String(scale);
            void table.offsetHeight;
          }
          tableScaleMap.set(table, scale);
        }
      }

      void document.body.offsetHeight;

      let effectivePageWidth = targetPageWidth;
      for (const table of topLevelTables) {
        const right = table.getBoundingClientRect().right + padRight;
        if (right > effectivePageWidth + 0.5) {
          effectivePageWidth = Math.ceil(right);
        }
      }

      const scrollY = window.scrollY || 0;
      const blocks = [];
      const pushBlock = (top, bottom, keepWithNext) => {
        if (!Number.isFinite(top) || !Number.isFinite(bottom)) return;
        if (bottom <= top + 0.5) return;
        blocks.push({ top, bottom, keepWithNext: Boolean(keepWithNext) });
      };

      const pushLineRects = (element) => {
        const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
        let textNode = walker.nextNode();
        let added = false;
        while (textNode) {
          if (textNode.nodeValue && textNode.nodeValue.trim().length > 0) {
            const range = document.createRange();
            range.selectNodeContents(textNode);
            for (const lineRect of range.getClientRects()) {
              if (lineRect.height > 0.5) {
                pushBlock(lineRect.top + scrollY, lineRect.bottom + scrollY, false);
                added = true;
              }
            }
          }
          textNode = walker.nextNode();
        }
        return added;
      };

      const atomicBlockquotes = new Set();
      for (const quote of document.querySelectorAll(".markdown-body blockquote")) {
        if (quote.closest("table")) continue;
        if (quote.querySelector("table")) continue;
        const rect = quote.getBoundingClientRect();
        if (rect.height > 0 && rect.height <= maxAtomicHeight) {
          atomicBlockquotes.add(quote);
          pushBlock(rect.top + scrollY, rect.bottom + scrollY, false);
        }
      }

      const isInsideAtomicBlockquote = (el) => {
        let parent = el.parentElement;
        while (parent) {
          if (atomicBlockquotes.has(parent)) return true;
          parent = parent.parentElement;
        }
        return false;
      };

      for (const table of topLevelTables) {
        const tableRect = table.getBoundingClientRect();
        const tableTop = tableRect.top + scrollY;
        const tableBottom = tableRect.bottom + scrollY;
        const scale = tableScaleMap.get(table) || 1;
        const rows = Array.from(table.querySelectorAll("tr"))
          .filter((row) => !row.parentElement || !row.parentElement.closest("tr"));

        for (const row of rows) {
          const rowRect = row.getBoundingClientRect();
          let top = rowRect.top + scrollY;
          let bottom = rowRect.bottom + scrollY;
          if (top < tableTop - 2 || bottom > tableBottom + 2) {
            top = tableTop + row.offsetTop * scale;
            bottom = top + row.offsetHeight * scale;
          }
          const isHeaderRow = Boolean(row.closest("thead"));
          pushBlock(top, bottom, isHeaderRow);
        }
      }

      const selector = [
        ".markdown-body h1",
        ".markdown-body h2",
        ".markdown-body h3",
        ".markdown-body h4",
        ".markdown-body h5",
        ".markdown-body h6",
        ".markdown-body p",
        ".markdown-body pre",
        ".markdown-body li",
        ".markdown-body img",
        ".markdown-body svg",
        ".markdown-body hr",
        ".markdown-body .mermaid",
        ".markdown-body .vc-math-display"
      ].join(", ");

      for (const el of document.querySelectorAll(selector)) {
        if (el.closest("table")) continue;
        if (isInsideAtomicBlockquote(el)) continue;

        const tag = el.tagName;
        if (tag === "LI" && el.querySelector("p, ul, ol, table, pre, blockquote")) {
          continue;
        }
        if ((tag === "IMG" || tag === "SVG") && el.closest("pre, .mermaid")) {
          continue;
        }

        const rect = el.getBoundingClientRect();
        if (rect.height <= 0.5) continue;

        if (/^H[1-6]$/.test(tag)) {
          pushBlock(rect.top + scrollY, rect.bottom + scrollY, /^H[1-4]$/.test(tag));
        } else if (tag === "PRE" || tag === "P" || tag === "LI") {
          if (rect.height <= maxAtomicHeight) {
            pushBlock(rect.top + scrollY, rect.bottom + scrollY, false);
          } else if (!pushLineRects(el)) {
            pushBlock(rect.top + scrollY, rect.bottom + scrollY, false);
          }
        } else {
          pushBlock(rect.top + scrollY, rect.bottom + scrollY, false);
        }
      }

      let maxBlockBottom = 0;
      for (const b of blocks) {
        if (b.bottom > maxBlockBottom) maxBlockBottom = b.bottom;
      }
      const bodyRect = document.body.getBoundingClientRect();
      const article = document.querySelector(".markdown-body");
      const articleBottom = article ? article.getBoundingClientRect().bottom + scrollY : 0;
      const contentHeight = Math.ceil(
        Math.max(
          bodyRect.bottom + scrollY,
          articleBottom + padBottom,
          maxBlockBottom + padBottom,
          1
        )
      );

      return {
        effectivePageWidth,
        contentHeight,
        blocks,
        backgroundColor: bodyStyle.backgroundColor || ""
      };
      """,
      arguments: [
        "targetPageWidth": geometry.layoutWidth,
        "targetPageHeight": geometry.layoutHeight,
        "minTableScale": DocumentExport.pdfMinimumTableScale,
      ],
      in: nil,
      contentWorld: .defaultClient
    )

    let defaultBackground = DocumentExport.parseCSSBackgroundColor(nil)
    guard let dictionary = result as? [String: Any] else {
      return MeasuredLayout(
        effectivePageWidth: geometry.layoutWidth,
        contentHeight: geometry.layoutHeight,
        blocks: [],
        backgroundColor: defaultBackground
      )
    }

    let effectivePageWidth =
      (dictionary["effectivePageWidth"] as? NSNumber)?.doubleValue ?? geometry.layoutWidth
    let contentHeight =
      (dictionary["contentHeight"] as? NSNumber)?.doubleValue ?? geometry.layoutHeight
    let backgroundColor = DocumentExport.parseCSSBackgroundColor(
      dictionary["backgroundColor"] as? String)
    let rawBlocks = dictionary["blocks"] as? [[String: Any]] ?? []
    let blocks = rawBlocks.compactMap { item -> DocumentExport.PDFPageBlock? in
      guard
        let top = (item["top"] as? NSNumber)?.doubleValue,
        let bottom = (item["bottom"] as? NSNumber)?.doubleValue
      else {
        return nil
      }
      let keepWithNext = (item["keepWithNext"] as? NSNumber)?.boolValue ?? false
      return DocumentExport.PDFPageBlock(top: top, bottom: bottom, keepWithNext: keepWithNext)
    }

    return MeasuredLayout(
      effectivePageWidth: max(geometry.layoutWidth, effectivePageWidth),
      contentHeight: max(1, contentHeight),
      blocks: blocks,
      backgroundColor: backgroundColor
    )
  }

  private func lockBodyWidth(_ width: Double) async throws {
    _ = try await webView.callAsyncJavaScript(
      """
      document.body.style.width = Math.ceil(lockedWidth) + "px";
      void document.body.offsetHeight;
      return document.body.getBoundingClientRect().width;
      """,
      arguments: ["lockedWidth": width],
      in: nil,
      contentWorld: .defaultClient
    )
  }

  private func applyMinimumDocumentHeight(_ height: Double) async throws {
    _ = try await webView.callAsyncJavaScript(
      """
      document.body.style.setProperty("min-height", Math.ceil(requiredHeight) + "px", "important");
      void document.body.offsetHeight;
      return document.body.getBoundingClientRect().height;
      """,
      arguments: ["requiredHeight": height],
      in: nil,
      contentWorld: .defaultClient
    )
  }

  private func createPDFData(rect: CGRect?) async throws -> Data {
    let configuration = WKPDFConfiguration()
    configuration.rect = rect
    return try await withCheckedThrowingContinuation { continuation in
      webView.createPDF(configuration: configuration) { result in
        continuation.resume(with: result)
      }
    }
  }

  func webView(
    _ webView: WKWebView,
    didFail navigation: WKNavigation!,
    withError error: Error
  ) {
    finish(.failure(error))
  }

  func webView(
    _ webView: WKWebView,
    didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    finish(.failure(error))
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    let error = NSError(
      domain: WKError.errorDomain, code: WKError.webContentProcessTerminated.rawValue)
    finish(.failure(error))
  }

  private func finish(_ result: Result<Void, Error>) {
    webView.navigationDelegate = nil
    let callback = completion
    completion = nil
    callback?(result)
  }
}
