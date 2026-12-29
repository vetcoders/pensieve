import Observation
import SwiftUI

enum EditorMode: Int, CaseIterable, Identifiable {
  case source = 1
  case split = 2
  case preview = 3
  case focus = 4

  var id: Int { rawValue }

  var label: String {
    switch self {
    case .source: return "Source"
    case .split: return "Split"
    case .preview: return "Preview"
    case .focus: return "Focus"
    }
  }
}

enum SidebarSortOrder: String, CaseIterable, Identifiable {
  case manual
  case nameAscending
  case nameDescending
  case modifiedNewest
  case type

  var id: String { rawValue }

  var label: String {
    switch self {
    case .manual: return "Manual"
    case .nameAscending: return "Name A-Z"
    case .nameDescending: return "Name Z-A"
    case .modifiedNewest: return "Modified"
    case .type: return "Type"
    }
  }
}

struct FindBarCommand: Equatable, Identifiable {
  enum Action: Equatable {
    case next
    case previous
    case replace
    case replaceAll
    case useSelection
    case clear
  }

  let id = UUID()
  let action: Action
}

/// Hands every edit a value no earlier edit in this process has held, so "which window did the user
/// touch most recently?" can be answered by comparing two integers.
///
/// Round 21, finding 3 (operator decision, 2026-07-30). A wall-clock timestamp would answer the same
/// question worse: two edits inside one clock tick compare equal, and the clock can go backwards.
/// The precedent is `Autosaver.generationCounter`, which round 19 used as the ordering source for
/// the quit's index flush — the same shape, one layer up, because the SAVE order needs a marker that
/// exists even when nothing is armed (auto-save off arms no debounce at all).
@MainActor
enum EditRecency {
  private static var counter: UInt64 = 0

  /// Strictly increasing, single mutator, never reused — the three properties the ordering rests on.
  static func next() -> UInt64 {
    counter &+= 1
    return counter
  }
}

/// A one-shot request for the source editor to become first responder for one
/// specific document session. The request object owns its consumed bit so a
/// SwiftUI remount cannot replay an already handled focus change.
@MainActor
final class EditorFocusRequest {
  let id = UUID()
  let sessionIdentity: DocumentIdentity
  private(set) var isConsumed = false

  init(sessionIdentity: DocumentIdentity) {
    self.sessionIdentity = sessionIdentity
  }

  @discardableResult
  func consume() -> Bool {
    guard !isConsumed else { return false }
    isConsumed = true
    return true
  }
}

@Observable
@MainActor
final class AppState {
  let workspaceStore: WorkspaceStore
  let windowModel: DocumentWindowModel
  private(set) var editorFocusRequest: EditorFocusRequest?

  /// When this window's session was last EDITED, on `EditRecency`'s process-wide scale. `0` means
  /// "never edited in this process", which is where every window starts and where a window that only
  /// ever displayed a document stays.
  ///
  /// Observation-ignored on purpose: it is bumped on every keystroke and read by nothing on the view
  /// side, so tracking it would put a per-keystroke invalidation into `@Observable` for no reader.
  @ObservationIgnored private(set) var lastEditGeneration: UInt64 = 0

  /// Recorded by the ONE edit funnel, `DocumentStore.documentDidChange(appState:)`.
  func noteEdit() {
    lastEditGeneration = EditRecency.next()
  }

  init(
    workspaceStore: WorkspaceStore? = nil,
    windowModel: DocumentWindowModel? = nil,
    defaults: UserDefaults = .standard
  ) {
    self.workspaceStore = workspaceStore ?? WorkspaceStore(defaults: defaults)
    self.windowModel = windowModel ?? DocumentWindowModel(defaults: defaults)
  }

  // Forwarded straight to the workspace store; with `@Observable`, reading this
  // in a view tracks `workspaceStore.workspaceActivity` directly — no manual
  // objectWillChange fan-in needed (that was the per-keystroke storm source).
  var workspaceActivity: WorkspaceActivity? {
    get { workspaceStore.workspaceActivity }
    set { workspaceStore.workspaceActivity = newValue }
  }

  var folderURL: URL? {
    get { workspaceStore.folderURL }
    set { workspaceStore.folderURL = newValue }
  }

  var workspaceRoots: [WorkspaceRoot] {
    get { workspaceStore.workspaceRoots }
    set { workspaceStore.workspaceRoots = newValue }
  }

