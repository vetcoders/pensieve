# Changelog

All notable changes to Pensieve will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Docs

- Refresh the pensieve.vetcoders.io landing page for the 0.7 line: a new Ask
  section, Find & Replace and Ask in the feature surface, six 0.7.x highlights,
  and release surfaces synced to 0.7.1 with the checksum slot reset for
  `make publish`.

## [0.7.1] - 2026-12-12

### Fixed

- Preserve compact flat titlebar controls (zero toolbar pill overflow at 1300pt)
  and full-height edge-to-edge sidebar chrome on macOS 26/27 via
  `UIDesignRequiresCompatibility` while keeping the `LC_BUILD_VERSION` host SDK
  stamp and `minos 15.0`.
- Tint `SidebarView.sidebarTabStrip` from `themeText.opacity(0.06)` instead of
  `NSColor.controlBackgroundColor` so light themes such as `Parchment` no longer
  paint a stark white box behind `Open Files | Workspace`.
- Keep docked `Ask` corners flush (`0 pt`) against `EditorStatusBar`, widen
  status-bar horizontal padding, and align sidebar top insets across native tabs.
- Purge legacy orphan `workspace_stats`, `scan_sessions`, `documents`,
  `document_revisions`, and `document_chunks` rows during `b2_v3` migration and
  guard stats/session writers against missing workspace parents so existing
  production databases migrate with zero foreign-key violations.
