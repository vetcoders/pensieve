import Foundation

enum DocumentIdentity: Hashable, Sendable {
  case file(URL)
  case untitled(UUID)
  case recovered(UUID)

  var standardized: DocumentIdentity {
    guard case .file(let url) = self else { return self }
    return .file(url.standardizedFileURL)
  }

  var fileURL: URL? {
    guard case .file(let url) = standardized else { return nil }
    return url
  }

  var persistentID: String {
    switch standardized {
    case .file(let url):
      return "file:\(url.absoluteString)"
    case .untitled(let id):
      return "untitled:\(id.uuidString.lowercased())"
    case .recovered(let id):
      return "recovery:\(id.uuidString.lowercased())"
    }
  }
}

struct DocumentSession: Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    case empty
    /// A file this window has CLAIMED but whose bytes are still being read off
    /// the main actor — the staged half of a large-document open.
    ///
    /// It carries the document, so the window, the tab, the title bar and the
    /// registry all name the right file from the moment the user clicked, and
    /// every post-condition the synchronous open path publishes in its own turn
    /// (`selectedDocumentID`, `documentSession.url`) still holds in that turn.
    ///
    /// It does NOT carry an editable buffer. The text is empty until the read
    /// lands, and `hasEditableBuffer` is what the whole document command surface
    /// gates on — Save, Save As, Export, Share, Dispatch, the editor and the
    /// preview all go quiet — so no surface can act on, or worse WRITE, the
    /// empty placeholder buffer standing in for a file that is still loading.
    case loading(DocumentRef)
    case untitled(title: String, identity: DocumentIdentity)
    case fileBacked(DocumentRef)
  }

  private var kind: Kind
  /// The recovery draft this buffer already owns, if it wrote one.
  ///
  /// Stored ALONGSIDE the kind, not inside `.untitled`, because every buffer
  /// shape can produce a draft: a file-backed one is stashed by
  /// `DocumentStore.stashClosingBufferAsRecoveryDraft` whenever its window tears
  /// down without reaching disk (auto-save off, or a save that failed). While
  /// this lived in the `.untitled` payload the getter answered `nil` for such a
  /// buffer and the setter silently dropped the write-back, so EVERY stash of the
  /// same file minted a fresh UUID — one new draft file per close, forever, with
  /// nothing on disk ever converging. Keeping it here is what makes "one buffer,
  /// one draft" true for all of them.
  private var storedRecoveryID: UUID?
  /// Original file protected by an adopted file-backed recovery record. The
  /// buffer remains untitled until the user explicitly chooses Save to Original
  /// or Save As, so merely opening recovery can never overwrite this URL.
  private var storedRecoverySourceURL: URL?
  /// Which FILE this buffer's original is (`OriginalFileIdentity`), bound to
  /// the buffer rather than re-read from the path: a file-backed buffer learns
  /// it when its bytes are read and after each of its own successful writes,
  /// an adopted recovery buffer inherits the record's. A recovery snapshot
  /// writes exactly this value, never whatever sits at the path at that moment.
  private var storedOriginalIdentity: OriginalFileIdentity = .unrecorded
  /// Drafts this buffer has already OUTLIVED but whose files are still on disk,
  /// because the delete that should have retired them failed.
  ///
  /// Kept apart from `storedRecoveryID` because the two answer different
  /// questions. `storedRecoveryID` says "this buffer's durable copy is a draft",
  /// which stops being true the moment the bytes reach their real destination —
  /// so a save retires it whether or not the cleanup succeeded, and everything
  /// that routes on the session's MODE (`recoverySourceURL`, autosave's
  /// dispatch, ⌘S's destination) keeps agreeing with what is actually on disk.
  /// This set is the leftover FILE, which nothing else routes on: the next
  /// durable save retries it, and until then the draft simply stays where the
  /// user can find it in Recovered Drafts.
  private var storedPendingRecoveryRetirementIDs: Set<UUID> = []
  /// The last failed write to this buffer's original file, kept separately from
  /// the visible data-loss message.
  ///
  /// A failed original write followed by a failed recovery write produces one
  /// compound error for the window. If a later recovery tick succeeds, it must
  /// still describe the ORIGINAL as stale — not reuse that compound message and
  /// claim that the already-resolved recovery failure is current. This value is
  /// therefore buffer-scoped state, never text parsed back out of the banner.
  private var storedOriginalSaveFailure: String?
  var text: String
  var isDirty: Bool
  /// Buffer capability token used by document tools (legacy property name).
  /// Rename / Save As keep it; replacing the buffer mints a new token so an
  /// old tool host cannot edit another document. Conversation UUIDs are owned
  /// independently by AskThreadStore.
  var askThreadID: UUID

  static let empty = DocumentSession(kind: .empty, text: "", isDirty: false)

  static func untitled(
    title: String = "Untitled.md",
    identityID: UUID = UUID()
  ) -> DocumentSession {
    DocumentSession(
      kind: .untitled(title: title, identity: .untitled(identityID)),
      text: "",
      isDirty: false)
  }

  var document: DocumentRef? {
    get {
      switch kind {
      // A staged open answers with its document too: the file is the one this
      // window is on, and everything keyed on document IDENTITY — the tab, the
      // registry mapping, Open Recent's "did this window actually land on the
      // file" post-condition — has to agree with the user's click immediately,
      // not one background read later.
      case .fileBacked(let document), .loading(let document):
        return document
      case .empty, .untitled:
        return nil
      }
    }
    set {
      kind = newValue.map(Kind.fileBacked) ?? .empty
      // Assigning a document does NOT necessarily replace the buffer. Rename
      // and move re-key the SAME live buffer through this setter; dropping its
      // recovery ID there strands the old claimed draft and lets the next tick
      // mint a second one. Real buffer replacements use `load`,
      // `beginLoading`, `createUntitled`, `restoreUntitled`, or `clear`, all of
      // which reset the association explicitly. Successful saves retire it via
      // `retireRecoveryAssociation()` after the recovery file is deleted.
    }
  }

  var url: URL? {
    document?.url
  }

  var id: DocumentRef.ID? {
    document?.id
  }

  var identity: DocumentIdentity? {
    switch kind {
    case .empty:
      return nil
    case .untitled(_, let identity):
      return identity.standardized
    case .fileBacked(let document), .loading(let document):
      return .file(document.url.standardizedFileURL)
    }
  }

  var isUntitled: Bool {
    guard case .untitled = kind else { return false }
    return true
  }

  /// This window has claimed a file and is still reading it off the main actor.
  ///
  /// Distinct from "has no buffer": an EMPTY window is idle and reapable, a
  /// LOADING one is spoken for. Everything that asks "is this window free?" —
  /// the registry's launcher sweep, the open router deciding between this window
  /// and a new tab, the crash-draft restore — has to tell those two apart, the
  /// same way `AppController.hasPendingImportWork` already makes them tell an
  /// in-flight Word/PDF conversion apart from an idle window.
  var isLoading: Bool {
    guard case .loading = kind else { return false }
    return true
  }

  /// The draft this buffer owns. Reading it is how every writer — the debounced
  /// autosave, the teardown stash — upserts INTO the draft it already wrote
  /// instead of minting a new UUID, so one buffer is one draft file no matter
  /// how many times it is persisted.
  var recoveryID: UUID? {
    get { storedRecoveryID }
    set {
      storedRecoveryID = newValue
      // A FILE-BACKED buffer keeps its file identity: the draft is a stash of an
      // edit that has not reached that file, not a new document. Only an
      // UNTITLED one is re-keyed, and it must be: once a draft is backed by a
      // recovery record its persistent identity has to become
      // `.recovered(recoveryID)` — the SAME key a post-relaunch restore rebuilds
      // via `restoreUntitled`. Keeping the ephemeral `.untitled(uuid)` key would
      // derive the AI session store key `untitled:<uuid>` before close but
      // `recovery:<recoveryID>` after restore, silently dropping the AI
      // continuation saved for this draft. Nil clears (discard) keep identity.
      guard case .untitled(let title, let identity) = kind else { return }
      let resolvedIdentity = newValue.map(DocumentIdentity.recovered) ?? identity
      kind = .untitled(title: title, identity: resolvedIdentity)
    }
  }

  var recoverySourceURL: URL? {
    storedRecoverySourceURL?.standardizedFileURL
  }

  var originalIdentity: OriginalFileIdentity {
    storedOriginalIdentity
  }

  /// After this buffer's own successful write to, or in-app move of, the SAME
  /// original. Never erases a known identity (see `refreshed(with:)`).
  mutating func refreshOriginalIdentity(_ identity: OriginalFileIdentity) {
    storedOriginalIdentity = storedOriginalIdentity.refreshed(with: identity)
  }

  /// After this buffer's bytes became a DIFFERENT file (Save As elsewhere):
  /// the previous original's identity no longer describes anything.
  mutating func replaceOriginalIdentity(_ identity: OriginalFileIdentity) {
    storedOriginalIdentity = identity
  }

  /// Draft files this buffer no longer owns and could not delete. Read by the
  /// next durable save, which retries them.
  var pendingRecoveryRetirementIDs: Set<UUID> {
    get { storedPendingRecoveryRetirementIDs }
    set { storedPendingRecoveryRetirementIDs = newValue }
  }

  var pendingOriginalSaveFailure: String? {
    storedOriginalSaveFailure
  }

  var hasEditableBuffer: Bool {
    switch kind {
    // `.loading` is false BY DESIGN, not by omission. Its buffer is an empty
    // placeholder standing in for bytes that have not arrived; every write path
    // in the app gates on this predicate, so answering true here would let a ⌘S
    // during a large open truncate the file being opened.
    case .empty, .loading:
      return false
    case .untitled, .fileBacked:
      return true
    }
  }

  var displayTitle: String {
    switch kind {
    case .empty:
      return ""
    case .untitled(let title, _):
      return title
    case .fileBacked(let document), .loading(let document):
      return document.title
    }
  }

  init(document: DocumentRef?, text: String = "", isDirty: Bool = false) {
    self.kind = document.map(Kind.fileBacked) ?? .empty
    self.text = text
    self.isDirty = isDirty
    self.askThreadID = UUID()
  }

  private init(kind: Kind, text: String, isDirty: Bool, askThreadID: UUID = UUID()) {
    self.kind = kind
    self.text = text
    self.isDirty = isDirty
    self.askThreadID = askThreadID
  }

  mutating func load(
    document: DocumentRef, text: String, identity: OriginalFileIdentity = .unrecorded
  ) {
    // Untitled → file is the identity-test Save As stand-in; loading → file
    // finishes a staged open of THIS buffer. Both keep the birth thread.
    // Empty or already file-backed `load` is a different document: remint.
    let keepAskThread: Bool = {
      switch kind {
      case .untitled, .loading:
        return true
      case .empty, .fileBacked:
        return false
      }
    }()
    self.kind = .fileBacked(document)
    self.storedRecoveryID = nil
    self.storedRecoverySourceURL = nil
    self.storedOriginalIdentity = identity
    self.storedPendingRecoveryRetirementIDs = []
    self.storedOriginalSaveFailure = nil
    self.text = text
    self.isDirty = false
    if !keepAskThread {
      self.askThreadID = UUID()
    }
  }

  /// Claims `document` for this window while its bytes are read off the main
  /// actor. The buffer is empty and NOT editable until `load(document:text:)`
  /// lands the real text — see `Kind.loading`.
  mutating func beginLoading(document: DocumentRef) {
    self.kind = .loading(document)
    self.storedRecoveryID = nil
    self.storedRecoverySourceURL = nil
    self.storedOriginalIdentity = .unrecorded
    self.storedPendingRecoveryRetirementIDs = []
    self.storedOriginalSaveFailure = nil
    self.text = ""
    self.isDirty = false
    self.askThreadID = UUID()
  }

  /// The current buffer reached its intended durable destination, so its
  /// emergency recovery record no longer belongs to it.
  ///
  /// Deliberately says nothing about `storedPendingRecoveryRetirementIDs`: what
  /// this buffer IS is settled by the write, while a draft FILE that could not
  /// be deleted is a leftover the next save retries. Clearing the leftovers here
  /// would make a failed cleanup indistinguishable from a successful one.
  mutating func retireRecoveryAssociation() {
    storedRecoveryID = nil
    storedRecoverySourceURL = nil
  }

  mutating func recordOriginalSaveFailure(_ message: String) {
    storedOriginalSaveFailure = message
  }

  mutating func clearOriginalSaveFailure() {
    storedOriginalSaveFailure = nil
  }

  mutating func createUntitled(title: String = "Untitled.md") {
    self.kind = .untitled(title: title, identity: .untitled(UUID()))
    // A brand new buffer owns no draft. The one it eventually writes is ITS own,
    // and the draft the replaced buffer wrote stays where the user can find it.
    self.storedRecoveryID = nil
    self.storedRecoverySourceURL = nil
    self.storedOriginalIdentity = .unrecorded
    self.storedPendingRecoveryRetirementIDs = []
    self.storedOriginalSaveFailure = nil
    self.text = ""
    self.isDirty = false
    self.askThreadID = UUID()
  }

  mutating func restoreUntitled(
    title: String,
    text: String,
    recoveryID: UUID,
    sourceURL: URL? = nil,
    sourceIdentity: OriginalFileIdentity = .unrecorded
  ) {
    self.kind = .untitled(title: title, identity: .recovered(recoveryID))
    self.storedRecoveryID = recoveryID
    self.storedRecoverySourceURL = sourceURL?.standardizedFileURL
    self.storedOriginalIdentity = sourceURL == nil ? .unrecorded : sourceIdentity
    self.storedPendingRecoveryRetirementIDs = []
    self.storedOriginalSaveFailure = nil
    self.text = text
    self.isDirty = true
    // Recovery records do not yet carry askThreadID (DocumentStore is W1-C).
    // A restored draft therefore starts a new thread in this cut.
    self.askThreadID = UUID()
  }

  mutating func clear() {
    self = .empty
  }
}