  var workspaceTree: [WorkspaceNode] {
    get { workspaceStore.workspaceTree }
    set { workspaceStore.workspaceTree = newValue }
  }

  var documents: [DocumentRef] {
    get { workspaceStore.documents }
    set { workspaceStore.documents = newValue }
  }

  var openFiles: [DocumentRef] {
    get { workspaceStore.openFiles }
    set { workspaceStore.openFiles = newValue }
  }

  var excludedWorkspacePaths: Set<String> {
    get { workspaceStore.excludedWorkspacePaths }
    set { workspaceStore.excludedWorkspacePaths = newValue }
  }

  var workspaceSearchQuery: String {
    get { workspaceStore.workspaceSearchQuery }
    set { workspaceStore.workspaceSearchQuery = newValue }
  }

  var workspaceSearchResults: [WorkspaceSearchResult] {
    get { workspaceStore.workspaceSearchResults }
    set { workspaceStore.workspaceSearchResults = newValue }
  }

  var sidebarFocusedURL: URL? {
    get { workspaceStore.sidebarFocusedURL }
    set { workspaceStore.sidebarFocusedURL = newValue }
  }

  var pendingSidebarRenameURL: URL? {
    get { workspaceStore.pendingSidebarRenameURL }
    set { workspaceStore.pendingSidebarRenameURL = newValue }
  }

  var sidebarSortOrder: SidebarSortOrder {
    get { workspaceStore.sidebarSortOrder }
    set { workspaceStore.sidebarSortOrder = newValue }
  }

  var bookmarkData: Data? {
    get { workspaceStore.bookmarkData }
    set { workspaceStore.bookmarkData = newValue }
  }

  @discardableResult
  func rememberDispatchRoot(_ url: URL) -> Bool {
    workspaceStore.rememberDispatchRoot(url)
  }

  func resolveDispatchRoot(
    explicitOverride: URL? = nil,
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
  ) -> URL {
    workspaceStore.resolveDispatchRoot(
      explicitOverride: explicitOverride,
      workspaceRoot: folderURL ?? workspaceRoots.first?.url,
      documentURL: documentURL,
      homeDirectory: homeDirectory
    )
  }

  var selectedDocumentID: DocumentRef.ID? {
    get { windowModel.selectedDocumentID }
    set { windowModel.selectedDocumentID = newValue }
  }

  var documentSession: DocumentSession {
    get { windowModel.documentSession }
    set {
      let previousIdentity = windowModel.documentSession.identity
      windowModel.documentSession = newValue

      guard let newIdentity = newValue.identity,
        newIdentity != previousIdentity,
        case .untitled = newIdentity
      else { return }
      editorFocusRequest = EditorFocusRequest(sessionIdentity: newIdentity)
    }
  }

  // Discrete metadata mirrors (see DocumentWindowModel). Window chrome reads
  // these so a text-only edit never invalidates it.
  var documentTitle: String { windowModel.documentTitle }
  var documentHasEditableBuffer: Bool { windowModel.documentHasEditableBuffer }
  var documentURL: URL? { windowModel.documentURL }
  var documentIsDirty: Bool { windowModel.documentIsDirty }
  var aiDocumentID: String { windowModel.aiDocumentID }
  /// True while this window has claimed a file whose bytes are still being read
  /// off the main actor. See `DocumentSession.Kind.loading`.
  var documentIsLoading: Bool { windowModel.documentIsLoading }

  // Staged-open claim, forwarded so `DocumentStore` drives it through the same
  // façade every other per-window value goes through. See
  // `DocumentWindowModel.documentLoadClaim`.
  @discardableResult
  func beginDocumentLoad() -> UInt64 { windowModel.beginDocumentLoad() }
  func trackPendingDocumentLoad(_ task: Task<Void, Never>) {
    windowModel.trackPendingDocumentLoad(task)
  }
  func isCurrentDocumentLoad(_ claim: UInt64) -> Bool { windowModel.isCurrentDocumentLoad(claim) }
  func finishDocumentLoad(_ claim: UInt64) { windowModel.finishDocumentLoad(claim) }
  func cancelPendingDocumentLoad() { windowModel.cancelPendingDocumentLoad() }

  var mode: EditorMode {
    get { windowModel.mode }
    set { windowModel.mode = newValue }
  }

