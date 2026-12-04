import AppKit
import Carbon.HIToolbox
import Combine
import Quartz
import SwiftUI

final class SpotlightPanel: NSPanel {
    weak var previewCoordinator: QuickLookCoordinator?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    // QLPreviewPanel is an AppKit singleton; it walks the key window's
    // responder chain to find who feeds it content. The window is the
    // last stop on that chain, so claiming control here works no matter
    // which SwiftUI view currently holds first responder.
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        previewCoordinator != nil
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        previewCoordinator?.beginControl(of: panel)
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        previewCoordinator?.endControl(of: panel)
    }
}

final class SearchWindowController: NSWindowController, NSWindowDelegate {
    private let viewModel: SearchViewModel
    private var keyMonitor: Any?
    private let quickLook: QuickLookCoordinator
    private var cancellables = Set<AnyCancellable>()

    init(viewModel: SearchViewModel) {
        self.viewModel = viewModel
        self.quickLook = QuickLookCoordinator(viewModel: viewModel)

        let panel = SpotlightPanel(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 540),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // No window shadow: translucent glass in a rectangular window makes
        // AppKit draw a hard-cornered shadow around the full window rect (a
        // visible rectangular line while key), instead of following the
        // rounded bubble. Same reason as the onboarding panel.
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isMovableByWindowBackground = true
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.hidesOnDeactivate = true
        panel.animationBehavior = .none

        let root = SearchView(viewModel: viewModel)
        let hosting = NSHostingView(rootView: root)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = hosting

        super.init(window: panel)
        panel.delegate = self
        panel.previewCoordinator = quickLook
        // Mouse clicks and thumb-strip scrubbing change the selection
        // outside the key monitor's arrow handling — keep an open Quick
        // Look preview tracking whatever row is selected.
        // receive(on:) hops to the next main-queue turn: @Published emits
        // on willSet, so a synchronous sink would read the OLD selection
        // and refresh the preview against the wrong row.
        viewModel.$selectedIndex
            .combineLatest(viewModel.$selectedThumbIndex)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in self?.quickLook.refreshIfVisible() }
            .store(in: &cancellables)
        // Position once at init so the first show doesn't render at (0,0)
        // for a frame before snapping into place.
        repositionForCurrentScreen()
        installKeyMonitor()
        // ViewModel's open() pipeline calls this synchronously the moment
        // a dismissable result is selected (keyboard OR mouse). Routes to
        // hide() so the panel vanishes in the same frame as the action,
        // before LaunchServices blocks on launching the target app.
        viewModel.onDismiss = { [weak self] in self?.hide() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func toggle() {
        guard let window else { return }
        if window.isVisible {
            hide()
        } else {
            show()
        }
    }

    private func show() {
        guard let window else { return }

        // BEFORE we steal focus, capture the app that was frontmost so
        // window-management commands target THAT app, not our own panel.
        // Skip ourselves and the loginwindow PID. Same critical timing
        // as the text-selection grab below — once NSApp.activate fires,
        // frontmostApplication is us.
        let frontmost = NSWorkspace.shared.frontmostApplication
        if let app = frontmost, app.processIdentifier != getpid() {
            viewModel.setWindowTarget(
                pid: app.processIdentifier,
                appName: app.localizedName
            )
        } else {
            viewModel.setWindowTarget(pid: nil, appName: nil)
        }

        // Read the open browser tabs now, in the background, so they are
        // searchable by the time a query is typed. The frontmost app is
        // passed along so a browser the user was just in ranks first.
        viewModel.refreshBrowserTabs(
            frontmostBundleID: frontmost?.bundleIdentifier
        )

        // BEFORE we steal focus, try to grab whatever text the user has
        // selected in the frontmost app. If they have a selection, we
        // open straight into "acting mode" with that text as the context
        // — so they can say things like "send a summary of this to mikki"
        // about anything they're reading. If there's no selection, this
        // is a no-op (returns nil silently) and we open as normal search.
        let captured = TextSelectionCapture.grab()

        repositionForCurrentScreen()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        if let captured {
            viewModel.beginActingWithSelection(
                text: captured.text,
                sourceAppName: captured.sourceAppName
            )
        }
    }

    private func hide() {
        quickLook.close()
        window?.orderOut(nil)
        viewModel.reset()
    }

    private func repositionForCurrentScreen() {
        guard let window, let screen = NSScreen.main else { return }
        let size = window.frame.size
        let visible = screen.visibleFrame
        let x = visible.midX - size.width / 2
        // Sit at roughly 1/4 from the top, like Spotlight.
        let y = visible.maxY - visible.height * 0.28 - size.height / 2
        window.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  let window = self.window,
                  window.isKeyWindow else { return event }

            // While the compose panel is showing, hand everything except
            // Escape (cancel) and ⌘↩ (send) through to SwiftUI so the
            // TextEditor + button shortcuts work natively.
            if self.viewModel.composeState != nil {
                switch Int(event.keyCode) {
                case kVK_Escape:
                    self.viewModel.cancelCompose()
                    return nil
                default:
                    return event
                }
            }

            switch Int(event.keyCode) {
            case kVK_Escape:
                // In acting mode without a compose panel yet, Esc backs out
                // of acting rather than dismissing the whole window.
                if self.viewModel.actingOn != nil {
                    self.viewModel.cancelCompose()
                    return nil
                }
                // Hierarchical layer-pop: zoomed → deck → blended →
                // clear query → dismiss. The VM decides; controller only
                // acts on the .dismiss outcome.
                switch self.viewModel.handleEscape() {
                case .handled: break
                case .dismiss: self.hide()
                }
                return nil
            case kVK_DownArrow:
                if self.viewModel.viewMode == .deck {
                    self.viewModel.moveCardSelection(by: 1)
                } else {
                    self.viewModel.moveSelection(by: 1)
                }
                return nil
            case kVK_UpArrow:
                if self.viewModel.viewMode == .deck {
                    self.viewModel.moveCardSelection(by: -1)
                } else {
                    self.viewModel.moveSelection(by: -1)
                }
                return nil
            case kVK_Return, kVK_ANSI_KeypadEnter:
                // In acting mode the typed text is an action intent, not a
                // search query — submit it to the planner.
                if self.viewModel.actingOn != nil {
                    self.viewModel.submitActionIntent()
                    return nil
                }
                // Enter on a category card zooms into that category's full
                // list. From the zoomed list and from the blended list,
                // Enter opens the selected result as usual.
                if self.viewModel.viewMode == .deck {
                    self.viewModel.zoomSelectedCard()
                    return nil
                }
                // ⌘↩ "act on this result" flow — TEMPORARILY DISABLED.
                // The action-chaining feature (planner picks the next
                // action from typed intent + selected result) is WIP and
                // unstable; re-enabling will surface half-finished
                // compose flows and partial planner output. Leaving the
                // block in place — commented — so the wiring is one
                // uncomment away when the feature is ready to ship.
                // ────────────────────────────────────────────────────
                // if event.modifierFlags.contains(.command),
                //    self.viewModel.results.indices.contains(self.viewModel.selectedIndex) {
                //     let r = self.viewModel.results[self.viewModel.selectedIndex]
                //     // ⌘↩ on a collection row is meaningless (the row isn't
                //     // an openable target). Fall through silently — let the
                //     // user pick a thumb first with → before acting.
                //     if case .imagesCollection = r.openTarget {
                //         return nil
                //     }
                //     self.viewModel.beginActing(on: r)
                //     return nil
                // }
                // Photo collection row: row-level ↩ zooms into Images;
                // thumb-level ↩ opens the focused photo. Dismissal of
                // the panel is now ViewModel-owned (via the onDismiss
                // callback wired in init), so both paths can just call
                // through without any local hide / dispatch dance.
                if self.viewModel.results.indices.contains(self.viewModel.selectedIndex),
                   case .imagesCollection(let photos)
                        = self.viewModel.results[self.viewModel.selectedIndex].openTarget {
                    if let thumbIdx = self.viewModel.selectedThumbIndex,
                       photos.indices.contains(thumbIdx) {
                        _ = self.viewModel.open(photos[thumbIdx])
                    } else {
                        self.viewModel.zoomToImagesFromCollection()
                    }
                    return nil
                }
                _ = self.viewModel.openSelected()
                return nil
            case kVK_LeftArrow:
                // ← only does work on a collection row in the blended /
                // zoomed list — retreats focus through the thumb strip
                // and back to row-level. Pass through to SwiftUI on any
                // other row so cursor movement inside the search field
                // still works the normal way.
                if self.viewModel.viewMode != .deck,
                   self.viewModel.selectedPhotoCollection != nil,
                   self.viewModel.selectedThumbIndex != nil {
                    self.viewModel.retreatThumbSelection()
                    return nil
                }
                return event
            case kVK_RightArrow:
                // → enters / advances thumb focus on a collection row.
                // Same passthrough-on-other-rows policy as ←.
                if self.viewModel.viewMode != .deck,
                   self.viewModel.selectedPhotoCollection != nil {
                    self.viewModel.advanceThumbSelection()
                    return nil
                }
                return event
            case kVK_Space:
                // ⇧Space toggles Quick Look on the selected row. Plain
                // Space can't do it the way Finder does — the search field
                // owns typing, so an unmodified Space must keep inserting
                // a space into the query. Shift is never held across a
                // space while typing, so ⇧Space is free. No-op on rows
                // with nothing on disk to preview.
                if event.modifierFlags.contains(.shift), self.viewModel.actingOn == nil {
                    self.quickLook.toggle()
                    return nil
                }
                return event
            case kVK_ANSI_Y:
                // ⌘Y also works — Finder's menu shortcut for Quick Look,
                // for muscle memory from Finder/Alfred.
                if event.modifierFlags.contains(.command), self.viewModel.actingOn == nil {
                    self.quickLook.toggle()
                    return nil
                }
                return event
            case kVK_Tab:
                // Tab now toggles the category deck instead of cycling
                // the (now-removed) pill strip. Shift-Tab is reserved
                // for future "back to deck from zoomed" once we want
                // a distinct gesture; right now Esc does that job.
                self.viewModel.toggleDeck()
                return nil
            default:
                return event
            }
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        // Losing key status to the Quick Look panel is part of previewing,
        // not the user clicking away — keep the search session alive.
        if quickLook.isActive { return }
        hide()
    }
}
