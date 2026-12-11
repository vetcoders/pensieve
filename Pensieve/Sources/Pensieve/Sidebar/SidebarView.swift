import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SidebarView: View {
  @Environment(AppState.self) private var appState
  @EnvironmentObject private var controller: AppController
  @EnvironmentObject private var themeManager: ThemeManager
  // Live open-tab group (the actual tabs), published by the window registry so
  // "Open Files" mirrors the tab chain instead of a per-window working set.
  @ObservedObject private var windowRegistry = DocumentWindowRegistry.shared
  @State private var expandedNodeIDs: Set<WorkspaceNode.ID> = []
  @State private var knownRootNodeIDs: Set<WorkspaceNode.ID> = []
  /// Flattened workspace rows, computed off the main actor. `body` renders this
  /// published snapshot instead of re-walking the live tree on every
  /// invalidation (hover, selection, workspace tick).
  @State private var treeSnapshot = WorkspaceTreeSnapshotStore()
  @State private var hoveredDocumentID: DocumentRef.ID?
  @State private var hoveredFolderID: WorkspaceNode.ID?
  @State private var dropTargetFolderID: WorkspaceNode.ID?
  @State private var renamingURL: URL?
  @State private var renameText: String = ""
  @State private var renameFocusToken: Int = 0
  @State private var selectedSearchResultIDs: Set<URL> = []
  @AppStorage("pensieve.sidebar.tab") private var sidebarTab: SidebarTab = .openFiles

  /// Sidebar segments: open working set vs the workspace folder tree.
  /// Persisted across launches via @AppStorage.
  private enum SidebarTab: String, CaseIterable, Identifiable {
    case openFiles
    case workspace
    var id: String { rawValue }
    var label: String {
      switch self {
      case .openFiles: return "Open Files"
      case .workspace: return "Workspace"
      }
    }
  }

  /// Empty-state placeholders and open-flow activity are mutually exclusive: while ANY
  /// workspace activity is in flight the tree area shows progress, never an emptiness
  /// claim the walk has not verified yet (the "Importing Workspace" + "Empty workspace"
  /// contradiction from the operator's screenshots).
  static func showsEmptyPlaceholder(isEmpty: Bool, activity: WorkspaceActivity?) -> Bool {
    isEmpty && activity == nil
  }

  var body: some View {
    VStack(spacing: 0) {
      header

      Group {
        if !appState.hasWorkspaceContent, windowRegistry.openDocuments.isEmpty {
          if Self.showsEmptyPlaceholder(isEmpty: true, activity: appState.workspaceActivity) {
            emptyState
          } else {
            openingPlaceholder
          }
        } else if appState.isSearchingWorkspace {
          searchResults
        } else {
          explorer
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

      sidebarFooter
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .onAppear {
      reconcileWorkspaceRootExpansion()
      scheduleTreeSnapshot()
    }
    .onChange(of: rootNodeIDs) { _, _ in
      reconcileWorkspaceRootExpansion()
    }
    .onChange(of: appState.sortedWorkspaceTreeRevision) { _, _ in
      scheduleTreeSnapshot()
    }
    .onChange(of: expandedNodeIDs) { _, _ in
      scheduleTreeSnapshot()
    }
    .onChange(of: appState.showAllFilesInSidebar) { _, _ in
      scheduleTreeSnapshot()
    }
    .onChange(of: appState.pendingSidebarRenameURL) { _, url in
      guard let url else { return }
      beginRename(url: url, currentName: WorkspaceScanner.renamePrefill(for: url))
      appState.pendingSidebarRenameURL = nil
    }
    .onChange(of: appState.workspaceSearchQuery) { _, newQuery in
      if newQuery.isEmpty || !appState.isSearchingWorkspace {
        selectedSearchResultIDs.removeAll()
      }
    }
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        Text(sidebarTitle)
          .font(.system(size: 10, weight: .semibold))
          .textCase(.uppercase)
          .tracking(1)
          .foregroundStyle(themeMuted)
          .lineLimit(1)
          .accessibilityIdentifier("pensieve.sidebar.title")

        Spacer(minLength: 8)

        Button("New File", systemImage: "square.and.pencil") {
          createRootDocument()
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help("New File")
        .foregroundStyle(Color(Self.chromeAccentColor(for: themeManager.skin.tokens)))
        .accessibilityIdentifier("pensieve.sidebar.newFile")

        Button("New Folder", systemImage: "folder.badge.plus") {
          createRootFolder()
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help("New Folder")
        .disabled(rootCreationURL == nil)
        .foregroundStyle(
          rootCreationURL == nil
            ? Color.secondary
            : Color(Self.chromeAccentColor(for: themeManager.skin.tokens))
        )
        .accessibilityIdentifier("pensieve.sidebar.newFolder")
      }

      NativeSearchField(
        text: searchText,
        placeholder: "Search",
        accessibilityIdentifier: "pensieve.sidebar.search"
      )
      .frame(height: 24)
      .disabled(appState.allDocuments.isEmpty)

      if !appState.excludedWorkspacePaths.isEmpty {
        Text("\(appState.excludedWorkspacePaths.count) excluded")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }

      if let activity = appState.workspaceActivity {
        WorkspaceActivityMiniView(activity: activity)
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
  }

  /// Deliberately WITHOUT `EmptyStateRecents`. The empty launcher shows the
  /// sidebar and the detail pane at the same time, and each was drawing its own
  /// Recent list — the same history, twice, a column apart. The detail pane owns
  /// that list now; the sidebar keeps the wordmark and the shortcuts.
  private var emptyState: some View {
    VStack(alignment: .leading, spacing: 16) {
      Spacer()
      EmptyStateWordmark(size: 22)
      EmptyStateShortcuts(
        newFileAccessibilityIdentifier: "pensieve.sidebar.emptyState.newFile")
      Spacer()
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 14)
    .accessibilityIdentifier("pensieve.sidebar.emptyState")
  }

  private var explorer: some View {
    VStack(spacing: 0) {
      sidebarTabPicker

      HStack {
        if sidebarTab == .openFiles, !windowRegistry.openDocuments.isEmpty,
          renamingURL == nil
        {
          Button("Close All Open Files", systemImage: "xmark.circle") {
            controller.clearOpenFiles()
          }
          .labelStyle(.iconOnly)
          .buttonStyle(.borderless)
          .help("Close All Open Files")
          .accessibilityIdentifier("pensieve.sidebar.clearOpenFiles")
        }

        Spacer()
        sortMenu
      }
      .padding(.horizontal, 10)
      .padding(.bottom, 4)

      switch sidebarTab {
      case .openFiles:
        openFilesList
      case .workspace:
        workspaceList
      }
    }
  }

  /// Open Files / Workspace switch. The system segmented control, not a
  /// hand-built strip: on macOS 26 it draws its own glass-aware track and
  /// selection over the sidebar material, where a custom opaque fill would sit
  /// on top of the glass instead of in it. Bound straight to the persisted
  /// `sidebarTab`, so the stored choice and the control cannot disagree.
  private var sidebarTabPicker: some View {
    Picker("Sidebar", selection: $sidebarTab) {
      ForEach(SidebarTab.allCases) { tab in
        Text(tab.label).tag(tab)
      }
    }
    .pickerStyle(.segmented)
    .labelsHidden()
    .controlSize(.small)
    .tint(Color(Self.chromeAccentColor(for: themeManager.skin.tokens)))
    .accessibilityIdentifier("pensieve.sidebar.tabStrip")
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
  }

  /// Theme and flavor stay reachable when the editor status bar is hidden
  /// (Welcome, cold launch, empty workspace). No opaque fill: the split view's
  /// Liquid Glass capsule is the sidebar material.
  private var sidebarFooter: some View {
    VStack(spacing: 0) {
      Rectangle()
        .fill(themeBorder.opacity(0.45))
        .frame(height: 0.5)

      Menu {
        Picker("Theme", selection: $themeManager.skin) {
          ForEach(PensieveTheme.allCases) { skin in
            Label(skin.displayName, systemImage: skin.systemImage).tag(skin)
          }
        }
        .pickerStyle(.menu)

        Picker("Flavor", selection: $themeManager.current) {
          ForEach(ThemeManager.Theme.allCases) { flavor in
            Text(flavor.displayName).tag(flavor)
          }
        }
        .pickerStyle(.menu)
      } label: {
        HStack(spacing: 6) {
          Circle()
            .fill(Color(Self.chromeAccentColor(for: themeManager.skin.tokens)))
            .frame(width: 6, height: 6)
          Image(systemName: themeManager.skin.systemImage)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(themeText)
          Text(themeManager.skin.displayName)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(themeText)
          Spacer(minLength: 4)
          Text(themeManager.current.displayName)
            .font(.system(size: 10))
            .foregroundStyle(themeMuted)
          Image(systemName: "chevron.up.chevron.down")
            .font(.system(size: 10))
            .foregroundStyle(themeMuted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .padding(.horizontal, 10)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
      .contentShape(Rectangle())
      .help("Reading theme")
      .accessibilityLabel("Reading theme")
      .accessibilityValue("\(themeManager.skin.displayName) / \(themeManager.current.displayName)")
      .accessibilityIdentifier("pensieve.sidebar.themePicker")
    }
    .frame(height: 28)
    .frame(maxWidth: .infinity)
  }

  private var openFilesList: some View {
    Group {
      if windowRegistry.openDocuments.isEmpty {
        sidebarEmptyTab(
          icon: "doc.text",
          message: "No open files",
          hint: "⌘O opens a file · ⌘N new file")
      } else {
        List {
          ForEach(windowRegistry.openDocuments) { descriptor in
            let row = Button {
              if let url = descriptor.fileURL {
                appState.sidebarFocusedURL = url
              }
              windowRegistry.activate(descriptor.identity)
            } label: {
              openDocumentRow(descriptor)
            }
            .buttonStyle(.plain)
            .onHover {
              if let url = descriptor.fileURL {
                updateHoveredDocument(url, isHovered: $0)
                if $0 { appState.sidebarFocusedURL = url }
              }
            }
            .contextMenu {
              if let url = descriptor.fileURL {
                documentContextMenu(
                  for: appState.document(id: url) ?? DocumentRef(id: url, isAdHoc: true))
              } else {
                Button("Close from Open Files") {
                  controller.closeOpenDocument(identity: descriptor.identity)
                }
              }
            }

            // Untitled rows have no URL to hand off — do not advertise a drag
            // that can never be dropped anywhere (P3-03).
            if let url = descriptor.fileURL {
              row.onDrag { NSItemProvider(object: url as NSURL) }
            } else {
              row
            }
          }
        }
        .listStyle(.sidebar)
        .accessibilityIdentifier("pensieve.sidebar.list.openFiles")
      }
    }
  }

  private var workspaceList: some View {
    Group {
      if appState.workspaceTree.isEmpty {
        if !Self.showsEmptyPlaceholder(isEmpty: true, activity: appState.workspaceActivity) {
          openingPlaceholder
        } else if appState.workspaceRoots.isEmpty {
          sidebarEmptyTab(
            icon: "folder",
            message: "No workspace folder",
            hint: "⌘⇧O opens a folder")
        } else {
          emptyWorkspaceRoot
        }
      } else {
        SidebarWorkspaceList(rows: treeSnapshot.rows) { row in
          workspaceRowView(row)
        }
      }
    }
  }

  private func sidebarEmptyTab(icon: String, message: String, hint: String) -> some View {
    VStack(spacing: 8) {
      Spacer()
      Image(systemName: icon)
        .font(.system(size: 28))
        .foregroundStyle(.secondary)
      Text(message)
        .font(.subheadline)
        .foregroundStyle(.secondary)
      Text(hint)
        .font(.caption2)
        .foregroundStyle(.secondary)
      Spacer()
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  /// Shown in place of any empty-state copy while an open-flow activity is in flight —
  /// the tree is not "empty", it is being restored/verified.
  private var openingPlaceholder: some View {
    VStack(spacing: 10) {
      Spacer()
      Image(systemName: "folder")
        .font(.system(size: 28))
        .foregroundStyle(.secondary)
      Text(appState.workspaceActivity?.title ?? "Opening Workspace")
        .font(.subheadline)
        .foregroundStyle(.secondary)
      Spacer()
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .accessibilityIdentifier("pensieve.sidebar.openingPlaceholder")
  }

  private var emptyWorkspaceRoot: some View {
    VStack(spacing: 12) {
      Spacer()
      Image(systemName: "folder")
        .font(.system(size: 28))
        .foregroundStyle(.secondary)
      Text("Empty workspace")
        .font(.subheadline)
        .foregroundStyle(.secondary)
      HStack(spacing: 8) {
        Button("New File") {
          createRootDocument()
        }
        Button("New Folder") {
          createRootFolder()
        }
      }
      Spacer()
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var sortMenu: some View {
    Menu {
      Picker(
        "Sort",
        selection: Binding(
          get: { appState.sidebarSortOrder },
          set: { appState.sidebarSortOrder = $0 }
        )
      ) {
        ForEach(SidebarSortOrder.allCases) { order in
          Text(order.label).tag(order)
        }
      }
    } label: {
      Image(systemName: "arrow.up.arrow.down")
        .frame(width: 22, height: 20)
    }
    .menuStyle(.borderlessButton)
    .help("Sort")
    .accessibilityIdentifier("pensieve.sidebar.sort")
  }

  private var searchResults: some View {
    List {
      let workspaceResults = appState.workspaceSearchResults.filter { !$0.isAdHoc }
      let openFileResults = appState.workspaceSearchResults.filter(\.isAdHoc)

      if appState.workspaceSearchResults.isEmpty {
        Text("No results")
          .foregroundStyle(.secondary)
      }

      if !workspaceResults.isEmpty {
        Section("Workspace Results") {
          ForEach(workspaceResults) { result in
            searchResultRowView(result)
          }
        }
      }

      if !openFileResults.isEmpty {
        Section("Open Files") {
          ForEach(openFileResults) { result in
            searchResultRowView(result)
          }
        }
      }
    }
    .listStyle(.sidebar)
    .accessibilityIdentifier("pensieve.sidebar.list.searchResults")
    .onCopyCommand {
      let selectedResults = SearchResultSelectionState.filterSelected(
        from: appState.workspaceSearchResults,
        selectedIDs: selectedSearchResultIDs
      )
      guard !selectedResults.isEmpty else { return [] }
      let formatted = SearchResultAgentCopyFormatter.format(selectedResults)
      return [NSItemProvider(object: formatted as NSString)]
    }
  }

  @ViewBuilder
  private func searchResultRowView(_ result: WorkspaceSearchResult) -> some View {
    let isHovered = hoveredDocumentID == result.document.id
    let isSelected = Self.searchResultIsSelected(
      result.document.id, selectedIDs: selectedSearchResultIDs,
      activeDocumentID: appState.selectedDocumentID)

    Button {
      let isCommandPressed = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
      if isCommandPressed {
        selectedSearchResultIDs = SearchResultSelectionState.toggleSelection(
          id: result.document.id,
          in: selectedSearchResultIDs
        )
      } else {
        selectedSearchResultIDs = [result.document.id]
        appState.sidebarFocusedURL = result.document.url.standardizedFileURL
        controller.selectSearchResult(result)
      }
    } label: {
      searchResultRow(
        result,
        isSelected: isSelected,
        isHovered: isHovered
      )
    }
    .buttonStyle(.plain)
    .onHover { isHovered in
      updateHoveredDocument(result.document.id, isHovered: isHovered)
      if isHovered {
        appState.sidebarFocusedURL = result.document.url.standardizedFileURL
      }
    }
    .contextMenu {
      Button("Copy for Agent") {
        copySearchResultForAgent(result)
      }
      .accessibilityLabel("Copy for Agent")

      Divider()

      documentContextMenu(for: result.document)
    }
  }

  private func copySearchResultForAgent(_ clickedResult: WorkspaceSearchResult) {
    let targetIDs: Set<URL> =
      selectedSearchResultIDs.contains(clickedResult.document.id)
      ? selectedSearchResultIDs
      : [clickedResult.document.id]

    let selectedResults = SearchResultSelectionState.filterSelected(
      from: appState.workspaceSearchResults,
      selectedIDs: targetIDs
    )

    let formatted = SearchResultAgentCopyFormatter.format(
      selectedResults.isEmpty ? [clickedResult] : selectedResults
    )

    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(formatted, forType: .string)
  }

  private func openDocumentRow(_ descriptor: OpenDocumentDescriptor) -> some View {
    let selected = appState.windowModel.documentIdentity == descriptor.identity
    let hovered = descriptor.fileURL.map { hoveredDocumentID == $0 } ?? false
    return HStack {
      Image(systemName: "doc.text")
        .foregroundStyle(selected ? themeAccent : themeMuted)
      // File-backed rows expose a context-menu Rename that sets `renamingURL`;
      // route the title through `renameableTitle` so that selection actually
      // surfaces the inline field. File-less descriptors (untitled drafts) fall
      // back to plain text inside the helper.
      renameableTitle(for: descriptor.fileURL, title: descriptor.displayTitle)
        .font(rowTitleFont)
      Spacer(minLength: 4)
      if descriptor.isDirty {
        Circle()
          .fill(themeWarning)
          .frame(width: 5, height: 5)
          .accessibilityLabel("Edited")
      }
      // Hover close: the ⌘W / context-menu close is undiscoverable, so surface
      // a standard sidebar × on hover. It routes through the SAME decision path
      // as "Close from Open Files" — a dirty document still asks Save / Don't
      // Save / Cancel via its owning window. Kept in layout at zero opacity when
      // not hovered so the row width does not jump; hit-testing is disabled then
      // so it cannot be clicked while invisible.
      Button {
        controller.closeOpenDocument(identity: descriptor.identity)
      } label: {
        Image(systemName: "xmark")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(.secondary)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .opacity(hovered ? 1 : 0)
      .allowsHitTesting(hovered)
      .help("Close from Open Files")
      .accessibilityLabel("Close")
      .accessibilityIdentifier("pensieve.sidebar.openFiles.close")
    }
    .padding(.horizontal, 6)
    .help(descriptor.fileURL?.path ?? descriptor.displayTitle)
    .frame(
      maxWidth: .infinity, minHeight: Self.rowHeight, maxHeight: Self.rowHeight,
      alignment: .leading
    )
    .contentShape(Rectangle())
    .background(selectionBackground(selected || hovered))
  }

  /// Feeds the current tree + expansion + visibility inputs into the snapshot
  /// store. The flatten runs off the main actor and coalesces latest-wins, so
  /// this stays cheap no matter how often workspace ticks invalidate `body`.
  private func scheduleTreeSnapshot() {
    treeSnapshot.publish(
      tree: appState.sortedWorkspaceTree,
      expandedNodeIDs: expandedNodeIDs,
      includeForeignFiles: appState.showAllFilesInSidebar
    )
  }

  @ViewBuilder
  private func workspaceRowView(_ row: FlattenedWorkspaceRow) -> some View {
    let node = row.node
    if node.kind == .document {
      Button {
        if let url = node.url {
          appState.sidebarFocusedURL = url.standardizedFileURL
        }
        controller.selectWorkspaceNode(node)
      } label: {
        nodeRow(
          node,
          depth: row.depth,
          isSelected: node.documentID.map(isSelectedOrHovered) ?? false
        )
      }
      .buttonStyle(.plain)
      .onHover { isHovered in
        guard let documentID = node.documentID else { return }
        updateHoveredDocument(documentID, isHovered: isHovered)
        if isHovered, let url = node.url {
          appState.sidebarFocusedURL = url.standardizedFileURL
        }
      }
      .contextMenu {
        nodeContextMenu(for: node)
      }
      .onDrag {
        if let url = node.url {
          return NSItemProvider(object: url as NSURL)
        }
        return NSItemProvider()
      }
    } else if node.kind == .foreignFile {
      foreignFileRow(node, depth: row.depth)
        .contextMenu {
          nodeContextMenu(for: node)
        }
    } else {
      Button {
        if let url = node.url {
          appState.sidebarFocusedURL = url.standardizedFileURL
        }
        toggleExpanded(node.id)
      } label: {
        folderRow(
          node,
          depth: row.depth,
          isExpanded: row.isExpanded,
          isHighlighted: hoveredFolderID == node.id || dropTargetFolderID == node.id
        )
      }
      .buttonStyle(.plain)
      .onHover { isHovered in
        hoveredFolderID = Self.updatedHover(
          hoveredFolderID, eventID: node.id, isHovered: isHovered)
        if isHovered, let url = node.url {
          appState.sidebarFocusedURL = url.standardizedFileURL
        }
      }
      .contextMenu {
        nodeContextMenu(for: node)
      }
      .onDrop(of: [.fileURL], isTargeted: dropTargetBinding(for: node.id)) { providers in
        handleDrop(providers, into: node.url)
      }
    }
  }

  private func folderRow(
    _ node: WorkspaceNode,
    depth: Int,
    isExpanded: Bool,
    isHighlighted: Bool
  ) -> some View {
    HStack(spacing: 5) {
      indentGuides(depth: depth)

      Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
        .font(.caption2.weight(.semibold))
        .foregroundStyle(themeMuted)
        .frame(width: Self.disclosureWidth)

      Image(systemName: "folder")
        .foregroundStyle(themeMuted)

      renameableTitle(for: node.url, title: node.name, isFolder: true)
        .font(rowTitleFont)
    }
    .padding(.horizontal, 6)
    .help(node.url?.path ?? node.name)
    .frame(
      maxWidth: .infinity, minHeight: Self.rowHeight, maxHeight: Self.rowHeight,
      alignment: .leading
    )
    .contentShape(Rectangle())
    .background(selectionBackground(isHighlighted))
  }

  private func nodeRow(_ node: WorkspaceNode, depth: Int, isSelected: Bool) -> some View {
    HStack(spacing: 5) {
      indentGuides(depth: depth)

      // Reserve the folder rows' disclosure slot so a file icon at the same
      // depth aligns under a sibling folder's icon (closes the old
      // depth*14+15 vs depth*14 misalignment).
      Color.clear.frame(width: Self.disclosureWidth)

      // File vs folder read as two brightness levels: the folder glyph is
      // muted, a file is base text — and a selected file takes the accent.
      Image(systemName: "doc.text")
        .foregroundStyle(isSelected ? themeAccent : themeText)

      renameableTitle(for: node.url, title: node.name)
        .font(rowTitleFont)
    }
    .padding(.horizontal, 6)
    .help(node.url?.path ?? node.name)
    .frame(
      maxWidth: .infinity, minHeight: Self.rowHeight, maxHeight: Self.rowHeight,
      alignment: .leading
    )
    .contentShape(Rectangle())
    .background(selectionBackground(isSelected))
  }

  /// A regular file outside the markdown allow-list: visible so it never looks deleted,
  /// but greyed-out and inert — no open-on-click, no expand/collapse chevron. The full
  /// filename (extension included) is shown, unlike a document row which shows the stem.
  private func foreignFileRow(_ node: WorkspaceNode, depth: Int) -> some View {
    HStack(spacing: 5) {
      // Same leading recipe as `nodeRow` — shared guides plus the reserved
      // disclosure slot — instead of the private `depth * 14 + 15` this row
      // used to carry. That literal drifted from `indentStep` and left a
      // foreign file misaligned with the documents it sits between.
      indentGuides(depth: depth)

      Color.clear.frame(width: Self.disclosureWidth)

      Image(systemName: "doc.text")
        .foregroundStyle(.secondary)
      Text(node.name)
        .lineLimit(1)
        .truncationMode(.middle)
        .foregroundStyle(.secondary)
    }
    .padding(.vertical, 4)
    .padding(.horizontal, 6)
    .help(node.url?.path ?? node.name)
    .frame(maxWidth: .infinity, alignment: .leading)
    .contentShape(Rectangle())
    .opacity(0.6)
  }

  private var searchText: Binding<String> {
    Binding(
      get: { appState.workspaceSearchQuery },
      set: { newValue in
        controller.updateWorkspaceSearch(query: newValue)
      }
    )
  }

  private func searchResultRow(
    _ result: WorkspaceSearchResult,
    isSelected: Bool,
    isHovered: Bool = false
  ) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack(spacing: 6) {
        Image(systemName: "doc.text")
          .foregroundStyle(.secondary)
        Text(result.title)
          .lineLimit(1)
          .truncationMode(.middle)
      }

      // A path's informative ends are its first and last segments, so this one
      // elides from the middle too. The snippet below deliberately does not —
      // prose reads from the head.
      Text(result.displayPath)
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)

      if let snippet = result.snippet {
        Text(snippet)
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }
    }
    .padding(.vertical, 4)
    .padding(.horizontal, 6)
    .help(result.displayPath)
    .frame(maxWidth: .infinity, alignment: .leading)
    .contentShape(Rectangle())
    .background(searchResultSelectionBackground(isSelected: isSelected, isHovered: isHovered))
  }

  private func searchResultSelectionBackground(isSelected: Bool, isHovered: Bool) -> some View {
    RoundedRectangle(cornerRadius: 6, style: .continuous)
      .fill(
        isSelected
          ? themeAccent.opacity(0.24)
          : (isHovered ? themeText.opacity(0.06) : Color.clear)
      )
  }

  private func selectionBackground(_ isSelected: Bool) -> some View {
    ZStack(alignment: .leading) {
      RoundedRectangle(cornerRadius: 6, style: .continuous)
        .fill(isSelected ? themeAccent.opacity(0.16) : Color.clear)
      if isSelected {
        // 2 px accent bar hard against the row's leading edge.
        themeAccent
          .frame(width: 2)
          .clipShape(RoundedRectangle(cornerRadius: 1, style: .continuous))
      }
    }
  }

  // MARK: - Theme chrome (5.1)

  /// The accent every sidebar row actually gets — the selected-file glyph, the
  /// selection wash, the 2 px leading bar and the selected Open Files row.
  ///
  /// It is `ThemeTokens.legibleAccent` rather than the raw token because the
  /// sidebar is painted on the window CHROME, not on the reading surface the
  /// accent was tuned for; see that property. Named and static so the pin can
  /// measure the value the rows are handed instead of re-deriving it.
  static func chromeAccentColor(for tokens: ThemeTokens) -> NSColor { tokens.legibleAccent }

  private var themeAccent: Color { Color(Self.chromeAccentColor(for: themeManager.skin.tokens)) }
  private var themeMuted: Color { Color(themeManager.skin.tokens.muted.nsColor) }
  private var themeText: Color { Color(themeManager.skin.tokens.text.nsColor) }
  private var themeBorder: Color { Color(themeManager.skin.tokens.border.nsColor) }
  private var themeWarning: Color { Color(themeManager.skin.tokens.warning.nsColor) }

  /// Row-title face: the theme's heading family at 12.5 pt (Archivo in Ink,
  /// Newsreader in Parchment…), or the system face when the theme carries no
  /// bundled family (adaptive default/raw). `Font.custom` degrades to the
  /// system font if the family did not register, matching the native fallback.
  private var rowTitleFont: Font {
    let family = themeManager.skin.tokens.previewHeadingFamily
    return family.isEmpty ? .system(size: 12.5) : .custom(family, size: 12.5)
  }

  private static let rowHeight: CGFloat = 26

  /// Leading width one nesting level costs. The rail is a depth cue, not a
  /// margin: at the sidebar's minimum column width (180 pt, see
  /// `ContentView.navigationSplitViewColumnWidth`) the old 22 pt step spent
  /// 110 pt of that on a depth-5 row and left ~13 pt for the filename, which
  /// is why deep trees truncated names down to `2026-06-04_t…`. At 11 pt the
  /// same row keeps ~68 pt of title, and a 1 pt guide line still reads clearly
  /// inside an 11 pt column.
  private static let indentStep: CGFloat = 11
  private static let disclosureWidth: CGFloat = 14

  /// One 1 px vertical guide per indentation level, in the theme's border tint —
  /// the tree-depth rails from 5.1. Consumes `depth * indentStep` of leading
  /// width so a row's icon lands at a fixed x for its depth.
  @ViewBuilder
  private func indentGuides(depth: Int) -> some View {
    if depth > 0 {
      HStack(spacing: 0) {
        ForEach(0..<depth, id: \.self) { _ in
          themeBorder
            .frame(width: 1)
            .frame(width: Self.indentStep, alignment: .leading)
        }
      }
      .frame(maxHeight: .infinity)
    }
  }

  @ViewBuilder
  private func renameableTitle(for url: URL?, title: String, isFolder: Bool = false) -> some View {
    if let url, renamingURL?.standardizedFileURL == url.standardizedFileURL {
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 4) {
          InlineRenameField(
            text: $renameText,
            focusToken: renameFocusToken,
            accessibilityIdentifier: "pensieve.sidebar.renameField",
            onCommit: {
              commitRename(url)
            },
            onCancel: {
              cancelRename()
            }
          )
          .frame(maxWidth: .infinity)

          Button("Cancel Rename", systemImage: "xmark.circle.fill") {
            cancelRename()
          }
          .labelStyle(.iconOnly)
          .buttonStyle(.borderless)
          .help("Cancel Rename")
          .accessibilityIdentifier("pensieve.sidebar.cancelRename")
        }

        if WorkspaceScanner.warnsAboutLeavingMarkdownFamily(
          typedName: renameText, isFolder: isFolder)
        {
          Text("Will be shown as non-markdown")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
      }
    } else {
      // Middle truncation, not the default tail: workspace names are routinely
      // date-prefixed (`2026-06-04_tab-close-plan`), so a tail-truncated title
      // in a narrow sidebar collapses to the part every sibling shares. Keeping
      // both ends leaves the row identifiable — `2026-06-04_…-close-plan`.
      Text(title)
        .lineLimit(1)
        .truncationMode(.middle)
    }
  }

  @ViewBuilder
  private func documentContextMenu(for doc: DocumentRef) -> some View {
    // Every open lands as a native tab, so a separate "Open in New Window"
    // item would be a second button for exactly this one.
    Button("Open") {
      controller.openDocumentWindow(id: doc.id)
    }

    Button("Open in Default App") {
      openExternally(doc.url)
    }

    dispatchMenu(for: doc.url)

    Button("Close from Open Files") {
      controller.closeOpenFile(id: doc.id)
    }

    Button("Reveal in Finder") {
      revealInFinder(doc.url)
    }

    if isExistingFile(doc.url) {
      ShareLink(item: doc.url) {
        Text("Share…")
      }
    }

    Divider()

    Button("Rename") {
      beginRename(url: doc.url, currentName: WorkspaceScanner.renamePrefill(for: doc.url))
    }

    Button("Duplicate") {
      controller.duplicateItem(url: doc.url)
    }

    Button("Move to Trash") {
      Task { await controller.moveItemToTrash(url: doc.url) }
    }

    Divider()

    Button("Copy Name") {
      copyPath(doc.title)
    }

    Button("Copy Path") {
      copyPath(doc.url.path)
    }

    if let relativePath = doc.relativePath {
      Button("Copy Workspace Path") {
        copyPath(relativePath)
      }

      Button("Copy Markdown Link") {
        copyPath("[\(doc.title)](\(markdownLinkPath(relativePath)))")
      }
    }
  }

  @ViewBuilder
  private func nodeContextMenu(for node: WorkspaceNode) -> some View {
    if node.kind == .document, let url = node.url {
      if let documentID = node.documentID,
        let doc = appState.document(id: documentID)
      {
        documentContextMenu(for: doc)

        Divider()

        Button("Exclude from Workspace") {
          controller.excludeFromWorkspace(url: url)
        }
      } else {
        Button("Open") {
          controller.selectWorkspaceNode(node)
        }

        Button("Open in Default App") {
          openExternally(url)
        }

        dispatchMenu(for: url)

        Button("Reveal in Finder") {
          revealInFinder(url)
        }

        Divider()

        Button("Rename") {
          beginRename(url: url, currentName: WorkspaceScanner.renamePrefill(for: url))
        }

        Button("Duplicate") {
          controller.duplicateItem(url: url)
        }

        Button("Move to Trash") {
          Task { await controller.moveItemToTrash(url: url) }
        }

        Divider()

        Button("Exclude from Workspace") {
          controller.excludeFromWorkspace(url: url)
        }

        Divider()

        Button("Copy Name") {
          copyPath(url.lastPathComponent)
        }

        Button("Copy Path") {
          copyPath(url.path)
        }
      }
    } else if node.kind == .foreignFile, let url = node.url {
      if url.pathExtension.isEmpty {
        Button("Add .md Extension") {
          _ = controller.renameItem(url: url, to: url.lastPathComponent + ".md")
        }

        Divider()
      }

      Button("Reveal in Finder") {
        revealInFinder(url)
      }

      Button("Copy Path") {
        copyPath(url.path)
      }
    } else if let url = node.url {
      Button("New File") {
        expandedNodeIDs.insert(node.id)
        _ = controller.createDocument(in: url)
      }

      Button("New Folder") {
        expandedNodeIDs.insert(node.id)
        _ = controller.createFolder(in: url)
      }

      Divider()

      if isWorkspaceRoot(url) {
        Button("Remove Folder from Workspace") {
          controller.removeWorkspaceRoot(url: url)
        }
      } else {
        Button("Exclude from Workspace") {
          controller.excludeFromWorkspace(url: url)
        }
      }

      Divider()

      Button("Rename") {
        beginRename(url: url, currentName: url.lastPathComponent)
      }

      Button("Duplicate") {
        controller.duplicateItem(url: url)
      }

      // Workspace roots are detached through "Remove Folder from Workspace";
      // AppController.moveItemToTrash rejects them, so don't offer the item.
      if !isWorkspaceRoot(url) {
        Button("Move to Trash") {
          Task { await controller.moveItemToTrash(url: url) }
        }
      }

      Divider()

      if isNodeExpanded(node) {
        Button("Collapse Folder") {
          expandedNodeIDs.remove(node.id)
        }
      } else {
        Button("Expand Folder") {
          expandedNodeIDs.insert(node.id)
        }
      }

      Button("Reveal in Finder") {
        revealInFinder(url)
      }

      Button("Copy Path") {
        copyPath(url.path)
      }
    }
  }

  /// Every workflow row opens the canonical configuration sheet with THIS file
  /// preselected — the click itself never launches a run. Disabled wholesale in
  /// the sandboxed (App Store) build, matching the toolbar and Agents menu.
  private func dispatchMenu(for url: URL) -> some View {
    Menu("Dispatch to Agent") {
      ForEach(controller.agentWorkflows, id: \.self) { workflow in
        Button("\(workflow)…") {
          controller.requestFileDispatch(url: url, workflow: workflow, source: .sidebar)
        }
      }
    }
    .disabled(!SandboxCapabilities.allowsExternalAgentDispatch())
  }

  private func openExternally(_ url: URL) {
    NSWorkspace.shared.open(url)
  }

  private var rootCreationURL: URL? {
    appState.workspaceRoots.first?.url.standardizedFileURL ?? appState.folderURL
  }

  private func isWorkspaceRoot(_ url: URL) -> Bool {
    let standardizedURL = url.standardizedFileURL
    return appState.workspaceRoots.contains {
      $0.url.standardizedFileURL == standardizedURL
    }
  }

  private func createRootDocument() {
    if rootCreationURL != nil {
      _ = controller.createDocument(in: nil)
    } else {
      controller.createUntitledDocument()
    }
  }

  private func createRootFolder() {
    _ = controller.createFolder(in: nil)
  }

  private func isExistingFile(_ url: URL) -> Bool {
    var isDirectory = ObjCBool(false)
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
      && !isDirectory.boolValue
  }

  private func revealInFinder(_ url: URL) {
    NSWorkspace.shared.activateFileViewerSelecting([url])
  }

  private func copyPath(_ path: String) {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(path, forType: .string)
  }

  private func markdownLinkPath(_ path: String) -> String {
    path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
  }

  private func beginRename(url: URL, currentName: String) {
    renamingURL = url.standardizedFileURL
    renameText = currentName
    renameFocusToken &+= 1
  }

  private func commitRename(_ url: URL) {
    let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      appState.lastError = "Name cannot be empty."
      return
    }
    guard controller.renameItem(url: url, to: trimmed) else { return }
    cancelRename()
  }

  private func cancelRename() {
    renamingURL = nil
    renameText = ""
  }

  private func handleDrop(_ providers: [NSItemProvider], into folderURL: URL?) -> Bool {
    guard let folderURL else { return false }
    for provider in providers
    where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
      provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
        let url: URL?
        if let data = item as? Data {
          url = URL(dataRepresentation: data, relativeTo: nil)
        } else {
          url = item as? URL
        }
        guard let url else { return }
        Task { @MainActor in
          controller.moveItem(url: url, toFolder: folderURL)
        }
      }
      return true
    }
    return false
  }

  private func dropTargetBinding(for nodeID: WorkspaceNode.ID) -> Binding<Bool> {
    Binding(
      get: { dropTargetFolderID == nodeID },
      set: { isTargeted in
        dropTargetFolderID = isTargeted ? nodeID : nil
      }
    )
  }

  private var rootNodeIDs: [WorkspaceNode.ID] {
    appState.workspaceTree.map(\.id)
  }

  private func isNodeExpanded(_ node: WorkspaceNode) -> Bool {
    expandedNodeIDs.contains(node.id)
  }

  private func reconcileWorkspaceRootExpansion() {
    let currentRootIDs = Set(rootNodeIDs)
    let newRootIDs = currentRootIDs.subtracting(knownRootNodeIDs)
    expandedNodeIDs.formUnion(newRootIDs)
    expandedNodeIDs = expandedNodeIDs.filter { id in
      currentRootIDs.contains(id) || isDescendantNodeID(id)
    }
    knownRootNodeIDs = currentRootIDs
  }

  private func isDescendantNodeID(_ id: WorkspaceNode.ID) -> Bool {
    appState.workspaceTree.contains { root in
      containsNode(id, in: root.children ?? [])
    }
  }

  private func containsNode(_ id: WorkspaceNode.ID, in nodes: [WorkspaceNode]) -> Bool {
    nodes.contains { node in
      node.id == id || containsNode(id, in: node.children ?? [])
    }
  }

  private var sidebarTitle: String {
    if appState.workspaceRoots.count == 1, let root = appState.workspaceRoots.first {
      return root.name
    }
    if !appState.workspaceRoots.isEmpty {
      return "Workspace"
    }
    return "Pensieve"
  }

  private func isSelectedOrHovered(_ id: DocumentRef.ID) -> Bool {
    appState.selectedDocumentID == id || hoveredDocumentID == id
  }

  private func updateHoveredDocument(_ id: DocumentRef.ID, isHovered: Bool) {
    hoveredDocumentID = Self.updatedHover(hoveredDocumentID, eventID: id, isHovered: isHovered)
  }

  /// A late exit from the previous row must not erase the new row's hover.
  static func updatedHover<ID: Equatable>(_ current: ID?, eventID: ID, isHovered: Bool) -> ID? {
    if isHovered { return eventID }
    return current == eventID ? nil : current
  }

  /// Hover is transient pointer feedback, never a document selection.
  static func searchResultIsSelected(
    _ id: DocumentRef.ID, selectedIDs: Set<DocumentRef.ID>, activeDocumentID: DocumentRef.ID?
  ) -> Bool {
    selectedIDs.isEmpty ? activeDocumentID == id : selectedIDs.contains(id)
  }

  private func toggleExpanded(_ id: WorkspaceNode.ID) {
    if expandedNodeIDs.contains(id) {
      expandedNodeIDs.remove(id)
    } else {
      expandedNodeIDs.insert(id)
    }
  }
}

/// The shipped workspace list, also exercised without a window by the native
/// list cost tests. Its row closure keeps the document/folder actions owned by
/// SidebarView.
struct SidebarWorkspaceList<RowContent: View>: View {
  let rows: [FlattenedWorkspaceRow]
  @ViewBuilder var rowContent: (FlattenedWorkspaceRow) -> RowContent

  var body: some View {
    List {
      ForEach(rows) { row in
        SidebarWorkspaceRow {
          rowContent(row)
        }
      }
    }
    .listStyle(.sidebar)
    .accessibilityIdentifier("pensieve.sidebar.list.workspace")
  }
}

/// List can count one direct row without evaluating the conditional
/// document/folder/foreign-file content. Keep the closure deferred until this
/// row's body is needed; calling it in ForEach would still build the whole list.
private struct SidebarWorkspaceRow<Content: View>: View {
  @ViewBuilder var content: () -> Content

  var body: some View {
    HStack(spacing: 0) {
      content()
    }
  }
}

private struct InlineRenameField: NSViewRepresentable {
  @Binding var text: String
  var focusToken: Int
  var accessibilityIdentifier: String
  var onCommit: () -> Void
  var onCancel: () -> Void

  func makeNSView(context: Context) -> RenameTextField {
    let field = RenameTextField(frame: .zero)
    field.isBordered = false
    field.drawsBackground = true
    field.backgroundColor = .controlBackgroundColor
    field.focusRingType = .none
    field.lineBreakMode = .byTruncatingMiddle
    field.delegate = context.coordinator
    field.coordinator = context.coordinator
    field.setAccessibilityIdentifier(accessibilityIdentifier)
    return field
  }

  func updateNSView(_ field: RenameTextField, context: Context) {
    context.coordinator.parent = self
    if field.stringValue != text {
      field.stringValue = text
    }
    guard context.coordinator.lastFocusToken != focusToken else { return }
    context.coordinator.lastFocusToken = focusToken
    context.coordinator.isCompleting = false
    DispatchQueue.main.async {
      field.window?.makeFirstResponder(field)
      field.currentEditor()?.selectedRange = selectedNameRange(in: field.stringValue)
    }
  }

  func makeCoordinator() -> Coordinator {
    Coordinator(parent: self)
  }

  @MainActor
  final class Coordinator: NSObject, NSTextFieldDelegate {
    var parent: InlineRenameField
    var lastFocusToken: Int
    var isCompleting = false

    init(parent: InlineRenameField) {
      self.parent = parent
      self.lastFocusToken = parent.focusToken
    }

    func commit(_ field: NSTextField) {
      isCompleting = true
      parent.text = field.stringValue
      parent.onCommit()
    }

    func cancel() {
      isCompleting = true
      parent.onCancel()
    }

    func controlTextDidChange(_ notification: Notification) {
      guard let field = notification.object as? NSTextField else { return }
      parent.text = field.stringValue
    }

    func controlTextDidEndEditing(_ notification: Notification) {
      guard !isCompleting, let field = notification.object as? NSTextField else { return }
      commit(field)
    }
  }

  final class RenameTextField: NSTextField {
    weak var coordinator: Coordinator?

    override func keyDown(with event: NSEvent) {
      switch event.keyCode {
      case 36, 76:
        coordinator?.commit(self)
      case 53:
        coordinator?.cancel()
      default:
        super.keyDown(with: event)
      }
    }
  }
}

private func selectedNameRange(in filename: String) -> NSRange {
  let name = (filename as NSString).deletingPathExtension
  guard !name.isEmpty else {
    return NSRange(location: 0, length: (filename as NSString).length)
  }
  return NSRange(location: 0, length: (name as NSString).length)
}

private struct WorkspaceActivityMiniView: View {
  let activity: WorkspaceActivity

  var body: some View {
    Text(activity.detail)
      .font(.caption)
      .foregroundStyle(.secondary)
      .lineLimit(2)
      .accessibilityElement(children: .combine)
      .accessibilityLabel("\(activity.title): \(activity.detail)")
      .accessibilityIdentifier("pensieve.sidebar.activity")
  }
}