  var fontSize: CGFloat {
    get { windowModel.fontSize }
    set { windowModel.fontSize = newValue }
  }

  var richMarkdownEnabled: Bool {
    get { windowModel.richMarkdownEnabled }
    set { windowModel.richMarkdownEnabled = newValue }
  }

  var pendingMarkdownFormatCommand: MarkdownFormatCommand? {
    get { windowModel.pendingMarkdownFormatCommand }
    set { windowModel.pendingMarkdownFormatCommand = newValue }
  }

  var pendingAIRewriteCommand: AIRewriteCommand? {
    get { windowModel.pendingAIRewriteCommand }
    set { windowModel.pendingAIRewriteCommand = newValue }
  }

  var aiRewritePreview: AIRewritePreview? {
    get { windowModel.aiRewritePreview }
    set { windowModel.aiRewritePreview = newValue }
  }

  var findBarVisible: Bool {
    get { windowModel.findBarVisible }
    set { windowModel.findBarVisible = newValue }
  }

  var findReplaceMode: Bool {
    get { windowModel.findReplaceMode }
    set { windowModel.findReplaceMode = newValue }
  }

  var findQuery: String {
    get { windowModel.findQuery }
    set { windowModel.findQuery = newValue }
  }

  var findReplaceQuery: String {
    get { windowModel.findReplaceQuery }
    set { windowModel.findReplaceQuery = newValue }
  }

  var findOptions: DocumentFindOptions {
    get { windowModel.findOptions }
    set { windowModel.findOptions = newValue }
  }

  var findFocusToken: Int {
    get { windowModel.findFocusToken }
    set { windowModel.findFocusToken = newValue }
  }

  var pendingFindCommand: FindBarCommand? {
    get { windowModel.pendingFindCommand }
    set { windowModel.pendingFindCommand = newValue }
  }

  var findMatchCount: Int {
    get { windowModel.findMatchCount }
    set { windowModel.findMatchCount = newValue }
  }

  var findActiveMatchIndex: Int? {
    get { windowModel.findActiveMatchIndex }
    set { windowModel.findActiveMatchIndex = newValue }
  }

  var caretUTF16Offset: Int {
    get { windowModel.caretUTF16Offset }
    set { windowModel.caretUTF16Offset = newValue }
  }

  var selectionUTF16Length: Int {
    get { windowModel.selectionUTF16Length }
    set { windowModel.selectionUTF16Length = newValue }
  }

  var tableTidyOnPaste: Bool {
    get { windowModel.tableTidyOnPaste }
    set { windowModel.tableTidyOnPaste = newValue }
  }

  var asciiSafeTables: Bool {
    get { windowModel.asciiSafeTables }
    set { windowModel.asciiSafeTables = newValue }
  }

  var aiAutocompleteEnabled: Bool {
    get { windowModel.aiAutocompleteEnabled }
    set { windowModel.aiAutocompleteEnabled = newValue }
  }

  var scrollSyncEnabled: Bool {
    get { windowModel.scrollSyncEnabled }
    set { windowModel.scrollSyncEnabled = newValue }
  }

  var previewAutoReload: Bool {
    get { windowModel.previewAutoReload }
    set { windowModel.previewAutoReload = newValue }
  }

  var previewRefreshToken: Int {
    get { windowModel.previewRefreshToken }
    set { windowModel.previewRefreshToken = newValue }
  }

  var sidebarVisible: Bool {
    get { windowModel.sidebarVisible }
    set { windowModel.sidebarVisible = newValue }
  }

  var showAllFilesInSidebar: Bool {
    get { windowModel.showAllFilesInSidebar }
    set { windowModel.showAllFilesInSidebar = newValue }
  }

  /// The plain-message surface every ordinary failure writes to. Assigning here
  /// files the error as `.status`: a refused action, a failed read, a piece of
  /// housekeeping that did not land — nothing the user typed is at risk.
  ///
  /// Kept as `String?` so the ~35 existing call sites read exactly as before;
  /// the severity they get is the safe default. A site that IS losing the user's
  /// only copy has to say so through `reportDataLoss`, which is the point: the
  /// loud class is opt-in and argued for, never inherited.
  ///
  /// Writing here — including writing `nil` — touches the STATUS slot and only
  /// the status slot. It cannot displace or silence an unresolved data loss:
  /// "the folder you asked for is gone" arriving after "your text reached no
  /// disk" must not be what takes the second message off the screen, and the
  /// ~35 sites that clear this field on their own success know nothing about
  /// some other buffer whose content is still only in memory.
  var lastError: String? {
    get { windowModel.effectiveError?.message }
    set { windowModel.statusError = newValue.map(WindowError.status) }
  }

