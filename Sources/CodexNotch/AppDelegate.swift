import AppKit
import Combine
import SwiftUI

@main
struct CodexNotchApp {
    static func main() {
        if CommandLine.arguments.contains("--print-snapshot") || CommandLine.arguments.contains("--print-fast-snapshot") {
            let includePeriodUsage = !CommandLine.arguments.contains("--print-fast-snapshot")
            let snapshot = CodexUsageStore().loadSnapshot(includePeriodUsage: includePeriodUsage)
            print("primary=\(Formatters.percent(snapshot.primaryPercent)) secondary=\(Formatters.percent(snapshot.secondaryPercent)) running=\(snapshot.isRunning)")
            print("usage24h=\(snapshot.usage24h) usage7d=\(snapshot.usage7d) usage30d=\(snapshot.usage30d)")
            for task in snapshot.tasks.prefix(4) {
                print("task=\(task.status.label) \(task.title) \(task.tokenCount)")
            }
            if let error = snapshot.errorMessage {
                print("error=\(error)")
            }
            return
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        ProcessInfo.processInfo.disableAutomaticTermination("NotchAI runs as a persistent notch overlay")
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var overlayController: NotchOverlayController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.makeMainMenu()
        overlayController = NotchOverlayController()
        overlayController?.show()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    private static func makeMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu(title: "NotchAI")
        appMenu.addItem(withTitle: "退出 NotchAI", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(editMenuItem("撤销", action: Selector(("undo:")), key: "z"))
        editMenu.addItem(editMenuItem("重做", action: Selector(("redo:")), key: "Z", modifiers: [.command, .shift]))
        editMenu.addItem(.separator())
        editMenu.addItem(editMenuItem("剪切", action: #selector(NSText.cut(_:)), key: "x"))
        editMenu.addItem(editMenuItem("拷贝", action: #selector(NSText.copy(_:)), key: "c"))
        editMenu.addItem(editMenuItem("粘贴", action: #selector(NSText.paste(_:)), key: "v"))
        editMenu.addItem(.separator())
        editMenu.addItem(editMenuItem("全选", action: #selector(NSText.selectAll(_:)), key: "a"))
        editItem.submenu = editMenu

        return mainMenu
    }

    private static func editMenuItem(
        _ title: String,
        action: Selector,
        key: String,
        modifiers: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = nil
        return item
    }
}

@MainActor
final class NotchOverlayController {
    private enum OverlayAnimation {
        static let islandDuration: TimeInterval = 0.22
        static let detailDuration: TimeInterval = 0.28
        static let idleHideDelay: TimeInterval = 0.38
        static let revealHorizontalPadding: CGFloat = 10
        static let revealHeight: CGFloat = 20
    }

    private let settings = CodexNotchSettings()
    private lazy var viewModel = UsageViewModel(settings: settings)
    private lazy var remoteViewModel = RemoteMonitorViewModel(settings: settings)
    private lazy var newAPIViewModel = BalanceMonitorViewModel(source: .newAPI, settings: settings)
    private lazy var subAPIViewModel = BalanceMonitorViewModel(source: .subAPI, settings: settings)
    private let overlayState = OverlayState()
    private let window: NSPanel
    private let detailWindow: NSPanel
    private lazy var settingsController = SettingsWindowController(
        settings: settings,
        remoteViewModel: remoteViewModel,
        newAPIViewModel: newAPIViewModel,
        subAPIViewModel: subAPIViewModel,
        onRefresh: { [weak self] in
            self?.viewModel.refreshAll()
        }
    )
    private var cancellables: Set<AnyCancellable> = []
    private var eventMonitors: [Any] = []
    private var islandVisibleFrame: NSRect = .zero
    private var detailVisibleFrame: NSRect = .zero
    private var isIslandVisible = false
    private var isPointerInsideRevealArea = false
    private var pendingHideWorkItem: DispatchWorkItem?
    private var islandVisibilityGeneration = 0
    private var detailVisibilityGeneration = 0

    init() {
        window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: IslandMetrics.width, height: IslandMetrics.collapsedHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        detailWindow = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: IslandMetrics.width, height: IslandMetrics.detailHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        configureWindow()
        configureContent()
        applyWindowAppearances()
        observeState()
        observeScreenChanges()
        installEventMonitors()
        updateFrames()
    }

    func show() {
        refreshIslandVisibility(animated: false)
    }

    private func configureWindow() {
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        window.alphaValue = 1
        window.ignoresMouseEvents = true
        window.acceptsMouseMovedEvents = true
        window.isMovableByWindowBackground = false
        window.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]

        detailWindow.backgroundColor = .clear
        detailWindow.isOpaque = false
        detailWindow.hasShadow = false
        detailWindow.level = .statusBar
        detailWindow.alphaValue = 1
        detailWindow.ignoresMouseEvents = true
        detailWindow.acceptsMouseMovedEvents = true
        detailWindow.isMovableByWindowBackground = false
        detailWindow.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
    }

    private func configureContent() {
        let view = NotchIslandView(
            viewModel: viewModel,
            remoteViewModel: remoteViewModel,
            newAPIViewModel: newAPIViewModel,
            subAPIViewModel: subAPIViewModel,
            overlayState: overlayState,
            settings: settings,
            onSettings: { [weak self] in
                self?.showSettings()
            }
        )
        let hostingView = NSHostingView(rootView: view)
        hostingView.frame = NSRect(x: 0, y: 0, width: IslandMetrics.width, height: IslandMetrics.collapsedHeight)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        window.contentView = hostingView

        let detailView = DetailPanelView(
            viewModel: viewModel,
            remoteViewModel: remoteViewModel,
            newAPIViewModel: newAPIViewModel,
            subAPIViewModel: subAPIViewModel,
            overlayState: overlayState,
            settings: settings,
            onSettings: { [weak self] in
                self?.showSettings()
            },
            onLocalRefresh: { [weak self] in
                self?.viewModel.refreshAll()
            },
            onRemoteRefresh: { [weak self] in
                self?.remoteViewModel.refreshNow()
            },
            onNewAPIRefresh: { [weak self] in
                self?.newAPIViewModel.refreshNow()
            },
            onSubAPIRefresh: { [weak self] in
                self?.subAPIViewModel.refreshNow()
            }
        )
        let detailHostingView = NSHostingView(rootView: detailView)
        detailHostingView.frame = NSRect(x: 0, y: 0, width: IslandMetrics.width, height: currentDetailHeight)
        detailHostingView.wantsLayer = true
        detailHostingView.layer?.backgroundColor = NSColor.clear.cgColor
        detailWindow.contentView = detailHostingView
    }

    private func observeState() {
        overlayState.$isExpanded
            .removeDuplicates()
            .sink { [weak self] isExpanded in
                guard let self else {
                    return
                }
                self.setDetailVisible(isExpanded)
                self.refreshIslandVisibility(animated: true)
            }
            .store(in: &cancellables)

        viewModel.$snapshot
            .map(\.isRunning)
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.refreshIslandVisibility(animated: true)
            }
            .store(in: &cancellables)

        settings.$interfaceTheme
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.applyWindowAppearances()
            }
            .store(in: &cancellables)

        settings.$taskHistoryRange
            .combineLatest(settings.$showPeriodUsage)
            .sink { [weak self] _, _ in
                DispatchQueue.main.async {
                    self?.updateFrames()
                }
            }
            .store(in: &cancellables)

        viewModel.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.updateFrames()
                }
            }
            .store(in: &cancellables)

        remoteViewModel.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.updateFrames()
                }
            }
            .store(in: &cancellables)

        newAPIViewModel.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.updateFrames()
                }
            }
            .store(in: &cancellables)

        subAPIViewModel.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.updateFrames()
                }
            }
            .store(in: &cancellables)
    }

    private func observeScreenChanges() {
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                guard let self else {
                    return
                }
                self.updateFrames()
            }
            .store(in: &cancellables)
    }

    private func applyWindowAppearances() {
        let appearance = settings.interfaceTheme.nsAppearance
        window.appearance = appearance
        detailWindow.appearance = appearance
        settingsController.applyAppearance()
    }

    private func installEventMonitors() {
        let mouseMoveMask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]

        if let globalMouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseMoveMask, handler: { [weak self] _ in
            Task { @MainActor in
                self?.handlePointerMoved()
            }
        }) {
            eventMonitors.append(globalMouseMoveMonitor)
        }

        if let localMouseMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseMoveMask, handler: { [weak self] event in
            Task { @MainActor in
                self?.handlePointerMoved()
            }
            return event
        }) {
            eventMonitors.append(localMouseMoveMonitor)
        }

        if let globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            Task { @MainActor in
                self?.closeIfClickIsOutside()
            }
        }) {
            eventMonitors.append(globalMonitor)
        }

        if let localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown], handler: { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor in
                    self?.overlayState.isExpanded = false
                }
                return nil
            }
            if self?.shouldSuppressTextInputShortcut(event) == true {
                return nil
            }
            return event
        }) {
            eventMonitors.append(localKeyMonitor)
        }

        if let localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            Task { @MainActor in
                self?.closeIfClickIsOutside()
                self?.restorePanelOrdering()
            }
            return event
        }) {
            eventMonitors.append(localMouseMonitor)
        }
    }

    private func closeIfClickIsOutside() {
        let location = NSEvent.mouseLocation
        let isInsideOverlay = collapsedInteractionFrame.contains(location)
            || (overlayState.isExpanded && detailWindow.frame.contains(location))
        isPointerInsideRevealArea = pointerIsInsideTrackingArea(location)
        updateIslandMouseEventHandling(location: location)

        if isInsideOverlay {
            setIslandVisible(true, animated: true)
            return
        }

        if overlayState.isExpanded {
            overlayState.isExpanded = false
        }
        scheduleIslandHideIfIdle()
    }

    private func setDetailVisible(_ visible: Bool) {
        updateFrames()
        if visible {
            setIslandVisible(true, animated: true)
            detailVisibilityGeneration += 1
            if window.childWindows?.contains(detailWindow) != true {
                window.addChildWindow(detailWindow, ordered: .below)
            }
            if !detailWindow.isVisible {
                detailWindow.setFrame(detailVisibleFrame, display: false)
            }
            detailWindow.ignoresMouseEvents = false
            detailWindow.order(.below, relativeTo: window.windowNumber)
            window.orderFrontRegardless()
            overlayState.isDetailVisible = true
        } else {
            detailVisibilityGeneration += 1
            let generation = detailVisibilityGeneration
            overlayState.isDetailVisible = false
            detailWindow.ignoresMouseEvents = true

            DispatchQueue.main.asyncAfter(deadline: .now() + OverlayAnimation.detailDuration) { [weak self] in
                Task { @MainActor in
                    guard let self, generation == self.detailVisibilityGeneration, !self.overlayState.isExpanded else {
                        return
                    }
                    self.window.removeChildWindow(self.detailWindow)
                    self.detailWindow.orderOut(nil)
                    self.scheduleIslandHideIfIdle()
                }
            }
        }
    }

    private func restorePanelOrdering() {
        guard overlayState.isExpanded else {
            return
        }

        if window.childWindows?.contains(detailWindow) != true {
            window.addChildWindow(detailWindow, ordered: .below)
        }
        detailWindow.order(.below, relativeTo: window.windowNumber)
        window.orderFrontRegardless()
    }

    private func updateFrames() {
        updateFrameCache()

        window.setFrame(islandVisibleFrame, display: true, animate: false)
        window.contentView?.frame = NSRect(x: 0, y: 0, width: IslandMetrics.width, height: IslandMetrics.collapsedHeight)
        detailWindow.setFrame(detailVisibleFrame, display: true, animate: false)
        detailWindow.contentView?.frame = NSRect(x: 0, y: 0, width: IslandMetrics.width, height: currentDetailHeight)
    }

    private func updateFrameCache() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            return
        }

        let detailHeight = currentDetailHeight
        let x = screen.frame.midX - IslandMetrics.width / 2
        let islandY = screen.frame.maxY - IslandMetrics.collapsedHeight
        islandVisibleFrame = NSRect(x: x, y: islandY, width: IslandMetrics.width, height: IslandMetrics.collapsedHeight)
        detailVisibleFrame = NSRect(
            x: x,
            y: islandY - detailHeight + IslandMetrics.detailOverlap,
            width: IslandMetrics.width,
            height: detailHeight
        )
    }

    private var revealFrame: NSRect {
        let width = IslandMetrics.notchWidth + OverlayAnimation.revealHorizontalPadding * 2
        return NSRect(
            x: islandVisibleFrame.midX - width / 2,
            y: islandVisibleFrame.maxY - OverlayAnimation.revealHeight,
            width: width,
            height: OverlayAnimation.revealHeight
        )
    }

    private var collapsedInteractionFrame: NSRect {
        NSRect(
            x: islandVisibleFrame.midX - IslandMetrics.notchWidth / 2,
            y: islandVisibleFrame.minY,
            width: IslandMetrics.notchWidth,
            height: IslandMetrics.collapsedHeight
        )
    }

    private func pointerIsInsideTrackingArea(_ location: NSPoint) -> Bool {
        revealFrame.contains(location)
            || collapsedInteractionFrame.contains(location)
            || (overlayState.isExpanded && detailWindow.frame.contains(location))
    }

    private func updateIslandMouseEventHandling(location: NSPoint = NSEvent.mouseLocation) {
        window.ignoresMouseEvents = !(isIslandVisible && collapsedInteractionFrame.contains(location))
    }

    private var shouldKeepIslandVisible: Bool {
        viewModel.snapshot.isRunning || overlayState.isExpanded || isPointerInsideRevealArea
    }

    private func handlePointerMoved() {
        updateFrameCache()
        let location = NSEvent.mouseLocation
        let isInside = pointerIsInsideTrackingArea(location)
        updateIslandMouseEventHandling(location: location)

        guard isInside != isPointerInsideRevealArea else {
            return
        }

        isPointerInsideRevealArea = isInside
        if isInside {
            setIslandVisible(true, animated: true)
        } else {
            scheduleIslandHideIfIdle()
        }
    }

    private func refreshIslandVisibility(animated: Bool) {
        updateFrameCache()
        updateIslandMouseEventHandling()
        if shouldKeepIslandVisible {
            setIslandVisible(true, animated: animated)
        } else {
            scheduleIslandHideIfIdle(animated: animated)
        }
    }

    private func scheduleIslandHideIfIdle(animated: Bool = true) {
        pendingHideWorkItem?.cancel()

        guard !shouldKeepIslandVisible else {
            return
        }

        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, !self.shouldKeepIslandVisible else {
                    return
                }
                self.setIslandVisible(false, animated: animated)
            }
        }
        pendingHideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + OverlayAnimation.idleHideDelay, execute: workItem)
    }

    private func setIslandVisible(_ visible: Bool, animated: Bool) {
        pendingHideWorkItem?.cancel()
        pendingHideWorkItem = nil
        updateFrameCache()
        islandVisibilityGeneration += 1
        let generation = islandVisibilityGeneration

        if visible {
            isIslandVisible = true
            if !window.isVisible {
                overlayState.isIslandVisible = false
                window.setFrame(islandVisibleFrame, display: false)
                window.orderFrontRegardless()
                DispatchQueue.main.async { [weak self] in
                    guard let self, generation == self.islandVisibilityGeneration, self.isIslandVisible else {
                        return
                    }
                    self.overlayState.isIslandVisible = true
                }
            } else {
                overlayState.isIslandVisible = true
            }
            window.setFrame(islandVisibleFrame, display: true)
            updateIslandMouseEventHandling()
        } else {
            guard isIslandVisible || window.isVisible else {
                overlayState.isIslandVisible = false
                window.setFrame(islandVisibleFrame, display: false)
                window.ignoresMouseEvents = true
                return
            }

            isIslandVisible = false
            overlayState.isIslandVisible = false
            window.ignoresMouseEvents = true

            let delay = animated ? OverlayAnimation.islandDuration : 0
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                Task { @MainActor in
                    guard let self, generation == self.islandVisibilityGeneration, !self.isIslandVisible else {
                        return
                    }
                    self.window.orderOut(nil)
                }
            }
        }
    }

    private func showSettings() {
        overlayState.isExpanded = false
        settingsController.show()
    }

    private func shouldSuppressTextInputShortcut(_ event: NSEvent) -> Bool {
        guard NSApp.keyWindow?.firstResponder is NSTextView else {
            return false
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        return SettingsShortcutFilter.shouldSuppressTextInputKey(
            characters: event.characters,
            hasCommand: flags.contains(.command),
            hasControl: flags.contains(.control),
            hasOption: flags.contains(.option),
            hasShift: flags.contains(.shift)
        )
    }

    private var currentDetailHeight: CGFloat {
        let localHeight = IslandMetrics.detailHeight(
            taskRows: IslandMetrics.visibleTaskRows,
            showsPeriodUsage: settings.showPeriodUsage
        )
        let enabledExternalRows = [
            settings.remoteMonitorEnabled ? remoteViewModel.snapshot.accounts.count : nil,
            settings.newAPIMonitorEnabled ? newAPIViewModel.snapshot.accounts.count : nil,
            settings.subAPIMonitorEnabled ? subAPIViewModel.snapshot.accounts.count : nil
        ].compactMap { $0 }

        guard !enabledExternalRows.isEmpty else {
            return localHeight
        }
        let remoteRows = max(1, enabledExternalRows.max() ?? 1)
        return max(localHeight, IslandMetrics.remoteDetailHeight(accountRows: remoteRows))
    }
}