- Isolate `CodexAccountTests` and `GrokAccountTests` preferences with
  `makeEphemeralDefaults` (ported from PR #75).

## [0.7.0] - 2026-10-04

### Added

- Document Find and Replace now share Match Case (`Aa`) and Whole Words (`Word`)
  switches. Matching remains literal, preserves accents, and respects Unicode
  word boundaries. Replace has its own row so the controls fit narrower windows.
- Native AppKit floating panel for Ask: detached Ask floats in its own
  borderless, resizable AppKit panel (`TaflaPanel`) sharing the presentation
  recipe with transcription. Includes an Always-on-Top (AoT) toggle (`.floating`
  vs `.normal`), native AppKit window dragging (`performDrag(with:)`), and
  seamless dock/float transitions backed by a single persistent hosting view
  preserving draft, conversation state, attachments, and active streams.
- One Ask conversation surface for both scopes: a resizable dock that
  remembers its height, an optional in-window float, and a native Markdown
  transcript (headings, lists, quotes, tasks, links, code and tables) with
  role labels, full-source selection and copy, follow-tail scrolling and a
  bounded history window. Streaming replies parse off the main thread,
  coalesced to at most ten updates a second, and long answers render in
  bounded block pages. Scope, provider and readiness share the single header.
- Image attachments in Ask: file picker, image/file paste and drag/drop with
  removable preview chips. Clipboard images stage in Pensieve-owned support
  storage; sends validate off the main thread, join the exact images to their
  turn, and keep the draft and attachments on failure or Stop. Pasting an
  image never inserts bytes or marker text into the draft or document.
- Keyless local Ask: a genuinely loopback Responses endpoint (localhost,
  127.0.0.1 or ::1 over HTTP/S) with a configured model is ready without an
  API key, in both document and workspace scopes. Remote endpoints keep the
  API-key and account sign-in rules.
- Workspace Ask can open or activate an indexed document tab and use the
  embedded engine's document tools on its live buffer, including unsaved text
  and native Undo/Redo. Opening returns a receipt, not the entire document.
- Read the end of a document directly and page through literal search results.
- Inline autocomplete now resolves through the 3-tier provider fallback chain
  (signed-in OAuth account for OpenAI Codex, xAI Grok, or Google Gemini Cloud
  Code Assist → local/cloud Libraxis → OpenRouter / manual API key) and updates
  Settings readiness and status without requiring a typed API key.

### Changed

- Fixed Ask multiplying floating panels across restored documents. One
  application-owned conversation moves exclusively between the active document's
  dock and one native panel, preserving its draft and attachments. Corrected dock
  height allocation and themed Ask/Dictation glass; removed detached traffic
  lights in favor of one close control.

- Submit Document Ask immediately with Enter or Ask. Remove the extra document
  access confirmation and whole-document character counting at submission.
- Ask retrieves relevant excerpts on demand instead of requiring an initial
  full-document scan. Workspace conversation scope follows newly opened tabs.
- The fixed 96/120 pt plain-text transcript and fixed-height Ask panels are
  replaced by the shared surface above; the status bar, sidebar and editor
  invariants are unchanged, and Hide remains distinct from Stop.

### Fixed

- Detach `WKWebView` from its superview while a document window is an unselected
  tab in a multi-window `NSWindowTabGroup` (observing `window.tabGroup`,
  `tabGroup.selectedWindow`, and `tabGroup.windows` via KVO), cancel in-flight
  preview JS updates on deselection, and skip background
  `NSWindow.didUpdateNotification` chrome repair walks so background tabs no
  longer wake `WebContent` processes or stall `WindowServer` / `screencapture`.
- Exclude strict descendant workspace roots from ancestor root scans in
  `WorkspaceScanner.build`, deduplicate overlapping candidate documents by
  deepest `rootURL` in `IndexDatabase.prepareWorkspaceWritePlan` and
  `AskThread.makeHost`, and exclude `worktrees` directories by default so nested
  workspace roots are never double-scanned or double-indexed.
- Bound inline candidate bodies in `IndexDatabase.prepareWorkspaceWritePlan` to
  `4 MiB` with per-record `autoreleasepool` streaming, clear `NSURL`
  `_FileCache` resource caches during scanning/indexing, preserve sorted CoW
  `[WorkspaceNode]` buffers in `WorkspaceStore.sortNodes`, replace `NOT IN`
  parameter lists in `tombstoneDocumentsNotIn` to avoid SQLite's 32,766-variable
  limit, and invoke `malloc_zone_pressure_relief` after index writes.

### Release engineering

- `make release`, `make release-clean`, `make notarize`, and `make release-local NOTARIZE=true`
  build, sign, notarize, and staple `.app` and DMG locally without publishing:
  no GitHub release, no `docs/index.html` checksum rewrite, and no internal
  release shelf copy (`DO_PUBLISH=0` by default in `scripts/build-release.sh`).
  Outward publication is now explicit via `make publish` (`build-release.sh --publish`
  or `--publish-only` when reusing an already-notarized local bundle/DMG for `HEAD`),
  accompanied by `make release-prepare`, `make version-bump`, `make version-check`,
  `make changelog-close`, `make release-notes`, `make release-plan`, `make release-check`,
  `make release-tag`, and `make release-push`.

## [0.6.0] - 2026-09-29

### Added

- **Ask can read, search, and edit the current document**, including unsaved
  changes. Its document tools retrieve text as needed and apply edits through
  the editor, with native Undo/Redo and the usual recovery and auto-save rules.
- Show tool activity while Ask works. Stop cancels the engine's active turn;
  switching documents or closing the document window revokes its access.

### Changed

- **Pensieve owns its AI engine configuration, credentials, and conversation
  history.** The engine ships inside Pensieve; using Ask does not require the
  Codescribe application, its account setup, or a running companion process.
- Send each Ask instruction as one agent turn. Long documents are read in
  bounded portions on demand instead of becoming separate page conversations
  whose earlier answers were discarded.

### Fixed

- Keep ordinary typing and line-break highlighting scoped to the actual text
  edit. TextKit's wider formatting invalidation no longer incorrectly triggers
  a whole-document repaint when a nearby code fence has not changed. This
  removes a reproduced cause of viewport jumps in editor and split views while
  preserving native caret scrolling.
- Replace expensive fenced-code pattern matching with a linear scan, preventing
  pathological highlighting stalls on large or unfinished fenced blocks.
- Parse Markdown previews off the main thread, coalesce pending work, and reject
  stale results so rapid edits cannot build an unbounded rendering backlog or
  display an older document revision.
- Release completed workspace-validation tasks and their retained scan results.
- Reject unfinished AI Responses before replacing document text, and preserve
  every output text part of a completed response.
- Reject Ask edits based on stale document content or ambiguous replacement
  text. Ignore late events from cancelled turns so they cannot restart a stopped
  task or update the wrong document session.

### Release engineering

- Pin the embedded engine and generated bindings together, using the same
  optimized engine payload in debug and release builds.
- Extend isolated runtime credential cleanup to Pensieve's agent account.

### Known limitations

- Installed-app verification of editor scroll stability and Ask's live provider
  workflow remains pending; automated regression tests do not establish that
  all reported scrolling, heating, or responsiveness issues are resolved.
- Dictation remains unqualified for release. Outstanding upstream ASR and Apple
  streaming test failures require separate resolution.
- Whole-document Rewrite still has no input chunking or context-budget
  preflight. Ask's bounded document reads do not remove that separate limit.

## [0.5.0] - Unreleased

### Changed

- Adopt Swift 6 language mode and complete concurrency checking across the app
  and tests; source builds now require Swift 6.2 or newer. The deployment
  minimum remains macOS 15.
- Remove unused bundled resources and make shared mutable state explicitly
  owned across the native app lifecycle.

### Release engineering

- Verify the installed production bundle against its build provenance and
  executable/FFI payloads before accepting installation.
- Seal the notarized DMG checksum into the download page and verify the complete
  version, checksum, and artifact-link claim.
- Publish that same notarized DMG to GitHub Releases as `releases/latest`, tag
  `v<version>+<commit>`, with `Pensieve.dmg`, the versioned DMG, and
  `SHA256SUMS.txt`. An unwritable internal shelf no longer aborts that publish.

### Known limitations

- Dictation is not qualified for this release: the reported recording failure
  remains open, and the CodeScribe engine integration needs separate work.
- Whole-document AI rewrites have no input chunking or context-budget preflight;
  large requests can fail at the configured provider. Do not treat staged large
  file opening as evidence that large AI rewrites are supported.
- Custom rewrite instructions still use a single-line field.

### Fixed

- **A folder can no longer end up in the workspace several times over, and one
  that already is gets cleaned up on the next launch.** The saved workspace held
  a bookmark per folder, and it decided whether it already knew a folder by
  comparing the bookmark's raw bytes. Those bytes are not a name: the same folder
  re-opened, or re-saved after macOS invalidated its bookmark, produces different
  ones — so the folder was recorded a second time, and a third. Worse, the
  refresh that runs at startup when a bookmark has gone stale ADDED the refreshed
  copy and kept the old one, which is one extra copy of that folder on every
  single launch. Nothing filtered them afterwards: the sidebar built a root per
  entry and each root got its own complete recursive scan of the tree, so four
  copies of a folder meant walking it four times. Measured on the operator's
  install: a five-hour scan that reached 8.6 GB of memory, from a saved workspace
  that named `/tmp` four times.

  Now a root is identified by the folder it actually resolves to — including the
  fact that `/tmp` and `/private/tmp` are the same folder, which the old
  comparison could not see — so re-opening replaces the entry where it stands,
  earlier copies collapse onto it, startup drops the duplicates from the saved
  workspace for good, and if the first saved bookmark for a folder is stale and
  cannot be rewritten, a later working bookmark for that same folder is kept
  instead of the dead one. The scanner refuses to walk one folder twice even if it
  is handed it twice. A launch on a healthy workspace writes nothing and changes
  nothing. Unchanged on purpose: a folder that is merely missing today, or sits
  on a volume that is unplugged, keeps its bookmark and simply sits out that
  launch.

## [0.4.4] - 2026-08-16

### Changed

- **The theme and flavor pickers moved out of the toolbar.** The diamond that
  carried them is gone, and with it the "Markdown Flavor" and "Theme" entries
  the toolbar put in its "»" menu. The titlebar was out of room — every control
  there decides how narrow a window has to get before whole families disappear
  behind the chevron — and the status bar's chip at the bottom right already
  offered exactly the same two pickers. It still does: click
  `Graphite / Markdown` to change either the reading theme or the markdown
  flavor, from any mode. Nothing about the themes themselves changed.
- **Settings has a third tab, Appearance**, carrying those same two pickers.
  The status-bar chip only exists in a window that is showing a document, so on
  a freshly launched window — the launcher, with nothing open yet — there was no
  way left to change the reading theme, even though the launcher is painted in
  it. `Cmd+,` now reaches both axes from anywhere, and doubles as the way in
  when a very narrow window squeezes the chip. It is a plain mirror: the same
  two pickers writing the same setting, so the two places cannot fall out of
  step with each other.

### Fixed

- **A release driven over SSH no longer dies on `errSecInternalComponent`.**
  The Developer ID identity lives in a dedicated build keychain, and a
  keychain's unlocked state belongs to the security session that unlocked it —
  so unlocking it in a GUI session did nothing for a build running over SSH, and
  codesign failed there with an error that names nothing and suggests nothing,
  minutes into the run. `scripts/build-release.sh` now unlocks the keychain
  itself, non-interactively, inside the same session that runs codesign, and
  re-asserts that unlock before every signing site so an inactivity auto-lock
  cannot close it again while the build sits in `swift build` or waits on
  notarization. `security find-identity` passing was never evidence that signing
  would work: it lists an identity straight out of a locked keychain, because
  only the private key is sealed. A keychain that is locked in a session which
  cannot be prompted now fails in pre-flight instead, naming the keychain and
  printing the remedy. Machines with no dedicated build keychain, and sessions
  that already hold theirs open, are untouched.
- **Flipping your Mac between light and dark no longer leaves a Typewriter
  window in two halves.** The native tab bar and the toolbar's toggles jumped to
  the incoming half immediately while the titlebar, toolbar, sidebar and traffic
  lights stayed in the outgoing one — the seam landing on the split divider —
  and an open tab you were not looking at could keep the old half for the rest
  of the session. The window's half now has a single owner: the chrome pass
  writes it, the repairs that run between screen updates may only ever paint the
  half a window already has, and the setting change itself re-dresses every open
  document window instead of only the ones that happen to be redrawn. Cold
  starts, skin switches and the white preview page are unchanged.
- A deeply nested file in the workspace tree is readable again. The indent rail
  charged 22 pt per nesting level, so at the sidebar's minimum width a depth-5
  row had roughly 13 pt left for its name — enough for `2026-06-04_t…` and
  nothing that told two siblings apart. A level now costs 11 pt (the depth
  guides stay), which returns ~55 pt of that row to the filename, and every row
  title, search hit and search path elides from the MIDDLE instead of the tail,
  so a date-prefixed name keeps both its date and its distinguishing suffix.
  Non-markdown rows also stop drawing their own indent from a private
  `depth * 14 + 15`: they use the same guides and disclosure slot as document
  rows, so a foreign file finally lines up with the files it sits between.
- The download page can no longer advertise a checksum that belongs to no
  downloadable artifact. A lane that produces a notarized DMG now stamps the
  SHA-256 of that exact DMG into `docs/index.html` and verifies it, instead of
  waiting for a human to paste one — a hand-filled checksum can come from a run
  that failed, and the next successful run necessarily produces a different DMG.
  The page is also checked in pre-flight, before anything is built or copied to
  the internal release shelf, and every check is fail-closed: a missing,
  unreadable, read-only, reshaped or wrong-version page — or one sitting in a
  directory or behind a symlink the stamp could not have written — fails the
  release instead of passing for lack of a match, and fails it before the build
  rather than after the notarization round trip. What is asserted is the whole
  published claim, at both ends of the run — the checksum, the algorithm the
  page names it with, the version the panel declares, and the artifact every
  download link on the page points at — so a release cannot report success for
  a page pairing this build's checksum with another version's number, with a
  link serving somebody else's bytes, or with a label telling readers to verify
  it as an MD5. The final gate reads the page once and asserts all of that
  against that single snapshot, then proves the snapshot is still the page on
  disk, so the published claim can never be assembled out of two different
  revisions of the file. Because this repo is worked in shared worktrees,
  stamping is also concurrency safe: the page is rewritten by renaming a fresh
  copy into place, and an edit that lands while the release is stamping or
  validating aborts the run instead of being silently overwritten. Lanes that
  publish nothing (`make release-local`, `make release-appstore`, any
  `--no-notarize` run) neither stamp nor gate on the page.
- A release without `--clean` no longer stalls or dies while retiring the
  previous `dist/Pensieve.app`. SwiftPM copies `Bundle.module` resources
  read-only, so the stale bundle carried unwritable `Assets.xcassets`
  directories: the layout stage's plain `rm -R` prompted per file on a terminal
  and then failed with `Permission denied` on their children. The stage now
  restores owner write access on non-symlink entries below that exact bundle
  before removing it, for both the Developer ID and Mac App Store lanes, and
  refuses any other path shape or a symlinked bundle root.
- A new tab from the tab bar's "+", `Cmd+T` or `Cmd+N` is an editor titled
  `Untitled.md` from its first frame. Its draft used to be created several
  run-loop turns after the tab was already presented and selected, so under load
  the tab spent seconds as a fully interactive launcher — New File / Open File /
  RECENT, window title **Pensieve** — wedged between the user's documents. The
  draft is now seeded where the window is constructed, on the same clock as the
  presentation; the later startup pass is idempotent, so it can neither renumber
  the tab nor discard what was typed into it in the meantime.
- The sidebar's **Open Files** list no longer trails the tab bar. A new tab is
  published into the open-document list when its window is created — before it
  joins the tab group and is ordered front — instead of only when its SwiftUI
  root attaches, so a burst of new-tab requests shows one row per tab
  immediately. The pending row is reconciled rather than duplicated when the
  attach lands, and is retired with its window, so a closed or abandoned pending
  tab leaves no phantom entry.

- Automated and manual isolated smoke now prove the calling terminal's bounded
  `System Events` Automation and Accessibility route before staging, retiring,
  or launching any test identity. A TCC denial is reported as an
  environment-inconclusive result and cannot leave another application,
  profile, Open Recent row, or support tree behind; manual smoke also keeps an
  existing experiment intact when that preflight is unavailable.
- Isolated manual and automated smoke cleanup now accounts for WebKit's Darwin
  per-user state explicitly. Schema-5 manifests pin the canonical `C` and `T`
  roots plus the exact GPU, Networking and WebContent paths; cleanup removes
  late-written run-owned `C` cache, strictly validates protected empty
  per-identity filesystem entries under the OS-managed `T` root without trying
  to delete them, and reports that payload-free residue honestly. Legacy
  two-phase schema-4 coordinates remain cleanup-only after current bounded
  validation so an interrupted older smoke does not become an undeletable
  zombie; that validation is not authenticated provenance, and no legacy
  manifest can authorize a new launch.
- Settings no longer participates in SwiftUI scene restoration or the native
  document tab graph. Pensieve now owns one retained AppKit window titled
  **Settings**, excludes it from tabbing and Saved Application State, and
  reuses it across repeated `Cmd+,` and close/reopen cycles. **General** and
  **AI** remain panes inside that window instead of becoming detached top-level
  or blank Mission Control surfaces; AI onboarding captures and dismisses its
  document sheet, waits for the native ownership edges to detach, then opens
  the same window on the AI pane. Every Settings entry point shares one final
  native-modal gate: while a modal window, attached sheet, or sheet parent
  remains, Pensieve leaves the window graph untouched, reports that the current
  dialog must close, and requires an explicit retry. If the already-visible
  Settings window owns that relationship and no exact document error surface
  does, its retained model owns the same non-modal message instead of assigning
  it to an unrelated historical document. An already-visible Settings window
  renders that message; a hidden auxiliary window stays hidden and reports the
  blocked retry with a beep plus trace rather than violating the no-ordering
  gate. A bounded teardown failure reports through the originating
  document's non-modal error surface and cannot queue a second onboarding sheet
  over the unresolved pair. When Settings is key, `Cmd+W` closes Settings
  itself and document-scoped commands cannot mutate the window behind it;
  application-level New/Open remain available. The isolated UI smoke
  independently vetoes both Accessibility duplicates and a surviving
  WindowServer shell after Settings closes. Source-level lifecycle coverage
  injects sheet relationships and notifications instead of attaching or
  ordering real test windows onto the operator's active desktop.
- Release provenance verification is now invariant to macOS `/var` ↔
  `/private/var` path aliases, and isolated smoke cleanup can retire read-only
  staged resources without an interactive terminal prompt. Toolbar smoke also
  resolves its exact PID again before each menu action, so WebKit process churn
  cannot stale a positional Accessibility process reference mid-scenario.
  Native toolbar-menu checks now issue exactly one semantic press, then poll
  freshly resolved Accessibility elements for the menu instead of treating one
  stale 300 ms sample as a swallowed first click. The enclosing toolbar
  watchdog now sits above the cumulative worst-case duration of those bounded
  waits, and stage-level focus-regain breadcrumbs identify the exact blocked
  Accessibility operation instead of misreporting a loaded WindowServer as a
  product hang. A public-API AX/CoreGraphics probe now proves that the file and
  untitled buffers share one presented native tab surface by switching tabs,
  observing the editor content change and returning to the original tab. Its
  process-global AX timeout also bounds descendant tab/window reads and failure
  inventory; an action-timeout result is accepted only after the selected state
  and document content prove that the requested switch happened.
  Background WindowServer watchers are reaped by exact child PID through
  bounded natural, TERM and KILL phases, so a failed smoke cannot hang cleanup
  or signal an unrelated process. Synthetic Recent Documents and profile-namespace cleanup races
  now live under the test fixture's temporary home instead of mutating or
  requiring TCC access to the operator's protected Library state.
- Release builds made from an immutable exact-commit snapshot now preserve the
  package's declared test-target layout. SwiftPM plans every declared target
  even for a product-only `swift build`; omitting `Tests/PensieveTests` made it
  misclassify production sources as test sources and abort with an overlapping-
  sources error before signing or notarization. Read-only snapshot templates
  are also materialized as writable bundle outputs before release metadata is
  stamped, without weakening the immutable source snapshot. Post-staple
  provenance verification now recognizes only Apple's exact
  `Contents/CodeResources` notarization ticket as platform-owned material;
  app-owned resources remain sealed, and notarized DMG-only retries now require
  a locally valid stapled app ticket before packaging. DMG staging cleanup now
  unlocks only the disposable copied directory tree, so resources inherited
  from the immutable snapshot cannot abort an otherwise valid notarized release
  while the signed and stapled source app remains untouched.
- `make release-clean` now also retires an exact read-only `Pensieve/.build`
  cache non-interactively before resolving SwiftPM dependencies. That cleanup
  is bounded to the literal package cache, rejects symlinks and non-directories,
  and cannot turn a terminal-attached release into a series of `rm`
  confirmation prompts for immutable dependency checkout files.

### Added

- The source panel is now set in each theme's own monospace family — Sometype Mono (Parchment), JetBrains Mono (Graphite, Ink), IBM Plex Mono (Porcelain), Spline Sans Mono (Typewriter) — across body text, bold/semibold spans, inline code, the caret's typing attributes, the autocomplete ghost, and the line-number gutter. `Default` and `Raw` keep the system monospaced face.
- Task lists gained a third checkbox state: `- [~]` ("in progress") is highlighted in the source panel like `- [ ]` / `- [x]` and renders in preview as a diamond inside an accent-coloured frame.
- Recovered Drafts get their own launcher section, rendered only when it is not empty, with **Open**, **Save As…**, and **Discard** — replacing the old behavior where an unsaved crash draft was claimed automatically by whatever window happened to load next. A draft stays in that section until you decide about it: saving it, discarding it, or answering Don't Save when it closes. Nothing else removes it — not its age, not how many drafts you have, and not restarting Pensieve.
- A new Settings > General toggle, **"Automatically save changes to files that already have a location,"** is ON by default: a document that already lives on disk saves and closes without a prompt, after a final flush. Turning it off restores a save prompt on every close, for every edited document. An untouched empty draft closes silently; an edited untitled draft always asks where to save. Crash recovery protects both drafts and dirty file-backed buffers in either mode without automatically overwriting the original file.
- Non-markdown files no longer disappear from a workspace's sidebar tree: a file whose extension isn't `.md`/`.markdown`/`.txt` (or has none at all) now shows up greyed-out and inert — no open-on-click — with an "Add .md Extension" repair action in its context menu for extensionless files. These foreign files stay hidden by default; a new View menu **"Show All Files"** toggle reveals or re-hides them instantly, with no rescan.
- **Every row in Open Files says how to close it.** Putting a file away meant already knowing ⌘W, or finding "Close from Open Files" in the row's context menu — nothing on the row itself showed that it could be closed at all. Hovering a row now reveals an "×" at its trailing edge, and it is the same close as the menu item: a document with unsaved changes still asks Save / Don't Save / Cancel in the window that owns it, and Cancel leaves the row exactly where it was. The "×" holds its place in the row while hidden, so hovering never shifts the file names beside it.
- **You now choose whether starting Pensieve reopens the files you left open.** A new Settings > General toggle, **"Restore session on launch,"** is ON by default and keeps today's behavior: a cold start rebuilds your workspace and reopens the files you left open. Turn it off and Pensieve opens one empty launcher with zero documents — but still in the workspace you work in: your folders and their sidebar are always-alive configuration, not session, so they come back on every start. Pensieve's working set is the sole restore authority; managed windows opt out of AppKit Saved Application State so legacy system restoration cannot open a second copy behind the toggle.

### Changed

- **New is deterministic in Pensieve v1.** `Cmd+N`, `Cmd+T`, and the native tab
  bar's `+` create an editable tab in the current document host regardless of
  macOS's global "Prefer tabs when opening documents" setting. An idle launcher
  may take the first draft in place; an occupied host never turns New into an
  unrelated standalone window. During a zero-window attach gap, rapid New
  requests are counted rather than collapsed: one host is created and every
  gesture becomes its own editable tab. If Finder is already opening a file,
  that same host keeps the requested file and queued New gestures follow as
  tabs instead of replacing it or spawning another host.
- **Typewriter now follows your Mac's light/dark setting**, and it does it with two palettes of its own rather than by turning into a system theme. Set your Mac to dark and the window is the dark one — `#171717` titlebar over a dark source panel; set it to light and the same skin turns the window and the source panel white. The **page stays white either way**: the sheet is what you are reading, and it is paper in both halves, so the preview never follows the window into dark. Switching the system setting re-dresses open windows live, and an exported PDF is always the light sheet — exporting from a dark Mac no longer produced a dark document. Both halves stay on Typewriter's one grey ramp with no colour at all. A theme saved as Typewriter stays Typewriter; there is nothing to re-pick.
- The toolbar's active toggles — Rich Markdown, Auto Reload Preview, Scroll Sync, Dictation, AI Autocomplete — now fill from the active theme instead of the system accent: sienna on Parchment, deep slate-teal on Graphite, iris on Ink, clinical teal on Porcelain, mid grey on Typewriter — which stays achromatic, one step up its own grey ramp. `Default` and `Raw` keep the accent chosen in System Settings.
- **Closing a document is now a conscious decision, not a silent teardown.** A dirty untitled document asks Save As… / Don't Save / Cancel; a dirty document that already has a location asks Save / Don't Save / Cancel; a clean, untouched document still closes without asking. Cancel, or a save that fails, always leaves the window open with nothing discarded. The same pass now gates the red close button, ⌘W, Dock quit, and Quit Pensieve alike, so none of them can drop unsaved work behind another window's back.
- **Closing a document's own tab retires it from Open Files** once the close actually completes — ⌘W or the sidebar's "Close from Open Files" followed by Save or Don't Save both retire the file, Cancel leaves it exactly where it was, and reopening the same file afterwards re-adds exactly one row. Closing the whole window it lived in, or quitting the app, leaves every file that window held in Open Files for the next launch to restore — only a document-level close is a decision to stop tracking the file.
- **A recovered draft never disappears on its own.** Starting Pensieve used to sweep the recovery folder before the launcher appeared: any draft you had not come back to within 30 days was deleted, and once you had more than 20 the oldest ones were deleted too — silently, with no warning and no way to get them back, even though a draft is by definition the only copy of that work. Writing a new draft could evict an old one on the spot for the same reason. Both rules are gone. A draft is removed when you save it, discard it, or answer Don't Save when it closes, and at no other time; the pass Pensieve makes over the recovery folder at launch now only looks.

- Every window now opens on an explicit intent — cold launch, Dock reopen, the tab bar's "+", or a specific document — instead of inferring what to show from a sticky flag. A launcher opened mid-session (the last document window closing, or a Dock reopen with nothing on screen) rebuilds the workspace and sidebar but selects no document and never silently reclaims a leftover crash draft; a workspace-validation pass that lands after a close can no longer resurrect the document you just closed.

- **The empty state's Recent files and "New File" now answer the pointer.** The two fastest ways into a document were the two things on screen that looked dead: no highlight under the pointer, no cursor change, and nothing at all on the click — the row simply sat there until the document appeared, which is exactly the moment you click it a second time. Rows now light up on hover, deepen while held, and show the pointing-hand cursor, in the same accent the sidebar's rows already use, on both the detail pane and the sidebar.

- **Clicking a file opens it as a tab instead of taking over the one you are reading.** A click in the workspace tree, on a search result, or on the context menu's "Open" used to swap the document out from under the current window — the VS Code model — so reading two files meant losing your place in the first. A click is an explicit open, so it now lands exactly where ⌘O and a Finder "Open with Pensieve" land: a native tab next to the one you are in, with your current document untouched. A file that is already open is brought forward rather than opened twice, whichever window you click it from, and an empty window still takes the file itself instead of putting a second tab beside itself. "Open in New Window" is gone from the context menu: with every open landing as a tab it was a second button for "Open".

### Fixed

- **A “fresh” smoke can no longer inherit another Pensieve's state or silently
  test old code.** Manual, automated UI, BUGMAP and search-memory runs now stage
  a UUID-namespaced bundle whose process/executable, defaults, Application
  Support, Keychain, Open Recent, Saved State, caches and LaunchServices entry
  belong to that run alone. Before any witness is seeded, the harness verifies
  the exact runtime identity and manifest, verifies trusted signed build
  provenance down to the current runtime inputs and normalized executable/FFI
  payloads, and requires one empty launcher to remain empty across a
  three-second census. Process control retains the exact
  `NSRunningApplication` instead of trusting a reusable PID. Cleanup is
  manifest-scoped, waits out late Recent Documents writes, verifies the final
  LaunchServices state, and fails closed rather than guessing or touching
  production Pensieve state; every newly minted experiment or independent
  automated scenario receives a different identity, while an explicit manual
  reopen retains only that experiment's identity for persistence testing.
- **The File menu no longer disappears with your last window.** Closing every
  window keeps Pensieve running, but the menu bar went with them: New, Open,
  Open Recent and Open Folder all vanished, ⌘N, ⌘O and ⌘T did nothing, and the
  only way back into the app was clicking the Dock icon. With zero windows the
  File menu now keeps New File (⌘N), New Tab (⌘T), Open File… (⌘O), Open Recent
  and Open Folder… (⇧⌘O). The app-global About item also keeps Pensieve's own
  build-identity panel, and Quit keeps the protected all-window decision even
  while no document command target exists. New opens a host already holding an
  empty draft; rapid additional New requests become tabs in that host. Open
  lands its file in the same guarded host lane a Finder open uses. With a window
  on screen every one of these behaves exactly as before.
- **Opening a file no longer disappears into a windowless Pensieve process.**
  After the last window is closed, Finder/Open With or `open` now creates one
  explicit-document host and drains the queued URL into it instead of waiting
  invisibly for a later Dock click to happen to create a launcher.
- **Startup restore now remains one transaction across modal and close turns.**
  A modal pause keeps the same ref pending and the onboarding gate closed; if
  the pinned host closes between turns, later tabs re-pin to a live restore
  survivor and the final ordering never resurrects the closed window. If the
  user creates or selects a non-restore tab while that multi-turn pass is still
  running, completion now preserves the newer selection instead of stealing
  focus back to the last restored tab.
- **One live recovery copy now follows the live buffer instead of its latest
  window label.** Renaming/rekeying a buffer preserves its recovery identity;
  actually replacing that buffer releases the claim so the launcher can offer
  the emergency copy immediately. A stale launcher row cannot Save As or
  Discard a copy currently owned by a live tab; the owning tab itself can still
  discard after confirmation, and a storage failure is reported honestly
  instead of being mislabeled as another-window ownership. Converting a
  file-backed record to an untitled one remains fail-closed if its old
  source-path sidecar cannot be removed. Moving the selected source file to
  Trash also releases the live claim before clearing its session, so the one
  emergency copy is visible now
  instead of returning only after relaunch. An original-write plus
  recovery-write failure is reported as one
  stable condition, so its two internal errors cannot resurrect a dismissed
  banner on every debounce tick. A failed explicit Cmd+S now uses that same
  immediate recovery fallback without claiming that the stale original was
  saved. This also covers a recovered file's Save to Original action: a failed
  Cmd+S, close, or quit refreshes the same recovery item with the latest edit
  and preserves its original-path association. Later recovery ticks keep that
  identity and continue saying that the original is stale instead of silently
  clearing the status. Close and quit remain vetoed until the original itself
  accepts the bytes; a later successful original write still retires the
  emergency copy.
  When auto-save is off and a later recovery tick succeeds, Pensieve keeps the
  original-write failure separate from the resolved recovery failure and says
  the emergency copy is safe instead of publishing a contradictory status. If
  a conscious Discard cannot retire its recovery payload, document close and
  Clear Open Files stop with the live buffer still dirty. Global quit now offers
  a deliberate **Quit Anyway**
  escape hatch after the safe **Keep Pensieve Open** default: one confirmation
  settles the remaining Discards in that quit pass while retaining the failed
  recovery copies and warning that they may reappear after restart. Cancel and
  original-plus-recovery double-write failures remain hard vetoes.
- **Unattended saves preserve the file around the Markdown.** The atomic
  replace-existing write publishes a new inode, so Pensieve now carries across
  the original mode, ownership, ACLs, extended attributes/Finder tags and
  creation metadata while keeping the replacement content's new modification
  time on volumes that support and permit it. `ENOTSUP`, `EPERM` and `EACCES`
  make metadata preservation best-effort so content replacement can still work
  on SMB, exFAT and restricted volumes; unexpected I/O failures and a missing
  target still abort before publication.
- **Live Trash reconciliation now covers ad-hoc files without mistaking a
  lookalike folder for macOS Trash.** Workspace files still leave Open Files on
  their watched scan; files opened outside every workspace are checked when
  Pensieve becomes active again after Finder. The missing-volume fallback only
  accepts `/Volumes/<volume>/.Trashes/<uid>/...`, not an arbitrary nested folder
  with the same component names, and healthy files no longer pay an unnecessary
  per-volume Trash lookup on every scan. Activation reconciliation is subscribed
  once per process and runs one pass per distinct shared working set, rather
  than repeating the same file checks once for every open window.
- **The sandboxed bookmark rewrite keeps the grants it promises.** Fresh
  bookmarks are resolved before old security scopes are released, and the
  resolved security-scoped URLs — not plain document URLs — are activated for
  the surviving roots and tabs. Failed grants are distinguishable and traced.
  Under XCTest, Recovery, workspace metadata, the search index and document AI
  state now share one process-scoped temporary Application Support root unless
  an explicit smoke root is supplied, so a forgotten singleton cannot write to
  the operator's production data.

- **Saving a recovered draft from the launcher no longer creates a file that
  Pensieve immediately forgets.** The file was written and the recovery copy
  retired, but the destination skipped the normal Save As registration path:
  it received no Open Files membership or ad-hoc bookmark and never appeared in
  native Recents. A successful launcher Save As now completes that fan-out while
  leaving the launcher empty — saving a rescue copy does not silently open it.

- **A native tab bar no longer covers the top of the sidebar.** When a window
  gained tabs, AppKit added a strip below the toolbar while SwiftUI kept laying
  out the sidebar from the toolbar edge. The workspace title, creation buttons
  and search field could therefore sit beneath the full-width titlebar
  background. Pensieve now measures the public bottom titlebar accessories and
  applies exactly that height to the sidebar; an untabbed launcher keeps its
  original layout.
- **The native tab `X` can no longer bypass the unsaved-work close guard.** On
  macOS 27 the real tab control reaches `NSWindow.close()` directly, while the
  existing protection covered `performClose` / `windowShouldClose` and the
  later teardown notification could only write a recovery copy. A dirty
  file-backed tab could therefore disappear without Save / Don't Save / Cancel
  even with auto-save OFF. Both AppKit close routes are now guarded, a settled
  sheet gets a one-shot non-recursive close, and the scene-window guard is also
  refreshed when SwiftUI replaces its delegate without changing document
  metadata.
- **Recovered edits to an existing file are no longer anonymous ghosts.** With auto-save off, Pensieve now keeps a periodic emergency copy while leaving the original file untouched; with auto-save on, the same recovery path is the immediate fallback when writing the original fails. Each live buffer updates one recovery identity, and a file-backed record carries the original path, appears as **Unsaved changes — <filename>**, and states that it is an emergency copy. Opening it never writes anything by itself: the recovered buffer offers **Save to Original**, **Save As…**, **Don't Save**, and **Cancel**, and retires only after a successful explicit save or a conscious rejection.
- **Close and quit no longer consent before the last fallible content write.** Pensieve attempts the original file and then RecoveryStore while the window can still veto teardown. If neither destination accepts the bytes, red-X close and quit stay open with the dirty buffer intact and a data-loss message. A successful recovery fallback permits an unattended close or quit because the bytes are durable, but keeps the original-file failure visible and never claims that the stale original was saved.
- **macOS no longer restores a second document/window graph behind Pensieve.** Managed launcher and document windows opt out of AppKit Saved Application State, and the legacy value-based SwiftUI document scene has been removed. The Restore Session setting and Pensieve's working set are now the one source of truth, so restore OFF cannot be contradicted by an older system-saved window payload.
- **Pensieve now tells you when something failed, instead of only recording it.** Every failure the app noticed — a folder it could not open, a file it could not save, a crash-recovery copy it could not write — was written into a field that no part of the interface ever read. Nothing appeared, nothing was logged where you would see it, and the operation simply looked like it had worked. A failure now shows up as a line in the window that hit it, and in that window only. It is deliberately quiet: nothing about it is a dialog, it never takes your cursor, and it can appear or disappear while you are typing without dropping a keystroke. One class of failure is dressed more prominently, because it is the one that can cost you your work: when Pensieve could not write your text anywhere on disk and the only copy left is the one on screen. That one also behaves differently — it stays until the work is actually saved, an ordinary message arriving later cannot push it aside, and closing it puts the line away without pretending the problem is solved, so a save that keeps failing every second and a half will not keep reopening the line you just closed. Save the work with Save As… and it goes away on its own; if the same trouble happens again afterwards, you are told again.
- **Importing a Word or PDF file no longer treats a failed crash-recovery copy as a finished import.** That conversion has no file of its own, so the recovery copy Pensieve writes for it straight away is the only other place the text exists. If that write failed — no room left on the disk, a recovery folder you no longer have permission to write into, or one replaced by something that is not a folder — the import went on to announce itself as finished and cleared the error on the very next line, so nothing anywhere recorded that the conversion had no safe copy. The converted document now keeps its unsaved marker and its text, the failure is reported in that window — a named line that stays up, since the conversion is the only copy — instead of being wiped, and nothing on disk is touched. Save it yourself with Save As… — Pensieve starts no retry of its own, though a further edit can re-arm the automatic save and hit the same failure again.
- **A note you threw away no longer comes back on its own.** With a document open in Pensieve, deleting its file — dragging it to the Trash in Finder, removing it from a script, letting a sync client take it — left the editor holding the text and still pointing at the path the file used to have. The next automatic save went to that path, and since nothing was there any more it did not update a file, it **created** one: the note reappeared exactly where you had removed it from, beside the copy sitting in your Trash, with nothing on screen to explain it. Closing the window did it too. Automatic saves now write only a file that is still there; when the file is gone the write is refused instead and your text stays exactly as you typed it, still marked unsaved. Nothing is lost by the refusal: closing the document with ⌘W keeps the window open, the same as it already does when a save fails, and a window that goes away regardless keeps your text as a recovered draft. Saving on purpose is untouched — ⌘S, Save As…, and answering **Save** to a close prompt still write the file, including writing it back after it has gone missing, because that is what you asked them to do.
- **An unsaved document you keep closing leaves ONE recovered draft, not one per close.** A file that already lives on disk is kept as a recovered draft when its window goes away without the text reaching that file — auto-save turned off, or a save that failed — so the work is never lost. Each of those stashes was filed as a brand new draft, though: closing the same document ten times put ten copies of it in Recovered Drafts, and since a draft is only ever removed by your decision, they stayed there forever and the recovery folder grew without bound. A buffer now keeps the draft it already wrote and updates that one in place, so one document is one draft however many times you close it. Saving the file in the window that made the stash retires it — the work is on disk, so there is nothing left to recover. A draft left behind by a window you have already closed still waits for you in Recovered Drafts until you save or discard it.
- **An onboarding sheet can no longer become the owner of document tabs.** A
  sheet may temporarily become the key AppKit window without being reported as
  a global modal window; opening or restoring a file in that moment used to
  treat the sheet as the current document target, assign it Pensieve's tab
  identity, copy its compact frame to the new document, and merge the document
  into it. Native tab mutations now accept only explicitly owned document
  roots and stop while any member of that tab group has an attached sheet.
  Panels, child windows, Settings and other transient surfaces remain outside
  the document navigation graph, and a queued callback cannot republish a
  factory window after it has closed.
- **Restoring a session no longer splits its tabs into extra windows when AI
  onboarding appears.** Session restore arrives over several run-loop turns;
  the onboarding sheet could become the key window between two of them, so the
  next document rejected the sheet and fell back to a standalone window. One
  restore now pins one document host for the whole pass, and onboarding waits
  until every restored tab has joined and the transaction has completed its
  final selection decision — including preserving a newer tab the user chose
  while restore was still running.
- **Agent dispatch now says what actually happened.** The green confirmation
  previously read “Dispatched” and ended with a “Done” button even though the
  receipt was not a completion result. A recorded positive worker PID now says
  **Run started** without claiming the worker is still alive. A valid run ID
  whose spawn record misses the bounded wait says **Run accepted · launch
  unconfirmed**, preserves the run ID and any report path, and warns against a
  duplicate dispatch instead of fabricating `exit 1`. Reveal appears only when
  a report path exists; Check Status appears only when the receipt names the
  observer agent or the dispatch explicitly selected one positional agent. A
  default swarm gets no guessed Terminal command, and a genuine rejection gets
  no status action for a run that never started while retaining its real exit
  code and any run/report identifiers. Dictated dispatches use the same
  accepted-but-unconfirmed explanation. Closing the sheet or Terminal still
  does not stop a detached run.
- **A new draft's focus request cannot arrive late.** New creates one request
  bound to that document session and waits until its editor has a window before
  trying to make it first responder. The attempt itself consumes the request:
  if AppKit refuses it, the current responder remains in place and a later
  SwiftUI render cannot replay the request and steal focus.
- **The isolated UI smoke no longer turns an early failure into a successful
  exit on the system Bash.** Optional timeout prefixes and toolbar expectations
  are now safe when empty under macOS Bash 3.2, and cleanup preserves the
  smoke's original exit status instead of replacing or reclassifying it. INT
  and TERM now exit as 130/143 even when sent only to the script, and cleanup is
  installed before `caffeinate` or staging begins so an early error cannot leave
  a process keeping the operator's display awake. The staged identity also uses
  its own Keychain service, so smoke cannot read the operator's production AI
  provider key. Every runtime smoke now mints a complete per-run identity across
  executable/PID, bundle/defaults, Application Support, Keychain, Open Recent,
  Saved State, caches and LaunchServices, pins it in a manifest, and proves one
  empty launcher before creating a witness. Independent UI-smoke scenarios
  retire and re-prove that capsule between probes. Cleanup re-authenticates the
  exact process before every signal and preserves the bundle, manifest and
  owner root when any step fails, rather than deleting the only safe retry
  handle or letting a survivor become the next run's ghost.
- **A large document no longer pins the app at full CPU for as long as it stays open.** Once a multi-megabyte note was on screen, the editor kept asking whether its text had changed by reading the entire document and comparing it character by character — twice for every pass the interface made, and it makes them continuously. On a 17 MB file that answer took longer to produce than the interval between the questions, so the app sat at 100% CPU indefinitely, ignoring the keyboard and the mouse, with nothing on screen to explain why. The editor now recognises unchanged text without reading it, so the question costs the same whether the document is a paragraph or a novel. A side effect of the old comparison is fixed with it: text that differed from what was on screen only in how its accents were composed counted as "unchanged" and never reached the editor.
- **Opening a large document no longer freezes the window.** Reading a multi-megabyte note, colouring it, and rendering its preview all happened in the instant the click was handled, so the app stopped answering for as long as all three took together — no spinner, no title, nothing to say the click had even landed. A document over a megabyte now opens in stages: the window or tab takes the file's name and place immediately and shows an "Opening …" spinner for it, while the file is read in the background and the colouring and preview arrive as they are ready. Documents under that size open exactly as before, in one go. Whatever you do next wins — opening another file, or closing the window, drops the read instead of letting it arrive on top of you — and the document stays read-only until its text is really there, so a ⌘S during the open cannot write an empty file over the one being read.
- **A very large note no longer freezes a second time, moments after it has opened.** Staging the open put the file on screen quickly, and then — a fraction of a second later — the window locked up again for minutes, with the spinner already gone and the text already showing. Colouring a document happens in pieces small enough to fit between frames, but one pass never went through that: the one that runs after an edit touches a code fence. Opening a file counts as such an edit, so the pass that had just been carefully spread out was queued up again right behind it, whole. On a 17 MB note that is the entire file re-coloured in one go, and the same freeze came back on every restart that restored it, and on every keystroke on a fence line afterwards. That pass is now cut into the same small pieces as the rest: what is on screen is coloured at once and the remainder follows in the background, for code blocks and ordinary prose alike. Notes below a megabyte are coloured in one pass exactly as before.
- **Undoing your writing no longer leaves AI autocomplete continuing from the text you took back.** The editor listened for undo on the history a surface keeps only while it has no window, so once the editor was actually on screen that hook never fired again: ⌘Z rewound your document while the next suggestion was still written as a continuation of the sentence you had just removed. Undo is now heard in the window the editor is hosted in, so a suggestion always continues from what the document really says.
- **Starting Pensieve with a dozen files open no longer hangs the app.** Reopening the files you left open cost more the more of them there were: each restored tab was brought to the front as it arrived, and macOS answers a new tab by resizing every tab already in the group — which made each of those tabs lay itself out again, all the way down to re-rendering its document's preview. With a large workspace open the launch could sit at full CPU for minutes before drawing anything, and the app grew past a gigabyte of memory doing it. Restored tabs now join the window quietly, so bringing back twelve files no longer costs twelve times more than bringing back one. Each tab still has to draw itself once, and the window used to sit frozen for all of them together — several seconds of a window that is on screen and will not answer. The tabs now arrive one at a time, so the window responds throughout while the rest of your files come back. Same files, same order.
- **In an uninterrupted startup restore, the final restored working-set entry remains in front.** The first restored file is loaded into the window the app starts in, and that window announced itself late enough to be treated as freshly opened — so it jumped in front just after the restore had finished and replaced the tab the restore transaction had deliberately selected. A newer tab the user chooses while restore is still running still wins. The v1 working set stores file membership and order, not a separate selected-tab snapshot; exact tab order and selection at quit remain part of the planned true session snapshot.
- **A file you left open comes back once, not twice.** The record a launch restores from identified files by the permission token stored with them, and that token is not stable — reopening a file could add a second entry for it, and a launch turned every entry into a tab. Files are now identified by where they are, so a record that already grew a duplicate is collapsed on the next launch (or the next time you open that file) instead of coming back as two tabs on one document.
- **A file you threw away stays thrown away.** A document moved to the Trash still exists on disk, so the launch happily reopened it — from your side, a deleted file came back as an open tab on every start. A file whose record leads into the Trash is now treated as gone: it is not reopened, and its record is dropped.
- **A large document no longer freezes the window for minutes while the line numbers redraw.** The gutter numbered its rows by walking the document from the very first line on every repaint, and that walk typeset each line it passed — so a repaint laid out the whole file, however little of it was on screen. Since a repaint is posted on every scroll and every editor layout pass, and the layout for lines that are not showing is thrown away again, the same whole-file typesetting ran over and over: on the reported file the main thread sat at 100% for around two minutes, and even a 200 KB document cost 1.7–2.7 seconds per repaint once the themed faces landed. The gutter now starts at the first line actually on screen and stops at the last one, reading the row's number from the text instead of counting its way down to it. The numbers, the active-line marker and the rendering are unchanged.
- **Undo no longer crashes the app after an editor surface is rebuilt or closed.** A live theme switch rebuilds the editor, and closing a tab tears it down — but the window kept the undo history that belonged to it. Every keystroke's undo entry pointed at that editor's text storage, which was already gone, so the next ⌘Z reached into freed memory and the app quit on the spot. An editor now clears its own entries out of the window's undo history as it goes, on every close path, so ⌘Z afterwards simply has nothing left to undo.
- **The toolbar's Rewrite with AI menu says its name again.** Reshaping the toolbar to fit moved the menu out of the grouped segmented control and gave it its own place in the toolbar — and a control standing on its own does not inherit the name from its label the way a segment did, so VoiceOver announced it as "wand.and.stars menu button", the raw symbol name. It now states its name explicitly, as the appearance menu beside it already did.
- **A window holding unsaved work always asks before it closes.** ⌘W asked; the red close button and a tab's `×` asked only in the windows Pensieve builds for itself. The window every launch starts in is built by the system instead — and that is the window your restored session lands in, the one a file opened from the Finder at startup goes to, and the one ⌘N types a new draft into. Its close button skipped the question outright: the unsaved text was quietly turned into a recovered draft rather than offering Save / Don't Save / Cancel, and a document you had never saved simply stopped being on screen. Every window now carries the same conscious close, and the sheet still leaves the window and the buffer exactly as they were when you cancel.
- **Retiring a crash draft leaves nothing behind.** A draft is stored as two files — its text and a small sidecar holding the name it had — and retiring one removed only the first. The leftovers were invisible in the app and nothing ever collected them, so the recovery folder grew by one dead file for every draft that was saved away or discarded.
- **The last document window closes for good.** Closing it brought the file straight back: the app replaces a closing final window with a fresh launcher, and that launcher ran the same startup restore that reopens whatever you left open at quit — so the document you had just closed was immediately reloaded, and short of removing its Open Files row there was no way to put it away. The working set is now restored once, when the application starts, not every time a launcher window appears.
- **Converting a Word or PDF file in a background tab no longer loses the conversion.** An import tab holds nothing until its conversion finishes, so while the work was in flight the tab looked like an empty launcher — and if you switched to another tab before a large file finished, the housekeeping pass that clears away empty launchers could close it and throw the result away. A window with an import still running now counts as holding work, like an unsaved draft does.
- **Mermaid diagrams in an exported HTML file follow the theme you exported.** The page's colours were fixed to the skin while the diagram picked its own palette from the reader's system light/dark setting, so a Typewriter export opened on a dark Mac put a dark diagram box on a white page, and Graphite on a light Mac did the reverse. Diagrams now read the same colour tokens as the rest of the page, so `Default` and `Raw` still follow the reader while a fixed skin no longer disagrees with itself.
- **A task marker has to be literally written to become a checkbox.** Encoding any character inside it — `- [&#126;] wip`, or a marker left unterminated — still produced an in-progress checkbox, because only the opening bracket was checked against the source. All three characters are now verified.
- **Recent files with the same name AND the same folder name are told apart.** The disambiguating suffix added one folder, so `/a/project/README.md` and `/b/project/README.md` both read `README — project`. The suffix now grows until the rows genuinely differ, one component at a time and only for the names that collide — including when the folders match for several levels, as `/a/shared/project/README.md` and `/b/shared/project/README.md` do.
- **A launch reopens at most 12 files, not everything you have ever opened.** The list behind Open Files has always been capped at 12, but only in memory: the record a relaunch reads from kept growing with every ad-hoc file and was only ever trimmed by closing a row explicitly. Now that a launch reopens that record for real, a long-running install would have come up with dozens of tabs. The cap now applies to what a launch inherits as well, keeping the final 12 entries in persisted working-set order, and a file dropped from the list is dropped from the record with it — so nothing lingers invisibly waiting to come back. Switching among existing tabs does not turn this v1 list into a most-recently-used order.
- **Opening several files at once no longer loses the first one.** When the first file of the batch was a Word or PDF document, its conversion left the window looking empty, so the next file in the batch took the same window: a second Word or PDF file cancelled the first conversion outright, and a Markdown file appeared for a moment before the finished conversion replaced it. A window with a conversion running is now occupied, and every following file opens in its own tab.
- **A numbered task is a task in the editor too.** `1. [x] done` and `1. [~] wip` render as real checkboxes in the preview, but the source panel styled them as plain text and pressing Return on such a line continued it as a bare `2. ` instead of opening the next task. Both panels now recognise numbered task lines, in either `1.` or `1)` form.

- **Files you left open at quit come back as windows again.** A relaunch repopulated the list behind Open Files but never actually reopened anything, so the sidebar — which draws from the windows that exist, not from that list — came up empty and the documents you had been working in were simply gone. The restored files are now opened for real: the first takes the launch window and the rest arrive as their own tabs, with nothing opened twice. A session where you left nothing open still opens nothing.
- **A file opened from the Finder always arrives.** Pensieve routed an external open — double-clicking a file, dropping it on the Dock icon, `open` from a terminal — through the window the app had started in. Once that window was closed, and it usually is by the time you have been working for a while, the open had nowhere to go: the app came to the front still showing the document you were already reading, and the file you asked for never appeared, with nothing to say it had been dropped. An external open now lands in the window you are actually working in — the same window ⌘O and File ▸ Open File open into — so a file you double-click always shows up.
- **An exported PDF, HTML or DOCX carries the theme you are reading.** Every export path built its render request without a skin, so the export silently fell back to the default one and the offscreen renderer followed the exporting Mac's light/dark setting instead of your document. Typewriter, Ink and Parchment never reached an export at all.
- **Closing a file gives back the permission it took.** A file opened through a path spelled differently from its canonical form — which is what restoring a bookmark produces — registered its security-scoped access under one spelling and released it under another, so the grant stayed open until Pensieve quit.
- **Clear Open Files also retires a file you save during the pass.** If a dirty untitled document was saved while the list was being cleared, the newly created file survived in Open Files and in the stored bookmarks, because the pass was working from a list captured before the save happened.
- **An escaped task marker stays prose in more places.** `- \[~]` written with an entity-encoded bracket, or anywhere in a document that uses lone-CR line endings, was still promoted to a checkbox; the check now requires the source to really begin with `[`, and knows that a bare carriage return starts a line.
- **`- [~]wip` is no longer a task.** With no space after the bracket the source pane still drew a checkbox and pressing Return still continued the line as a task, while the preview — correctly — treated it as ordinary prose. All three now agree, which also settles the same case for `[x]` and `[ ]`.
- **The breadcrumb names the folder the document actually lives in.** With one workspace folder open inside another, the crumb picked whichever was added first, so a file in the inner project could be labelled with the outer folder.
- **Headings are set in the theme's own monospace family.** Every other face in the source panel followed the active theme; headings alone fell back to the proportional system font.
- **Find highlights stay readable, and stay visible.** On the dark skins the match wash was painted under whatever colour the text already had, leaving the active match around 2:1 against its background — below the contrast floor Pensieve applies elsewhere; matches now get ink chosen for the wash they sit on. Separately, a theme change on a large document wiped the highlights on its first repainted chunk and only restored them when the whole sweep finished — well over a second on a big file — instead of restoring them chunk by chunk.
- **A big fenced code block no longer freezes the window when the theme changes.** Repainting is done in bounded chunks, but a fenced block was allowed to widen a chunk to its own full length: measured on a 608 KB fence, one chunk held the main thread for 2315 ms. Chunks now stay bounded, and code inside a partially repainted block is still coloured as code — worst chunk on that same file drops to 223 ms.
- **Typing far from a code fence no longer strands it uncoloured.** Cached fence positions were not shifted when an edit ahead of them changed the document's length, so later repaints looked for the block in the wrong place and left it styled as prose.
- **Moving the caret in a large document no longer costs a full scan of it.** Finding the current line walked the document from the beginning on every caret move and twice per keystroke — measured at 5.4 ms per call on a 1 MB file and 21.5 ms at 4 MB, on the main thread, just to move the gutter's line marker. The line is now found from a cached anchor. The same pass also fixes the gutter's count on documents using carriage-return or paragraph-separator line endings, where the highlighted row could disagree with the row you were on.

- **Typewriter's dark half no longer hides the sidebar's selection.** On a Mac set to Dark, selecting a file in the sidebar looked like nothing had happened: the file's icon, the wash behind the selected row, the bar down its leading edge and the wordmark on the empty sidebar were all painted in a near-black that the dark sidebar swallowed whole. That colour is correct where it was chosen — it is the ink Typewriter writes the white page with, and the pair keeps that page white on both halves — but the sidebar is part of the window's own chrome, not the page, so the ink arrived on a surface it was never measured against. The sidebar now asks for the accent the same way the empty state already did: measured against the surface it will land on, and stepped down to the theme's own body colour when it could not be seen there. Every other theme keeps the accent it had.
- **⇧⌘N no longer triggers New Folder.** The shortcut was bound to File ▸ New Folder without being reserved anywhere, colliding with the multi-window shortcut space the keyboard contract sets aside for a future decision. New Folder stays in the File menu; it just has no keyboard shortcut for now.

- **Upgrading keeps the theme you were already reading on.** Graphite is the theme a new install now starts on, and the change was applied by treating "no theme saved" as "new install" — but that is also what an existing Pensieve looks like if you never opened the theme picker, because the app only records a theme at the moment you pick one. Everyone who had simply been reading on Default would have come back on Graphite after updating, with nothing having asked. Pensieve now looks at the rest of your settings before deciding: a machine that has clearly been running Pensieve keeps Default until you choose otherwise, a genuinely new one starts on Graphite, and any theme you have actually picked is untouched either way. The answer is worked out once, on the first launch after updating, and written down so it cannot change later.

- **Two recent documents with the same name are told apart in the list.** The Recent list on the empty state shows file names only, so a `README.md` from one project and a `README.md` from another were two identical "README" rows; the only thing that distinguished them was the full path in a hover tooltip, which nobody reaching the list by keyboard or with VoiceOver ever hears. A row whose name is shared with another row on the list now carries the folder it lives in — "README — pensieve", "README — website" — while rows with a name of their own stay exactly as short as they were.

- **A window is never closed out from under the work it is holding.** A background sweep tidies away empty "Pensieve" launcher windows a fifth of a second after they appear, and it decided what was empty from its own window bookkeeping — which cannot see what a window is actually showing. The window holding an unsaved draft recovered from a previous session was invisible to it (there is no file behind that draft, so the window never stopped looking like an empty launcher), and so was a window still resolving what it would show at launch. Whichever lost that race was closed, taking the work with it. The sweep now asks each window what it is holding, leaves anything with unsaved work or an unresolved launch alone, and still clears away launchers that really are empty.

- **The toolbar's active toggles carry the theme's colour on every window, and they keep it after you switch themes.** Picking Typewriter left Auto Reload Preview and Scroll Sync lit in system blue on a window with no document open, and near-white on a window with one — the theme's grey never arrived on either. The colour was written by the editor pane and by the preview, so a window showing neither (the launcher, an empty workspace, a new window) was never painted at all; and on a window that does show them, switching themes rebuilds the toolbar right after the paint and takes the colour back off, with nothing to put it on again until the next edit. The chips are now painted by the window itself — every window, on every theme switch, and again whenever macOS hands the toolbar back. `Default` and `Raw` looked correct throughout only because their chip colour IS the system accent.

- **A native window tab stays on the window's own light or dark, wherever it happens to sit.** With two tabs open over a split editor and preview, the tab sitting above the white page could turn light and cream while its neighbour above the editor stayed dark — and it came and went as you clicked around, so the same two tabs looked right one moment and mismatched the next. macOS builds the tab strip out of the same glass the toolbar is made of, and glass told nothing picks light or dark from whatever happens to be underneath it: above the page, that is white paper. Stating the window's scheme fixed the toolbar, but the tab strip is a separate piece of chrome that the statement never reached, and macOS rebuilds it from scratch every time you switch tabs — so anything set once was gone by the next click. Each window now puts its tab strip back on its own side, and does it again every time macOS hands it a new one.

- **What you type goes into the tab you are looking at.** After switching to another tab, an edit could land in the tab you had just left: its text was replaced with what you meant to put somewhere else, while the tab you were actually looking at sat unchanged. The menu keeps a note of which window to act on, and it only updated that note at the moment a window came to the front — but a tab created for a document is regularly brought to the front _before_ it knows which window is its own, so the note was never updated for it and kept pointing at the previous tab. The note is now also brought up to date the moment a tab learns its own window, so it always names the tab in front.

- **Recovered work comes back under its own name.** Unsaved work rescued from a previous session always reappeared as "Recovered Untitled.md", whatever it had been called — the name was recorded when the work was stashed and then thrown away when it was read back. The name is now kept alongside it. Work stashed before this change still comes back under the generic name; there is nothing to recover it from.

- **Opening a Word or PDF file no longer takes over the document you have open.** Every other way of opening a file gives it its own tab when the current window is busy, but importing did not: converting a Word or PDF document replaced whatever that window was showing with the converted draft, leaving the original file's name on a tab that no longer held it. The file on disk was never harmed, but the document you had open vanished from the window. An import now opens in its own tab whenever the window is already showing something.

- **Closing a file from the Open Files list can no longer skip its "save first?" prompt.** The close asks the window that owns the file whether it has unsaved work; when it could not tell which window that was, it asked the window you clicked in instead — which, not holding the file, truthfully answered that there was nothing to save, and the close went ahead unprompted. When no owning window can be identified the close is now refused outright, so nothing is closed unasked.

- **The toolbar's Mode picker answers a click again.** It was drawn as a single greyed-out "Mode" chip that opened nothing while the diamond next to it still worked. A segmented picker cannot live inside a segmented control: declaring it inside the family's `ControlGroup` made macOS fold the whole picker into one disabled segment carrying its title. The picker is now declared directly in its toolbar group and comes back as one live segment per mode.
- **The toolbar's format buttons edit the document again.** Bold, Italic, Strike, Quote, Code, Link and the two list actions shared a control group with the Rich Markdown toggle, which put the whole control into on/off tracking — a click lit the segment like a sticky state instead of running a one-shot action. The format actions now sit in a group of their own and stay momentary, matching the floating selection bar and the Format menu.
- **The whole toolbar fits an ordinary window again.** The Mode picker was drawn as four titled segments behind a 300 pt width floor — 300 pt of a 1096 pt toolbar for one control — and macOS answered by pushing the three trailing families (Mode, Reload/Auto Reload/Scroll Sync, Dictation/AI Autocomplete/Rewrite) behind the "»" chevron at a 1450 pt window. Mode now shows icon segments, each naming itself on hover. The complete declared toolbar measures 944 pt on macOS 26 and 905 pt on macOS 27; the regression test hosts it under an ambient `.mini` control size so it fails unless Pensieve explicitly restores the intended `.regular` geometry.
- **The "»" overflow menu lists every control it hides, exactly once.** Its entries come only from what each toolbar family can describe about itself, and a family bridged into a segmented control describes nothing — so Auto Reload Preview, Scroll Sync, Dictation and AI Autocomplete simply ceased to exist on a narrow window, while Reload Preview and Rewrite with AI appeared twice each, once as a button and once as a chevroned parent of themselves. Every family now carries a named menu of its own controls, with live check marks for the toggles and the same actions the chips run.
- A theme carried over from an older build is migrated once instead of on every launch: the retired name (`glass`, `pergament`, `klinika`, `maszynopis`, …) was mapped to its surviving skin in memory only, so the dead value stayed in preferences until you picked a theme by hand. The migrated name is now written back where it is resolved.
- `==highlight==` stays readable in the source panel on themes whose mark wash sits on top of the body text colour (Typewriter): the marked span falls back to the theme's own pane colour and reads as an inverted stamp instead of vanishing.
- Find-bar match highlights survive a live theme switch (and a font-size change, and toggling rich markdown) instead of vanishing while the bar still counts "1 of N".
- Typing with a bundled-font theme active no longer rebuilds and re-ships the theme's inlined `@font-face` payload (0.2–0.8 MB) to the preview on every debounced keystroke.
- An escaped `\[~]` stays prose in the preview instead of being promoted to an in-progress task — the same escape GFM already honours for `\[x]` / `\[ ]`.
- Preview-only windows keep the active theme's titlebar and appearance after a toolbar re-bridge or a tab-group reshuffle: chrome is re-asserted on every hosting pass and on every re-parent, instead of riding a rendered document the preview's own update dedupe may never send.
- Switching theme live no longer re-seeds the caret at heading size: on a document that opens with a `#` heading, the pane took its new base face from the font of the first character — which the highlighter has already grown to h1 size — so the next character typed (and the autocomplete ghost) came out 26 pt on a 14 pt document. The base face now follows the editor's own font size.
- **Split window on a single-mode theme:** on a Mac set to Dark, a light theme (Parchment, Porcelain, Typewriter) dressed the editor and preview but left the sidebar, the traffic lights and the mode picker dark — most visibly on the document a relaunch restores, which is the first thing you see. The editor and preview paint every pixel from the theme's own palette, but the sidebar is a system material and the window widgets are the system's, so both follow the window's appearance — and that appearance is owned by the SwiftUI scene, which discards anything written to it from outside. The theme's light/dark is now declared where the scene already reads it, so it holds on every window: restored, freshly opened, and every new tab, and it follows a live theme switch on all of them at once.
- **Typewriter follows the Mac while it is running, not only at launch.** Changing your Mac's light/dark setting with a window open moved the titlebar, the sidebar, the line numbers, the status bar and the window itself to the other half, and left the source panel painted in the previous one — a black pane inside an otherwise fully light window. Re-colouring the source panel is expensive, so it is deliberately skipped when the theme has not changed; the check asked "is it still Typewriter?", and on a flip it always is. It now asks which of the two palettes is actually on screen, so the panel turns over with everything else, and a single-mode theme still skips the work entirely. The page stays white in both halves, as before.
- **Half-lit toolbar on Typewriter:** on a Mac set to Dark, Typewriter's dark half dressed the titlebar, the sidebar and the editor dark but left the trailing toolbar families — the mode picker, the theme control, reload, the preview toggles and the assistants — light, chips included, on every window with a document open. Two things had to be said out loud to fix it. Typewriter picks its half by reading the system setting, so it told the window "no preference" and let the window read that setting a second time on its own; the theme now states the half it chose. And a toolbar on macOS 26 is glass: told nothing, each pill picks light or dark from whatever is composited beneath it — and beneath the trailing half of this toolbar sits the preview sheet, which Typewriter keeps white in _both_ halves. The toolbar is now told the same half as the window, so the pills stop reading the paper and follow the theme. The page is unaffected: it is white in both halves, as before.
- **A file closed out of Open Files stays closed.** Closing a row with its "×" removed the window and the row, but nothing told the working set the app restores from — so the file came back on the next launch, and on every launch after that, since nothing ever pruned that list. Closing a file now retires it from the restored working set as well: both the list and the saved file reference a launch reads. Quitting with files still open is unchanged and brings them all back, and cancelling at a Save/Don't Save prompt now forgets nothing.
- **Launching with nothing open opens nothing.** Quitting with an empty session and starting Pensieve again brought back a document — reliably the same one, a file that had not been touched in weeks and was in no saved list of open files. Restoring a workspace ended in "and if nothing was selected, select the first document", and on a launch nothing is ever selected. "First" is not "most recent": the scan sorts folders before files and each group alphabetically, then walks depth-first, so it was the first Markdown file inside the alphabetically-first folder — an arbitrary file, picked by the app, that nothing in the previous session had opened. A launch now opens exactly what was left open: the files in Open Files, and otherwise the launcher. Opening a workspace still shows its tree; picking something to read from it is yours.
- **Losing the document you were reading empties the editor, instead of putting a different file in it.** Deleting the open document, or hiding the folder it lives in, replaced it with whatever file the scanner reached first — a document you had not asked to open, in the pane you were just working in. The same fallback also meant that once a workspace was open, any file appearing or changing anywhere in it could open a document in a session where you had nothing open at all. A refresh now only ever keeps you where you were: the document you are reading stays and reloads, renaming or moving it keeps you in it under its new name, and creating or duplicating a file still opens the new one — but when there is nothing to keep you in, you get the empty state.
- **Start-up hang:** opening a large document (a recovered draft of ~1 MB or more) under a theme with a fixed light/dark appearance — Parchment, Porcelain, Graphite, Ink, Typewriter — pinned the main thread at 100% CPU and left the document window blank at 0×0. The window's appearance is owned by the SwiftUI scene, which puts its own value back after anyone else writes it, so the per-pass chrome check never agreed with the window, re-wrote the appearance on every pass, and each write drove another full editor update — an unbounded loop whose every cycle paid the cost of the whole document. The theme's appearance is now re-asserted from what the app last applied to that window and whenever the titlebar backing was clobbered, so a settled window writes nothing while a toolbar re-bridge or tab-group reshuffle is still healed.
- Released app binaries no longer carry absolute `LC_RPATH` entries. The linker baked the builder's `Vendor/qube-ffi/<profile>` checkout path (plus the Xcode toolchain path) into every shipped binary, and dyld searched those _before_ `@executable_path/../Frameworks` — so on a machine where the builder's path happened to exist, the app loaded a qube-ffi dylib from outside its own bundle. The release pipeline now strips every absolute rpath before signing, refuses to sign or package a bundle where one survives, and verifies that each remaining `@rpath` dependency still resolves inside the bundle.
- **Renaming a file in the sidebar no longer drops its extension.** The inline-rename field prefilled with the full filename, extension included; retyping just the base name and committing silently dropped the `.md`/`.txt` suffix, which then fell out of the workspace scanner's markdown filter and made the file look deleted even though it was still on disk. The field now prefills without the extension for files (folders are unaffected), and a typed name that ends up with no extension — or with a fragment that isn't a real one, like the "5" in "ver 2.5" — has the source file's original extension reinstated.

## [0.4.3] - 2026-07-24

### Added

- Per-intent AI rewrite prompts: Improve, Shorten, Expand, and Fix Grammar each carry a dedicated instruction, compiled-in by default and overridable from plain text files in `~/Library/Application Support/Pensieve/prompts/`. A fifth rewrite action accepts a custom instruction telling Pensieve what to do with the selected text; an invariant guard prefix keeps every prompt treating the selection as content and returning only the replacement.
- Multi-select in workspace search results: ⌘-click extends the selection, and **Copy for Agent** packages the matched snippets with their file paths in `<search_result>` blocks — exactly what the index returned, ready to paste into an AI conversation as context.

### Changed

- The cold launch surface is scene-owned: a dedicated launcher `WindowGroup` presents the first window, the menu bar carries Pensieve's commands from the first build regardless of activation timing, and the cold frame no longer collapses trailing toolbar groups into the overflow chevron.
- Document session identity unified around `DocumentIdentity` (file / untitled / recovered); the window registry publishes ordering through one `openDocuments` source with `openTabDocumentIDs` kept as a derived file-only projection.
- The accessibility UI smoke harness keeps the display awake, enforces a single app instance across runs, and pins native toolbar runtime visibility; it also survives macOS's bash 3.2 (`set -u` empty-array expansion).

### Fixed

- **Workspace watcher scan pile-up** — the memory bug behind multi-hundred-gigabyte footprints after long sessions (observed: 154 GB physical-footprint peak on 0.4.2 after a night of agent-driven filesystem churn). The debounced watcher refresh ran its full-tree walk in a detached task that never inherited cancellation, so every event burst stacked another concurrent, uncancellable walk — each holding a complete workspace snapshot. Cancellation is now forwarded into the walk, watcher events during an in-flight walk coalesce into exactly one trailing rescan, and explicit refreshes cancel the superseded walk. Regression tests pin both contracts.
- Rust `target` build directories are excluded from workspace scanning alongside `.git`, `node_modules`, and `DerivedData`.
- Test suites can no longer write into the real document recovery store: `RecoveryStore` is an explicit `DocumentStore` dependency and tests route through unique temporary recovery roots.

## [0.4.2] - 2026-07-22

### Added

- Dictation panel with automatic, Polish, and English recognition; continuous Preview/Final transcript assembly; and selection-aware insertion into the active Markdown editor.
- AI Autocomplete with native OpenAI Responses and Anthropic Messages provider runtimes, dynamic model discovery with last-known-good model caching, persistent per-document completion sessions, and a contextual rewrite preview.
- Provider settings pane (endpoint, model, API key) with a single app-wide onboarding sheet presented once.
- Native **File → Open Recent** menu backed by `NSDocumentController`, with recording rules that keep ad-hoc and workspace documents routed correctly.
- Workspace exclusions that actually prune scanning, plus per-root removal from multi-root workspaces.
- Intent-driven agent dispatch: one canonical dispatch sheet behind a single confirmation gateway, runtime workflow-capability probing that exposes real research-swarm truth, and a remembered last dispatch root.
- Release pipeline: DMG artifacts are named `Pensieve-<x.y.z>+<commit-slug>.dmg` for build traceability (a stable-named `Pensieve.dmg` copy keeps the `releases/latest` download link alive), and notarized DMGs publish to the internal team shelf with `SHA256SUMS.txt`.
- CI runs the complete release gate, with Semgrep findings bounded by a reviewed, repository-owned policy (`.semgrep-policy.json`) instead of inline suppressions.

### Changed

- AI Autocomplete is discoverable from the editor toolbar and now cancels stale or IME-composition requests without leaking provider internals into user-facing errors.
- Inline autocomplete now receives explicit text before and after the cursor and continues the authored document instead of treating questions in it as chat prompts.
- Hot workspace scans moved off the main thread with cancellable scan sessions; tree freshness and search-index freshness are tracked separately, so the sidebar stops flashing "Importing Workspace" on cached reopens.
- File watching rebuilt on FSEvents with canonical paths — deep filesystem changes (nested folders, renames) now reach the workspace tree.
- Move-to-Trash is immediate and nonblocking: workspace state mutates only after the recycle succeeds, and a failed or cancelled trash preserves tree, selection, session, windows, and search index exactly.
- Opening external files standardizes the URL once on the fast path; selected files open in the current window as native tabs.
- Editor toolbelt uses native control families and a native themes menu.
- Release DMG offers a drag-install layout with an `/Applications` shortcut; release artifacts embed the optimized (release-profile) FFI runtime; the macOS deployment target contract is aligned and SwiftUI deployment warnings are gone.
- Landing page copy rewritten as plain product truth with a real app screenshot.

### Fixed

- **Release blocker:** saving the provider API key failed on every signed build with `errSecMissingEntitlement (-34018)`. The biometry-gated `SecAccessControl` routed the item to the macOS data-protection keychain, which requires provisioning-profile-backed entitlements that Developer ID signing does not carry — and it excluded Macs without Touch ID outright. The key now stores as a plain login-keychain item whose silent access is still bound to the app's code signature; a Security-framework round-trip test guards the contract.
- ARC over-release in the FSEvents callback: the paths array is now obtained via `Unmanaged.fromOpaque(...).takeUnretainedValue()` instead of `unsafeBitCast`, preserving the callback ownership contract.
- Redundant per-entry `resolvingSymlinksInPath()` disk walks removed from workspace traversal; symlink identity is checked once before classification, cutting synchronous I/O in large workspaces.
- OOXML parser integer readers offset from `Data.startIndex`, so non-zero-index `Data` slices can no longer crash or misread imported documents.
- Signed Developer ID builds carry the microphone entitlement; Dictation drains the engine's final result without duplication, recovers from stale stop errors while keeping a live capture fail-closed, and engine-error cleanup hops to the main actor before touching observable state.
- Undo actions targeting a window's text view are cleared on window detach, ending crashes from dangling undo targets.
- Workspace and DOCX persistence hardened; AI sessions persist only opaque state; model discovery reuses the saved API key; provider endpoints are normalized to the Responses/Messages doctrine.
- Test suites no longer strand `UserDefaults` suite plists in `~/Library/Preferences` — every suite goes through an ephemeral-defaults helper that removes the domain, its backing plist, and cfprefsd's lazy write-back.
- Reviewed ATS policy keeps user-selected endpoints on Apple's system trust store without inline scanner suppressions.
- Main-thread livelock on toolbar history state: `ToolbarResponderHistoryState` subscribed to `.NSUndoManagerCheckpoint`, and reading `canUndo`/`canRedo` in the refresh handler itself posts a checkpoint notification — a self-feeding refresh cascade at run-loop speed (observed at 147% CPU and multi-GB memory growth, no crash report). The checkpoint subscription is removed (real transitions arrive via `DidUndoChange`/`DidRedoChange` and text/window notifications), availability writes are equality-guarded, and a regression test forbids re-subscribing the checkpoint.
- Closing the final document or empty workspace window with ⌘W now leaves exactly one live launcher; invisible SwiftUI placeholder scenes no longer suppress cold-start recovery or let launcher reaping leave the app windowless. ⌘Q still terminates without resurrecting a window.

## [0.4.1] - 2026-07-16

### Fixed

- Selected workspace files open in the current window; external files open as native tabs instead of hijacking recovery drafts.
- Find-bar highlights are batched, ending the beachball on large documents.
- Production 0.4.0 landing page recovered; DMG checksum refreshed after the asset rebuild.

## [0.4.0] - 2026-07-15

### Added

- Word/PDF transfer bridge: import `.docx` and `.pdf` as Markdown drafts, export documents as `.docx`.
- Instant launch and workspace restore.

### Changed

- Preview code blocks drop hard frames for a subtle shadow.
- Signed-app UI smoke testing stabilized.

## [0.3.0] - 2026-07-05

### Added

- Release identity surface: app version, build number, 8-character commit slug, build date, and component version map are embedded into packaged builds and visible from the app.
- IndexDatabase v2 schema: seven-table model (`workspaces`, `documents`, `document_revisions`, `document_chunks`, `scan_sessions`, `workspace_stats`, plus the FTS5 search index) extending the single-table index. Active writers populate `workspaces` + `documents` on every workspace scan; `document_revisions` and `document_chunks` are forward-looking scaffolding for version history and vector chunking.
- FTS5 search index now syncs from the `documents` table via triggers (collapsing the previous double-write) while preserving the existing search behavior, ranking, and ad-hoc (out-of-workspace) document search.
- Per-scan operational telemetry: a `scan_sessions` append-only log plus a `workspace_stats` aggregate (file/folder counts, last scan/index timestamps, index health) — the data source for an upcoming workspace dashboard.
- App Store lane: sandbox entitlements, MAS packaging target, sandbox dispatch gating, microphone usage metadata, and bookmark coverage for security-scoped workspace access.
- Real AI autocomplete path: the native completion bridge now exposes `complete()`, and the editor constructs autocomplete with a production completion engine instead of a mock-only path.
- Current-document agent dispatch, format-selection menu routing, scroll-sync toggle, and compact Appearance/Edit toolbar menus.

### Changed

- Preview chrome now uses runtime titlebar overlap from the window instead of a hardcoded glass strip height.
- Workspace open activity is honest about cached reopen versus first import, reducing false "Importing Workspace" takeovers.
- Move-to-Trash handling closes affected open documents before recycling so the UI does not keep phantom files alive.
- Release gates now surface failing Swift test names and run Swift gate coverage through the local pre-push lane.

### Fixed

- Autocomplete no longer silently succeeds with an empty-string stub.
- Scroll sync is rebuilt as off-by-default with a re-entrancy guard.
- WebContent recovery, workspace activity teardown, ghost-text acceptance, and toolbar placement received regression guards.

## [0.1.0] - 2026-05-24

### Added

- **MVP 0.1 Release:** Minimum Viable Demonstrator.
- Native macOS `NSTextView` implementation with TextKit 2.
- Markdown parsing utilizing `swift-markdown`.
- Split view support (`SOURCE`, `SPLIT`, `PREVIEW` modes).
- Syntax highlighting for code blocks (`json`, `swift`, `python`, `rust`).
- Live HTML rendering via `WKWebView` using legacy CSS (`markdown.css`, `gfm.css`).
- FSEvents-based file watching.
- SQLite indexing framework setup via `GRDB.swift`.
- Vibecrafted documentation (README, CONTRIBUTING, CHANGELOG, CODE_OF_CONDUCT).
- Business Source License (BSL) transition.