  /// What the chrome renders: an unresolved data loss the user has not put away,
  /// otherwise the passive status line.
  var currentError: WindowError? { windowModel.effectiveError }

  /// The data loss this window has NOT yet resolved, whether or not its banner
  /// is currently on screen. This is the latch the surface is derived from —
  /// dismissing the banner hides a message, it does not make the work safe.
  var unresolvedDataLoss: WindowError? { windowModel.unresolvedDataLoss }

  /// Files a failure that leaves the user's content in memory and nowhere else.
  ///
  /// Arms only on a CHANGE of condition. A write that keeps failing (a full
  /// volume, a revoked permission) re-reports the identical message on every
  /// autosave tick, and treating each tick as news would resurrect a banner the
  /// user has deliberately put away — every 1.5 seconds, for as long as the
  /// disk stays full. A genuinely different failure is different news and does
  /// re-arm, dismissal included.
  func reportDataLoss(_ message: String) {
    let error = WindowError.dataLoss(message)
    guard windowModel.unresolvedDataLoss != error else { return }
    windowModel.unresolvedDataLoss = error
    windowModel.dataLossBannerDismissed = false
  }

  /// A durable write for this buffer landed, so nothing is at risk any more.
  ///
  /// One of exactly two things that retire the latch, the other being a
  /// conscious discard (`resolveDataLossByConsciousDiscard`). It is deliberately
  /// not reachable from `lastError = nil`: the failure is resolved by the content
  /// reaching disk or by the user's decision about it, never by some unrelated
  /// operation reporting its own success.
  func resolveError() {
    windowModel.unresolvedDataLoss = nil
    windowModel.dataLossBannerDismissed = false
    windowModel.statusError = nil
  }

  /// The user consciously discarded this buffer (Don't Save), and its recovery
  /// copy is gone with it. The text the latch was warning about is the text
  /// they chose to throw away, so the loss is resolved — but only the latch.
  /// Unlike `resolveError()` the status line stays: nothing was written, and a
  /// message about some other condition is still true.
  func resolveDataLossByConsciousDiscard() {
    windowModel.unresolvedDataLoss = nil
    windowModel.dataLossBannerDismissed = false
  }

  /// The user clicking the banner's dismiss button.
  ///
  /// Puts away exactly what is on screen. On a data loss that means the banner
  /// only — the latch survives, so a later identical failure has nothing new to
  /// say and the window stays quiet, while the app still knows the work is
  /// unsaved.
  func dismissVisibleError() {
    if windowModel.unresolvedDataLoss != nil, !windowModel.dataLossBannerDismissed {
      windowModel.dataLossBannerDismissed = true
    } else {
      windowModel.statusError = nil
    }
  }

  /// The dispatch-gateway request for THIS window. Menu/toolbar/sidebar
  /// surfaces set it (via `AppController.request…Dispatch`); this window's
  /// `ContentView` presents the canonical configuration sheet for it and
  /// clears it on dismissal. Stored per window, so a request raised from the
  /// focused window can never surface a sheet in another one.
  var pendingDispatchIntent: DispatchIntent?

  /// The active file location, if this window currently owns a file-backed
  /// session. Session replacement belongs to `DocumentStore` / `FolderManager`:
  /// they must release any RecoveryStore claim at the same successful boundary.
  /// Keeping a public nil setter here let callers clear the buffer while
  /// silently stranding that claim until process exit.
  var activeDocumentURL: URL? { documentSession.url }

  var activeDocumentText: String {
    get {
      documentSession.text
    }
    set {
      documentSession.text = newValue
    }
  }

  var activeDocumentDirty: Bool {
    get {
      documentSession.isDirty
    }
    set {
      documentSession.isDirty = newValue
    }
  }

  var allDocuments: [DocumentRef] {
    workspaceStore.allDocuments
  }

  func document(id: DocumentRef.ID) -> DocumentRef? {
    workspaceStore.document(id: id)
  }

  var sortedOpenFiles: [DocumentRef] {
    workspaceStore.sortedOpenFiles
  }