@MainActor
final class SettingsWindowController {
    private let settings: CodexNotchSettings
    private let remoteViewModel: RemoteMonitorViewModel
    private let newAPIViewModel: BalanceMonitorViewModel
    private let subAPIViewModel: BalanceMonitorViewModel
    private let onRefresh: () -> Void
    private var window: NSWindow?

    init(
        settings: CodexNotchSettings,
        remoteViewModel: RemoteMonitorViewModel,
        newAPIViewModel: BalanceMonitorViewModel,
        subAPIViewModel: BalanceMonitorViewModel,
        onRefresh: @escaping () -> Void
    ) {
        self.settings = settings
        self.remoteViewModel = remoteViewModel
        self.newAPIViewModel = newAPIViewModel
        self.subAPIViewModel = subAPIViewModel
        self.onRefresh = onRefresh
    }

    func show() {
        let window = window ?? makeWindow()
        self.window = window
        applyAppearance()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applyAppearance() {
        window?.appearance = settings.interfaceTheme.nsAppearance
    }

    private func makeWindow() -> NSWindow {
        let view = SettingsView(
            settings: settings,
            remoteViewModel: remoteViewModel,
            newAPIViewModel: newAPIViewModel,
            subAPIViewModel: subAPIViewModel,
            onRefresh: onRefresh
        )
        let hostingView = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 660),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "NotchAI 设置"
        window.contentView = hostingView
        window.appearance = settings.interfaceTheme.nsAppearance
        window.isReleasedWhenClosed = false
        return window
    }
}
