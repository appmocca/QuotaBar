import AppKit
import SwiftUI

final class NonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

enum PopoverDismissReason {
    case normal
    case relogin
    case contextMenu
}

@MainActor
final class StatusBarController: NSObject {
    private let store: QuotaStore
    private let updater: AutoUpdater
    private let uiState: PopoverUIState
    private let statusItem: NSStatusItem
    private let panel: NonActivatingPanel
    private let hostingView: FirstMouseHostingView<PopoverView>
    private let normalIcon: NSImage
    private let alertIcon: NSImage
    private let contextMenu = NSMenu()

    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var localeObserver: NSObjectProtocol?
    private var currentHeight: CGFloat = 560
    private var anchorTopY: CGFloat? = nil
    private let resizeCoordinator = PanelResizeCoordinator()
    private var isVisible = false
    private var visibilityGeneration: UInt64 = 0

    init(store: QuotaStore, updater: AutoUpdater) {
        self.store = store
        self.updater = updater
        self.uiState = PopoverUIState()
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.normalIcon = Self.makeTrayIcon(alert: false)
        self.alertIcon = Self.makeTrayIcon(alert: true)

        let rect = NSRect(x: 0, y: 0, width: 404, height: 560)
        self.panel = NonActivatingPanel(
            contentRect: rect,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )

        let placeholder = PopoverView(store: store, uiState: uiState)
        self.hostingView = FirstMouseHostingView(rootView: placeholder)

        super.init()

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true

        let fx = NSVisualEffectView(frame: rect)
        fx.material = .popover
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 18
        fx.layer?.cornerCurve = .continuous
        fx.layer?.masksToBounds = true
        fx.maskImage = Self.makeContinuousCornerMaskImage(cornerRadius: 18)
        fx.autoresizingMask = [.width, .height]

        hostingView.frame = fx.bounds
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.isOpaque = false
        hostingView.layer?.cornerRadius = 18
        hostingView.layer?.cornerCurve = .continuous
        hostingView.layer?.masksToBounds = true
        hostingView.autoresizingMask = [.width, .height]
        fx.addSubview(hostingView)
        panel.contentView = fx

        hostingView.rootView = PopoverView(
            store: store,
            uiState: uiState,
            maxContentHeight: 680,
            onHeightChange: { [weak self] h in
                self?.updatePanelHeight(h)
            },
            onRequestHide: { [weak self] reason in
                self?.hidePopover(reason: reason)
            }
        )

        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseUp])
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        }

        store.onUpdate = { [weak self] in
            self?.syncStatusBarUI()
        }
        store.onManualActivity = { [weak self] in
            self?.updater.recordUserActivity()
        }
        store.onCheckUpdateRequested = { [weak self] in
            self?.updater.checkForUpdates(manual: true)
        }
        store.onQuitRequested = {
            NSApp.terminate(nil)
        }
        updater.isPopoverVisible = { [weak self] in
            self?.isVisible ?? false
        }
        updater.onStatusNote = { [weak self] note in
            self?.store.updateNote = note
        }
        updater.langProvider = { [weak store] in
            store?.resolvedLang ?? L10n.detectSystemLang()
        }
        localeObserver = NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.store.objectWillChange.send()
                self.syncStatusBarUI()
            }
        }
        syncStatusBarUI()
    }

    deinit {
        if let m = globalClickMonitor {
            NSEvent.removeMonitor(m)
        }
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
        }
        if let obs = localeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        updater.recordUserActivity()
        guard let event = NSApp.currentEvent else {
            togglePopover()
            return
        }
        let isRight = event.type == .rightMouseUp || event.modifierFlags.contains(.control)
        if isRight {
            hidePopover(reason: .contextMenu)
            rebuildContextMenu()
            statusItem.menu = contextMenu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            togglePopover()
        }
    }

    private func togglePopover() {
        if isVisible {
            hidePopover(reason: .normal)
        } else {
            showPopover()
        }
    }

    private func maxAvailableHeight(btnRectOnScreen: NSRect?, screen: NSScreen?) -> CGFloat {
        guard let screen = screen else { return 680 }
        let topAnchor = btnRectOnScreen.map { $0.minY - 6 } ?? (screen.visibleFrame.maxY - 6)
        return max(300, floor(topAnchor - screen.visibleFrame.minY - 8))
    }

    private func showPopover() {
        guard let button = statusItem.button,
              let btnWindow = button.window else { return }

        visibilityGeneration &+= 1
        let gen = visibilityGeneration
        uiState.resetTransient()

        let btnRectOnScreen = btnWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = btnWindow.screen ?? NSScreen.main
        let maxH = maxAvailableHeight(btnRectOnScreen: btnRectOnScreen, screen: screen)

        hostingView.rootView = PopoverView(
            store: store,
            uiState: uiState,
            maxContentHeight: maxH,
            onHeightChange: { [weak self] h in
                self?.updatePanelHeight(h)
            },
            onRequestHide: { [weak self] reason in
                self?.hidePopover(reason: reason)
            }
        )
        hostingView.layoutSubtreeIfNeeded()

        let panelW: CGFloat = 404
        let fitH = hostingView.fittingSize.height
        let targetH = max(300, min(maxH, fitH > 120 ? ceil(fitH) : currentHeight))
        currentHeight = targetH

        var originX = btnRectOnScreen.midX - panelW / 2
        let topY = btnRectOnScreen.minY - 6
        anchorTopY = topY
        let originY = topY - targetH

        if let visible = screen?.visibleFrame {
            let minX = visible.minX + 8
            let maxX = visible.maxX - panelW - 8
            if maxX >= minX {
                originX = max(minX, min(originX, maxX))
            }
        }

        panel.setFrame(NSRect(x: originX, y: originY, width: panelW, height: targetH), display: true)
        resizeCoordinator.attach(panel: panel, hostingView: hostingView, anchorTopY: topY, maxContentHeight: maxH)
        panel.invalidateShadow()
        panel.ignoresMouseEvents = false
        if !isVisible {
            panel.alphaValue = 0
        }
        panel.orderFrontRegardless()
        panel.makeKey()
        isVisible = true

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.01 : 0.16
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)
            panel.animator().alphaValue = 1
        }

        installMonitors()
        _ = gen
    }

    private func hidePopover(reason: PopoverDismissReason) {
        guard isVisible else { return }
        isVisible = false
        visibilityGeneration &+= 1
        let gen = visibilityGeneration
        removeMonitors()
        uiState.resetTransient()

        let finalize: () -> Void = { [weak self] in
            guard let self = self, self.visibilityGeneration == gen else { return }
            self.panel.orderOut(nil)
            self.panel.ignoresMouseEvents = false
            if reason == .normal {
                self.updater.installStagedUpdateIfReady()
            }
        }

        panel.ignoresMouseEvents = true
        if reason == .relogin || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.alphaValue = 0
            finalize()
            return
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.10
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in
                finalize()
            }
        })
    }

    /// Top-anchored synchronous resize driven 1:1 by `DrawerMotionController` ticks (zero upward bounce).
    private func updatePanelHeight(_ newHeight: CGFloat) {
        let screen = panel.screen ?? NSScreen.main
        let btnRect = statusItem.button.flatMap { btn in
            btn.window?.convertToScreen(btn.convert(btn.bounds, to: nil))
        }
        let maxH = maxAvailableHeight(btnRectOnScreen: btnRect, screen: screen)
        resizeCoordinator.maxContentHeight = maxH
        resizeCoordinator.anchorTopY = anchorTopY ?? panel.frame.maxY
        resizeCoordinator.applyHeight(newHeight)
        currentHeight = resizeCoordinator.currentHeight
    }

    private func installMonitors() {
        removeMonitors()
        let activeGen = visibilityGeneration
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            let mouseLoc = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                guard let self = self, self.isVisible, self.visibilityGeneration == activeGen else { return }
                if let btn = self.statusItem.button, let btnWin = btn.window {
                    let btnRect = btnWin.convertToScreen(btn.convert(btn.bounds, to: nil))
                    if btnRect.contains(mouseLoc) {
                        return
                    }
                }
                if !self.panel.frame.contains(mouseLoc) {
                    self.hidePopover(reason: .normal)
                }
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard let self = self else { return ev }
            if self.handleKeyDown(keyCode: ev.keyCode) {
                return nil
            }
            return ev
        }
    }

    /// Production Escape priority chain: dropdown -> settings -> selectedDay -> hidePopover.
    @discardableResult
    func handleKeyDown(keyCode: UInt16) -> Bool {
        Self.handleEscapeChain(keyCode: keyCode, uiState: uiState) { [weak self] in
            self?.hidePopover(reason: .normal)
        }
    }

    @discardableResult
    static func handleEscapeChain(keyCode: UInt16, uiState: PopoverUIState, onHidePopover: () -> Void) -> Bool {
        guard keyCode == 53 else { return false }
        if uiState.isPinMenuOpen {
            withAnimation(.easeOut(duration: 0.12)) {
                uiState.isPinMenuOpen = false
            }
        } else if uiState.isSettingsOpen {
            uiState.closeSettings()
        } else if uiState.selectedDayKey != nil {
            withAnimation(.easeOut(duration: 0.13)) {
                uiState.clearSelectedDay()
            }
        } else {
            onHidePopover()
        }
        return true
    }

    private func removeMonitors() {
        if let m = globalClickMonitor {
            NSEvent.removeMonitor(m)
            globalClickMonitor = nil
        }
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
    }

    static func computeMenuBarSummary(payload p: AppPayload, settings: AppSettings = AppSettings()) -> (hasAlert: Bool, title: String, tooltip: String) {
        let quotas = QuotaStore.visibleQuotas(from: p.quotas, settings: settings)
        let threshold = settings.alertThreshold
        let hasAlert = quotas.contains {
            $0.status == "auth_required" || (threshold > 0 && ($0.maxPercent ?? 0) >= Double(threshold))
        }

        let mode = p.displayMode
        let viewMode = settings.quotaViewMode
        var title = ""
        if mode == "icon_only" {
            title = ""
        } else if mode.hasPrefix("pin:"),
                  let pinned = quotas.first(where: { $0.id == String(mode.dropFirst(4)) }) {
            if pinned.status == "ok", let pct = pinned.primaryPercent {
                title = " \(pinned.shortTag) \(Formatters.quotaPercentInt(pct, mode: viewMode))"
            } else if pinned.status == "auth_required" {
                title = " \(pinned.shortTag) !"
            } else {
                title = " \(pinned.shortTag) —"
            }
        } else {
            if let worst = quotas
                .filter({ $0.status == "ok" && $0.maxPercent != nil })
                .max(by: { ($0.maxPercent ?? 0) < ($1.maxPercent ?? 0) }),
               let pct = worst.maxPercent {
                title = " \(worst.shortTag) \(Formatters.quotaPercentInt(pct, mode: viewMode))"
            }
        }

        let lang = L10n.resolve(settings.language)
        let lines: [String] = quotas.compactMap { q in
            let pName = L10n.providerName(id: q.id, fallback: q.name, lang: lang)
            if q.status == "ok" && !q.windows.isEmpty {
                let ws = q.windows.map {
                    let wLabel = L10n.windowShortLabel(key: $0.key, fallback: $0.label, lang: lang)
                    let pctText = Formatters.quotaPercentInt($0.usedPercent, mode: viewMode)
                    if viewMode == .remaining {
                        return lang == .en ? "\(wLabel) \(pctText) left" : "\(wLabel) 剩 \(pctText)"
                    }
                    return "\(wLabel) \(pctText)"
                }.joined(separator: " · ")
                return "\(pName)  \(ws)"
            }
            if q.status == "auth_required" {
                return "\(pName)  \(L10n.tr(lang, zh: "登录已失效", en: "Session expired"))"
            }
            return nil
        }
        let tooltip = lines.isEmpty ? "QuotaBar" : lines.joined(separator: "\n")
        return (hasAlert, title, tooltip)
    }

    private func syncStatusBarUI() {
        guard let button = statusItem.button else { return }
        let summary = Self.computeMenuBarSummary(payload: store.payload, settings: store.settings)
        button.image = summary.hasAlert ? alertIcon : normalIcon
        button.title = summary.title
        button.toolTip = summary.tooltip
    }

    static func buildContextMenu(
        store: QuotaStore,
        updater: AutoUpdater,
        target: AnyObject? = nil,
        refreshAction: Selector? = nil,
        settingsAction: Selector? = nil,
        updateAction: Selector? = nil,
        modeAction: Selector? = nil,
        autostartAction: Selector? = nil,
        quitAction: Selector? = nil
    ) -> NSMenu {
        let menu = NSMenu()
        let mode = store.payload.displayMode
        let lang = store.resolvedLang

        let refreshItem = NSMenuItem(
            title: L10n.tr(lang, zh: "立即刷新", en: "Refresh Now"),
            action: refreshAction,
            keyEquivalent: "r"
        )
        refreshItem.target = target
        menu.addItem(refreshItem)

        let settingsItem = NSMenuItem(
            title: L10n.tr(lang, zh: "偏好设置…", en: "Preferences…"),
            action: settingsAction,
            keyEquivalent: ","
        )
        settingsItem.target = target
        menu.addItem(settingsItem)

        let updateTitle = store.updateNote != nil
            ? (store.updateNote!)
            : L10n.tr(lang, zh: "检查更新（v\(updater.currentVersionString)）", en: "Check for Updates (v\(updater.currentVersionString))")
        let updateItem = NSMenuItem(
            title: updateTitle,
            action: updateAction,
            keyEquivalent: ""
        )
        updateItem.target = target
        menu.addItem(updateItem)
        menu.addItem(.separator())

        let autoItem = NSMenuItem(
            title: L10n.tr(lang, zh: "顶栏 · 自动（最紧迫）", en: "Menu Bar · Auto (Most Urgent)"),
            action: modeAction,
            keyEquivalent: ""
        )
        autoItem.target = target
        autoItem.representedObject = "auto"
        autoItem.state = (mode == "auto") ? .on : .off
        menu.addItem(autoItem)

        let iconItem = NSMenuItem(
            title: L10n.tr(lang, zh: "顶栏 · 仅图标", en: "Menu Bar · Icon Only"),
            action: modeAction,
            keyEquivalent: ""
        )
        iconItem.target = target
        iconItem.representedObject = "icon_only"
        iconItem.state = (mode == "icon_only") ? .on : .off
        menu.addItem(iconItem)

        let availablePins = store.orderedCatalogQuotas.filter { !$0.isHidden }
        if !availablePins.isEmpty {
            menu.addItem(.separator())
            for item in availablePins {
                let key = "pin:\(item.id)"
                let prefix = L10n.tr(lang, zh: "常驻 · ", en: "Pin · ")
                let mi = NSMenuItem(title: "\(prefix)\(item.label)", action: modeAction, keyEquivalent: "")
                mi.target = target
                mi.representedObject = key
                mi.state = (mode == key) ? .on : .off
                menu.addItem(mi)
            }
        }

        menu.addItem(.separator())

        let autoStart = NSMenuItem(
            title: L10n.tr(lang, zh: "开机自动启动", en: "Launch at Login"),
            action: autostartAction,
            keyEquivalent: ""
        )
        autoStart.target = target
        autoStart.state = store.isAutostartEnabled ? .on : .off
        menu.addItem(autoStart)

        let quitItem = NSMenuItem(
            title: L10n.tr(lang, zh: "退出 QuotaBar", en: "Quit QuotaBar"),
            action: quitAction,
            keyEquivalent: "q"
        )
        quitItem.target = target
        menu.addItem(quitItem)
        return menu
    }

    private func rebuildContextMenu() {
        contextMenu.removeAllItems()
        let built = Self.buildContextMenu(
            store: store,
            updater: updater,
            target: self,
            refreshAction: #selector(menuRefresh),
            settingsAction: #selector(menuOpenSettings),
            updateAction: #selector(menuCheckUpdate),
            modeAction: #selector(menuSetMode(_:)),
            autostartAction: #selector(menuToggleAutostart),
            quitAction: #selector(menuQuit)
        )
        for item in built.items {
            built.removeItem(item)
            contextMenu.addItem(item)
        }
    }

    @objc private func menuRefresh() {
        store.refreshAll(manual: true)
    }

    @objc private func menuOpenSettings() {
        if !isVisible {
            showPopover()
        }
        uiState.openSettings()
    }

    @objc private func menuCheckUpdate() {
        updater.checkForUpdates(manual: true)
    }

    @objc private func menuSetMode(_ sender: NSMenuItem) {
        if let mode = sender.representedObject as? String {
            store.setDisplayMode(mode)
        }
    }

    @objc private func menuToggleAutostart() {
        store.toggleAutostart()
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }

    /// Continuous squircle mask image for NSVisualEffectView (.behindWindow) so WindowServer
    /// clips behind-window CABackdropLayer and window shadow cleanly with zero square corner bleed.
    static func makeContinuousCornerMaskImage(cornerRadius: CGFloat = 18) -> NSImage {
        let ptSide: CGFloat = 60
        let pxSide = 120
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxSide,
            pixelsHigh: pxSide,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return NSImage(size: NSSize(width: ptSide, height: ptSide))
        }
        rep.size = NSSize(width: ptSide, height: ptSide)

        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            let cg = ctx.cgContext
            cg.clear(CGRect(x: 0, y: 0, width: ptSide, height: ptSide))
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .path(in: CGRect(x: 0, y: 0, width: ptSide, height: ptSide))
            cg.addPath(shape.cgPath)
            cg.setFillColor(NSColor.black.cgColor)
            cg.fillPath()
            ctx.flushGraphics()
        }
        NSGraphicsContext.restoreGraphicsState()

        let img = NSImage(size: NSSize(width: ptSide, height: ptSide))
        img.addRepresentation(rep)
        let cap: CGFloat = 28 // > 1.5287 * 18pt to preserve exact continuous squircle corners
        img.capInsets = NSEdgeInsets(top: cap, left: cap, bottom: cap, right: cap)
        img.resizingMode = .stretch
        return img
    }

    /// Vector monochrome template menu bar icon (18x18pt @2x Retina).
    static func makeTrayIcon(alert: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setStroke()
            NSColor.black.setFill()

            let boxRect = rect.insetBy(dx: 2.25, dy: 2.25)
            let boxPath = NSBezierPath(roundedRect: boxRect, xRadius: 3.8, yRadius: 3.8)
            boxPath.lineWidth = 1.25
            boxPath.stroke()

            let barW: CGFloat = 1.85
            let specs: [(CGFloat, CGFloat)] = [
                (5.9, 5.2),
                (9.0, 8.2),
                (12.1, 6.4),
            ]
            for (cx, h) in specs {
                let bRect = NSRect(x: cx - barW / 2, y: 4.8, width: barW, height: h)
                let bp = NSBezierPath(roundedRect: bRect, xRadius: barW / 2, yRadius: barW / 2)
                bp.fill()
            }

            // Concentric cutout + solid dot in top-right corner for unmistakable alert readability.
            if alert {
                let center = CGPoint(x: 14.3, y: 14.3)
                let cutR: CGFloat = 3.6
                let dotR: CGFloat = 2.2
                NSGraphicsContext.current?.cgContext.setBlendMode(.clear)
                NSBezierPath(ovalIn: NSRect(x: center.x - cutR, y: center.y - cutR, width: cutR * 2, height: cutR * 2)).fill()
                NSGraphicsContext.current?.cgContext.setBlendMode(.normal)
                NSBezierPath(ovalIn: NSRect(x: center.x - dotR, y: center.y - dotR, width: dotR * 2, height: dotR * 2)).fill()
            }

            return true
        }
        img.isTemplate = true
        return img
    }
}