  var sortedWorkspaceTree: [WorkspaceNode] {
    workspaceStore.sortedWorkspaceTree
  }

  var sortedWorkspaceTreeRevision: UInt64 {
    workspaceStore.sortedWorkspaceTreeRevision
  }

  var hasWorkspaceContent: Bool {
    workspaceStore.hasWorkspaceContent
  }

  var isSearchingWorkspace: Bool {
    workspaceStore.isSearchingWorkspace
  }

  func bumpFontSize(by delta: CGFloat) {
    windowModel.bumpFontSize(by: delta)
  }

  func resetFontSize() {
    windowModel.resetFontSize()
  }

  func requestPreviewRefresh() {
    windowModel.requestPreviewRefresh()
  }

  func documentRef(for url: URL) -> DocumentRef {
    workspaceStore.documentRef(for: url)
  }

  func makeDocumentRef(for url: URL) -> DocumentRef {
    workspaceStore.makeDocumentRef(for: url)
  }
}

struct DocumentRef: Identifiable, Hashable, Codable, Sendable {
  let id: URL
  var rootURL: URL?
  var relativePath: String?
  var isAdHoc: Bool = false

  var url: URL { id }
  var title: String { url.deletingPathExtension().lastPathComponent }
  var displayPath: String {
    relativePath ?? url.lastPathComponent
  }
}

struct WorkspaceRoot: Identifiable, Hashable, Sendable {
  let id: URL
  var url: URL { id }
  var name: String { url.lastPathComponent }
}

struct WorkspaceNode: Identifiable, Hashable, Codable, Sendable {
  enum Kind: String, Codable, Sendable {
    case folder
    case document
    /// A regular file whose extension falls outside `WorkspaceScanner.isMarkdownFile`'s
    /// allow-list. Sidebar-visible only, by construction: it never enters `documents`,
    /// so FTS indexing, Open Files, and the open-document guards never see it.
    case foreignFile
  }

  let id: String
  var name: String
  var kind: Kind
  var url: URL?
  var children: [WorkspaceNode]?

  var documentID: DocumentRef.ID? {
    kind == .document ? url : nil
  }
}

struct WorkspaceActivity: Equatable, Sendable {
  /// Stable case tag: drives the `open activity=<case>` trace breadcrumb and the
  /// prominent-vs-subtle presentation split. The open flow may not KNOW yet whether
  /// an import is coming — `.opening` is the honest "walking the tree to find out"
  /// state; only import-class kinds may claim "Importing Workspace".
  enum Kind: String, Equatable, Sendable {
    case opening
    case indexing
    case checkingCache
    case cacheHit
    case cacheMiss
  }

  var kind: Kind
  var title: String
  var detail: String
  var progress: Double?

  /// Import-class work (index writes genuinely ahead) earns the center takeover in the
  /// empty document pane; open/validate states stay subtle — sidebar progress only. This
  /// is what keeps a cached, unchanged reopen free of the "Importing Workspace" takeover.
  var isProminent: Bool {
    switch kind {
    case .indexing, .cacheMiss: return true
    case .opening, .checkingCache, .cacheHit: return false
    }
  }

  static func opening(_ label: String) -> WorkspaceActivity {
    WorkspaceActivity(
      kind: .opening,
      title: "Opening Workspace",
      detail: "Reading \(label)",
      progress: 0.15
    )
  }

  static func indexing(documentCount: Int) -> WorkspaceActivity {
    WorkspaceActivity(
      kind: .indexing,
      title: "Importing Workspace",
      detail: "Indexing \(documentCount) Markdown file\(documentCount == 1 ? "" : "s")",
      progress: 0.68
    )
  }

  static func checkingCache(_ label: String) -> WorkspaceActivity {
    WorkspaceActivity(
      kind: .checkingCache,
      title: "Checking Workspace Cache",
      detail: "Validating \(label)",
      progress: 0.05
    )
  }

  static func cacheHit(_ label: String) -> WorkspaceActivity {
    WorkspaceActivity(
      kind: .cacheHit,
      title: "Opening Cached Workspace",
      detail: "Using cached state for \(label)",
      progress: 0.92
    )
  }

  static func cacheMiss(_ label: String) -> WorkspaceActivity {
    WorkspaceActivity(
      kind: .cacheMiss,
      title: "Importing Workspace",
      detail: "Cache miss for \(label)",
      progress: 0.1
    )
  }
}
