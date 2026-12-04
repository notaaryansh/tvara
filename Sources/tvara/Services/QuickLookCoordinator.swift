import AppKit
import Carbon.HIToolbox
import Quartz

/// Drives the system Quick Look panel (`QLPreviewPanel`) for the selected
/// search result. The panel is a singleton owned by AppKit; control of it
/// is negotiated through the responder chain — `SpotlightPanel` overrides
/// `acceptsPreviewPanelControl` / `beginPreviewPanelControl` /
/// `endPreviewPanelControl` and forwards here.
///
/// Previewable results are the ones backed by a real file on disk:
/// `.file(path)` rows (files, folders, photos) and the focused thumb of a
/// photo-collection row. Rows that open via app deep links (mail,
/// messages, browser history) have no local document to render, so ⌘Y is
/// a no-op on them.
@MainActor
final class QuickLookCoordinator: NSObject, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    private let viewModel: SearchViewModel

    /// True between beginPreviewPanelControl and endPreviewPanelControl.
    /// SearchWindowController consults this in windowDidResignKey: the
    /// search panel losing key status to the Quick Look panel must NOT
    /// dismiss the search session.
    private(set) var isActive = false

    init(viewModel: SearchViewModel) {
        self.viewModel = viewModel
    }

    /// File URL for the currently selected row, or nil when the row has
    /// no on-disk document to preview.
    var currentPreviewURL: URL? {
        guard viewModel.results.indices.contains(viewModel.selectedIndex) else { return nil }
        let result = viewModel.results[viewModel.selectedIndex]
        switch result.openTarget {
        case .file(let path):
            return URL(fileURLWithPath: path)
        case .imagesCollection(let photos):
            // Focused thumb if the user has scrubbed into the strip,
            // otherwise the strip's first photo.
            let idx = viewModel.selectedThumbIndex ?? 0
            guard photos.indices.contains(idx),
                  case .file(let path) = photos[idx].openTarget else { return nil }
            return URL(fileURLWithPath: path)
        default:
            return nil
        }
    }

    func toggle() {
        if panelIsVisible {
            QLPreviewPanel.shared().orderOut(nil)
        } else {
            guard viewModel.viewMode != .deck, currentPreviewURL != nil else { return }
            QLPreviewPanel.shared().makeKeyAndOrderFront(nil)
        }
    }

    func close() {
        guard panelIsVisible else { return }
        QLPreviewPanel.shared().orderOut(nil)
    }

    /// Called when the selection changes while the panel is up. Re-renders
    /// the preview in place; if the newly selected row has nothing to
    /// preview, the panel closes rather than showing a stale document.
    func refreshIfVisible() {
        guard panelIsVisible else { return }
        if currentPreviewURL == nil {
            QLPreviewPanel.shared().orderOut(nil)
        } else {
            QLPreviewPanel.shared().reloadData()
        }
    }

    private var panelIsVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    // MARK: responder-chain handoff (called by SpotlightPanel)

    func beginControl(of panel: QLPreviewPanel) {
        isActive = true
        panel.dataSource = self
        panel.delegate = self
    }

    func endControl(of panel: QLPreviewPanel) {
        isActive = false
        panel.dataSource = nil
        panel.delegate = nil
    }

    // MARK: QLPreviewPanelDataSource

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        currentPreviewURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        currentPreviewURL as NSURL?
    }

    // MARK: QLPreviewPanelDelegate

    /// While the Quick Look panel is key it swallows keystrokes, so ↑/↓
    /// list navigation is re-routed from here — same behavior as Finder,
    /// where arrows move the selection underneath a live preview.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        switch Int(event.keyCode) {
        case kVK_DownArrow:
            viewModel.moveSelection(by: 1)
            refreshIfVisible()
            return true
        case kVK_UpArrow:
            viewModel.moveSelection(by: -1)
            refreshIfVisible()
            return true
        default:
            return false
        }
    }
}
