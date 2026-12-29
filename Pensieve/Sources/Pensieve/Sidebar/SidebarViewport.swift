import AppKit
import SwiftUI

/// A document tab has its own native List. Transfer the clip only on explicit
/// sidebar navigation, never on hover, typing or ordinary tab selection.
@MainActor
final class SidebarViewport {
  enum ListKind { case workspace, openFiles, search }

  struct Transfer: Equatable {
    let id = UUID()
    let destination: DocumentIdentity
    let list: ListKind
    let offset: CGFloat
    let rows: Int
  }

  weak var scroll: NSScrollView?

  private var scheduled: UUID?

  func schedule(
    _ transfer: Transfer, in workspace: WorkspaceStore, list: ListKind,
    document: DocumentIdentity?, scroll: NSScrollView
  ) {
    guard scheduled != transfer.id, workspace.sidebarTransfer == transfer else { return }
    scheduled = transfer.id
    // A row can be recycled before the next layout turn. The list, not
    // the originating row, owns this one-shot restoration.
    DispatchQueue.main.async { [weak self, weak scroll] in
      guard let self, self.scheduled == transfer.id else { return }
      self.scheduled = nil
      guard let scroll, scroll === self.scroll else { return }
      self.restore(transfer, in: workspace, list: list, document: document)
    }
  }

  func transfer(to destination: DocumentIdentity, list: ListKind) -> Transfer? {
    guard let scroll, let table = scroll.documentView as? NSTableView else { return nil }
    return Transfer(
      destination: destination.standardized, list: list,
      offset: scroll.contentView.bounds.minY, rows: table.numberOfRows)
  }

  /// A new workspace starts with zero rows while its snapshot is being
  /// flattened. Never let a placeholder or stale collapsed tree eat the offset.
  func restore(
    _ transfer: Transfer, in workspace: WorkspaceStore, list: ListKind,
    document: DocumentIdentity?
  ) {
    guard workspace.sidebarTransfer == transfer, transfer.list == list,
      transfer.destination == document?.standardized,
      let scroll, let table = scroll.documentView as? NSTableView,
      table.numberOfRows > 0, scroll.contentView.bounds.height > 0,
      list != .workspace || table.numberOfRows == transfer.rows
    else { return }
    workspace.sidebarTransfer = nil
    let clip = scroll.contentView
    var bounds = clip.bounds
    bounds.origin.y = transfer.offset
    clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
    scroll.reflectScrolledClipView(clip)
  }
}

/// Installed inside materialized rows only. List has no public API for
/// restoring a fractional point offset. Never search the window's other lists.
struct SidebarClipProbe: NSViewRepresentable {
  let viewport: SidebarViewport
  let workspace: WorkspaceStore
  let list: SidebarViewport.ListKind
  let document: DocumentIdentity?
  let transfer: SidebarViewport.Transfer?

  func makeNSView(context: Context) -> Probe { Probe() }

  func updateNSView(_ view: Probe, context: Context) {
    view.configuration = self
    view.connect()
  }

  final class Probe: NSView {
    var configuration: SidebarClipProbe?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      connect()
    }
    override func layout() {
      super.layout()
      connect()
    }

    func connect() {
      guard let configuration, let scroll = enclosingScrollView else { return }
      configuration.viewport.scroll = scroll
      guard let transfer = configuration.transfer, transfer.list == configuration.list,
        transfer.destination == configuration.document?.standardized
      else { return }
      configuration.viewport.schedule(
        transfer, in: configuration.workspace, list: configuration.list,
        document: configuration.document, scroll: scroll)
    }
  }
}
