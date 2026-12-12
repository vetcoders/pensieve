import XCTest

@testable import Pensieve

final class DocumentExportTests: XCTestCase {
  @MainActor
  func testRenderDocumentBuildsStandalonePreviewHTMLForActiveSession() {
    let sourceURL = URL(fileURLWithPath: "/tmp/pensieve-export/Daily.md")
    let session = DocumentSession(
      document: DocumentRef(id: sourceURL),
      text: "# Daily\n\nSee [[Index]] and $x+y$.",
      isDirty: false
    )

    let document = DocumentExport.renderDocument(
      session: session,
      theme: .markdown,
      fontSize: 16,
      themeManager: ThemeManager()
    )

    XCTAssertNotNil(document)
    XCTAssertTrue(document?.html.contains("<base href=\"file:///tmp/pensieve-export/\">") == true)
    XCTAssertTrue(document?.html.contains("<h1") == true)
    XCTAssertTrue(document?.html.contains("class=\"wikilink\"") == true)
    XCTAssertTrue(document?.html.contains("data-vc-math=\"inline\"") == true)
    XCTAssertTrue(document?.html.contains("--vc-font-size: 16px") == true)
  }

  @MainActor
  func testHTMLSaveKeepsMarkdownAndHTMLReferencesPortable() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let notes = directory.appendingPathComponent("My notes", isDirectory: true)
    let exports = directory.appendingPathComponent("exports", isDirectory: true)
    try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
    let image = notes.appendingPathComponent("image.png")
    try Data([1, 2, 3]).write(to: image)
    let destination = exports.appendingPathComponent("report.html")
    let session = DocumentSession(
      document: DocumentRef(id: notes.appendingPathComponent("source.md")),
      text: """
        ![image](image.png) [more](other.md?x=1#here) [here](#here) [web](https://example.com/)

        <div><img src='image.png'><a href="other.md">Other</a></div>

        Text <img src=image.png>.

        `<img src="example.png">`
        """, isDirty: false)
    let document = try XCTUnwrap(
      DocumentExport.renderDocument(
        session: session, theme: .markdown, fontSize: 16, themeManager: ThemeManager(),
        htmlDestination: destination))
    let base = try XCTUnwrap(document.baseURL)
    XCTAssertEqual(base.relativeString, "./../My%20notes/")
    XCTAssertTrue(document.html.contains("<base href=\"\(base.relativeString)\">"))
    XCTAssertFalse(document.html.contains(directory.path))
    XCTAssertTrue(document.bodyHTML.contains("src=\"image.png\""))
    XCTAssertTrue(document.bodyHTML.contains("href=\"other.md?x=1#here\""))
    XCTAssertTrue(document.bodyHTML.contains("href=\"./../exports/report.html#here\""))
    XCTAssertTrue(document.bodyHTML.contains("href=\"https://example.com/\""))
    XCTAssertTrue(document.bodyHTML.contains("<img src='image.png'>"))
    XCTAssertTrue(document.bodyHTML.contains("<a href=\"other.md\">"))
    XCTAssertTrue(document.bodyHTML.contains("<img src=image.png>"))
    try document.html.write(to: destination, atomically: true, encoding: .utf8)
    let moved = directory.appendingPathExtension("moved")
    try FileManager.default.moveItem(at: directory, to: moved)
    defer { try? FileManager.default.removeItem(at: moved) }
    let movedDestination = moved.appendingPathComponent("exports/report.html")
    let movedBase = try XCTUnwrap(URL(string: base.relativeString, relativeTo: movedDestination))
    let movedImage = try XCTUnwrap(URL(string: "image.png", relativeTo: movedBase))
    XCTAssertEqual(try Data(contentsOf: movedImage.absoluteURL), Data([1, 2, 3]))
  }

  func testRelativeReferencesResolveFromTheFileURLTheBrowserOpens() throws {
    // Foundation's filesystem standardization may shorten /private/tmp to /tmp.
    // Browsers resolve a relative URL against the spelling in their address bar.
    let temporary = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
    let users = URL(fileURLWithPath: "/Users", isDirectory: true)
    for (notes, exports) in [(temporary, users), (users, temporary)] {
      let source = notes.appendingPathComponent("source.md")
      let destination = exports.appendingPathComponent("export.html")
      let links = try XCTUnwrap(HTMLExportLinks(source: source, destination: destination))
      let base = try XCTUnwrap(URL(string: links.baseURL.relativeString, relativeTo: destination))
      let actual = try XCTUnwrap(URL(string: "image.png", relativeTo: base))
      let anchor = try XCTUnwrap(URL(string: links.reference("#here"), relativeTo: base))
      XCTAssertEqual(
        anchor.absoluteURL.standardized, URL(string: destination.absoluteString + "#here"))
      XCTAssertEqual(actual.absoluteURL.standardized, notes.appendingPathComponent("image.png"))
    }
  }

  @MainActor
  func testHTMLSavePreservesResourcesAndLocalNavigationWithPortableBase() throws {
    let source = URL(fileURLWithPath: "/tmp/example/notes/note.md")
    let destination = URL(fileURLWithPath: "/tmp/example/export/note.html")
    let session = DocumentSession(
      document: DocumentRef(id: source),
      text: """
        <script src="chart.js">const html = "<img src='unchanged.png'>"; const value = "</style>";</script>

        <video poster="covers/film.jpg"></video>
        <div style="background-image:url('inline.png')"></div>
        <style>.wall { background: url(wall.png) }</style>
        <a href='#details'>Details</a><area href="?q=1#here">

        <picture><source srcset="data:image/gif;base64,ABCD 1x, large.webp 2x"><img src="small.png" srcset="small.png, large.png 640w, https://example.com/image.jpg 2x"></picture>
        """, isDirty: false)
    let document = try XCTUnwrap(
      DocumentExport.renderDocument(
        session: session, theme: .markdown, fontSize: 16, themeManager: ThemeManager(),
        htmlDestination: destination))
    XCTAssertEqual(document.baseURL?.relativeString, "./../notes/")
    XCTAssertTrue(document.bodyHTML.contains("src=\"chart.js\""))
    XCTAssertTrue(document.bodyHTML.contains("const html = \"<img src='unchanged.png'>\""))
    XCTAssertTrue(
      document.bodyHTML.contains("srcset=\"data:image/gif;base64,ABCD 1x, large.webp 2x\""))
    XCTAssertTrue(
      document.bodyHTML.contains(
        "srcset=\"small.png, large.png 640w, https://example.com/image.jpg 2x\""))
    XCTAssertTrue(document.bodyHTML.contains("poster=\"covers/film.jpg\""))
    XCTAssertTrue(document.bodyHTML.contains("background-image:url('inline.png')"))
    XCTAssertTrue(document.bodyHTML.contains("background: url(wall.png)"))
    XCTAssertTrue(document.bodyHTML.contains("href='./../export/note.html#details'"))
    XCTAssertTrue(document.bodyHTML.contains("href=\"./../export/note.html?q=1#here\""))
  }

  /// A browser decodes `&#35;here` to the same fragment-only link as `#here`.
  /// Under the export's base element both must name the exported document, or
  /// the link leaves for the source directory.
  func testFragmentAndQueryLinksSpelledAsCharacterReferencesStayInTheDocument() throws {
    let links = try XCTUnwrap(
      HTMLExportLinks(
        source: URL(fileURLWithPath: "/tmp/example/notes/note.md"),
        destination: URL(fileURLWithPath: "/tmp/example/export/note.html")))
    let here = "./../export/note.html"
    for value in ["&#35;a", "&#035;a", "&#x23;a", "&#X0023;a", "&num;a", "&#35a"] {
      XCTAssertEqual(
        links.rawHTML("<a href=\"\(value)\">x</a>"), "<a href=\"\(here)\(value)\">x</a>", value)
    }
    for value in ["&#63;q=1", "&#x3f;q", "&#X3F;q", "&quest;q"] {
      XCTAssertEqual(
        links.rawHTML("<area href='\(value)'>"), "<area href='\(here)\(value)'>", value)
    }
    // Other characters, however similar their spelling, are ordinary paths.
    for value in ["&#350;.html", "&#x23a;.html", "&#x3fa;.html", "&amp;a", "&num", "&numero;a"] {
      let html = "<a href=\"\(value)\">x</a>"
      XCTAssertEqual(links.rawHTML(html), html, value)
    }
  }

  @MainActor
  func testHTMLSaveInSourceDirectoryAndUntitledBuffersUsesBrowserBase() throws {
    let source = URL(fileURLWithPath: "/tmp/example/note.md")
    let destination = source.deletingPathExtension().appendingPathExtension("html")
    let saved = DocumentSession(
      document: DocumentRef(id: source), text: "![image](image.png)", isDirty: false)
    let untitled = DocumentSession.untitled(title: "Unsaved.md")
    for session in [saved, untitled] {
      let document = try XCTUnwrap(
        DocumentExport.renderDocument(
          session: session, theme: .markdown, fontSize: 16, themeManager: ThemeManager(),
          htmlDestination: destination))
      XCTAssertNil(document.baseURL)
      XCTAssertFalse(document.html.contains("<base "))
      if session.url != nil { XCTAssertTrue(document.bodyHTML.contains("src=\"image.png\"")) }
    }
  }

  func testDefaultExportFileNameReplacesMarkdownExtension() {
    let sourceURL = URL(fileURLWithPath: "/tmp/My Note.md")
    let session = DocumentSession(document: DocumentRef(id: sourceURL), text: "", isDirty: false)

    XCTAssertEqual(
      DocumentExport.defaultExportFileName(for: session, fileExtension: "html"),
      "My Note.html"
    )
    XCTAssertEqual(
      DocumentExport.defaultExportFileName(for: session, fileExtension: "pdf"),
      "My Note.pdf"
    )
    XCTAssertEqual(
      DocumentExport.defaultExportFileName(for: session, fileExtension: "docx"),
      "My Note.docx"
    )
  }

  func testDefaultExportFileNameFallsBackForUntitledBuffers() {
    let session = DocumentSession.untitled(title: "Scratch/Today.md")

    XCTAssertEqual(
      DocumentExport.defaultExportFileName(for: session, fileExtension: "html"),
      "Scratch-Today.html"
    )
  }

  /// THE PIN. `renderDocument` built its request without `skin:`, and the
  /// parameter carries a default — so every export composed the `.default`
  /// surface no matter what the operator was reading. That one omission is the
  /// whole of "Typewriter/Ink/Parchment never reach ANY export path": the HTML
  /// carries the wrong skin block, and `PreviewDocument.skin` comes back
  /// `.default`, whose `exportAppearanceName` is nil — so `PDFExportJob` pins
  /// no appearance and the PDF follows whichever Mac ran the export.
  @MainActor
  func testExportComposesTheSkinTheOperatorIsReading() throws {
    let session = DocumentSession(
      document: DocumentRef(id: URL(fileURLWithPath: "/tmp/pensieve-export/Skinned.md")),
      text: "# Skinned",
      isDirty: false
    )
    let themeManager = ThemeManager(
      defaults: makeEphemeralDefaults(prefix: "DocumentExportSkin"))
    themeManager.skin = .typewriter

    let document = DocumentExport.renderDocument(
      session: session,
      theme: .markdown,
      fontSize: 16,
      themeManager: themeManager
    )

    XCTAssertEqual(
      document?.skin, .typewriter,
      "the export was composed for the default surface while the operator was reading"
        + " Typewriter — the skin never reached the exported bytes")
    // The consequence the reader can hold in her hand: Typewriter is a PAIRED
    // skin, whose page is white on both sides, so the export must be pinned to
    // Aqua rather than inheriting the exporting Mac's dark setting.
    XCTAssertEqual(
      WindowChromeRecipe.exportAppearance(for: try XCTUnwrap(document?.skin))?.name, .aqua,
      "a paired skin must pin the export appearance; nil here means the PDF follows the"
        + " machine it was exported from")
  }

  /// THE CONTROL LEG. The unpinned surface must STAY unpinned: `.default` is
  /// deliberately appearance-following, and a fix that pinned every export would
  /// break the established look instead of extending it.
  @MainActor
  func testTheDefaultSurfaceStillFollowsTheExportingMac() throws {
    let session = DocumentSession(
      document: DocumentRef(id: URL(fileURLWithPath: "/tmp/pensieve-export/Plain.md")),
      text: "# Plain",
      isDirty: false
    )
    let themeManager = ThemeManager(
      defaults: makeEphemeralDefaults(prefix: "DocumentExportSkinControl"))
    themeManager.skin = .default

    let document = DocumentExport.renderDocument(
      session: session,
      theme: .markdown,
      fontSize: 16,
      themeManager: themeManager
    )

    XCTAssertEqual(document?.skin, .default)
    XCTAssertNil(
      WindowChromeRecipe.exportAppearance(for: try XCTUnwrap(document?.skin)),
      "the default surface must keep following the system appearance")
  }
}
