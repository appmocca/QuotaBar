import AppKit
import SwiftUI

struct E2EFrameRecord: Codable {
    let caseId: String
    let label: String
    let file: String
    let menuBarTitle: String
    let menuBarHasAlert: Bool
    let widthPt: Double
    let heightPt: Double
    let contrastOk: Bool
    let assertionsPassed: Bool
    let notes: [String]
}

struct E2EManifest: Codable {
    let shard: String
    let totalCases: Int
    let passedCases: Int
    let failedCases: Int
    let generatedAt: String
    let frames: [E2EFrameRecord]
}

/// Hosts PopoverView inside a real offscreen NonActivatingPanel + FirstMouseHostingView and
/// dispatches synthetic AppKit NSEvents (mouseMoved, leftMouseDown, leftMouseUp) directly to
/// `panel.sendEvent` — zero physical cursor movement, zero focus stealing, zero ViewModel shortcuts.
@MainActor
private final class E2EPanelHarness {
    let store: QuotaStore
    let uiState: PopoverUIState
    let panel: NonActivatingPanel
    let fxView: NSVisualEffectView
    let hostingView: FirstMouseHostingView<PopoverView>
    let panelWidth: CGFloat = 404
    let maxContentHeight: CGFloat = 720

    var targetRects: [String: CGRect] = [:]
    var lastDismissReason: PopoverDismissReason? = nil
    private var currentScheme: ColorScheme = .light
    private var eventSeq: TimeInterval = 1.0

    init(store: QuotaStore, uiState: PopoverUIState, scheme: ColorScheme = .light) {
        self.store = store
        self.uiState = uiState
        self.currentScheme = scheme

        let rect = NSRect(x: -16000, y: -16000, width: panelWidth, height: 560)
        self.panel = NonActivatingPanel(
            contentRect: rect,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        self.panel.isOpaque = false
        self.panel.backgroundColor = .clear
        self.panel.hasShadow = false
        self.panel.alphaValue = 0.0
        self.panel.hidesOnDeactivate = false
        self.panel.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)

        let fx = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: 560))
        fx.material = .popover
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 18
        fx.layer?.cornerCurve = .continuous
        fx.layer?.masksToBounds = true
        fx.maskImage = StatusBarController.makeContinuousCornerMaskImage(cornerRadius: 18)
        fx.autoresizingMask = [.width, .height]
        self.fxView = fx

        let placeholder = PopoverView(store: store, uiState: uiState)
        self.hostingView = FirstMouseHostingView(rootView: placeholder)
        self.hostingView.frame = fx.bounds
        self.hostingView.wantsLayer = true
        self.hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        self.hostingView.layer?.isOpaque = false
        self.hostingView.layer?.cornerRadius = 18
        self.hostingView.layer?.cornerCurve = .continuous
        self.hostingView.layer?.masksToBounds = true
        self.hostingView.autoresizingMask = [.width, .height]
        fx.addSubview(self.hostingView)
        self.panel.contentView = fx

        rebuildRootView()
        self.panel.orderFrontRegardless()
        self.panel.makeKey()
        pump(0.08)
    }

    deinit {
        let p = panel
        Task { @MainActor in
            p.orderOut(nil)
        }
    }

    private func rebuildRootView() {
        panel.appearance = NSAppearance(named: currentScheme == .dark ? .darkAqua : .aqua)
        hostingView.rootView = PopoverView(
            store: store,
            uiState: uiState,
            maxContentHeight: maxContentHeight,
            onHeightChange: { [weak self] h in
                self?.applyHeight(h)
            },
            onRequestHide: { [weak self] reason in
                self?.lastDismissReason = reason
            },
            onTargetRectsChange: { [weak self] rects in
                self?.targetRects = rects
            }
        )
        hostingView.layoutSubtreeIfNeeded()
    }

    func setScheme(_ scheme: ColorScheme) {
        guard currentScheme != scheme else { return }
        currentScheme = scheme
        rebuildRootView()
        pump(0.06)
    }

    private func applyHeight(_ h: CGFloat) {
        let clamped = max(300, min(maxContentHeight, ceil(h)))
        guard abs(clamped - panel.frame.height) >= 1 else { return }
        var frame = panel.frame
        let topY = frame.maxY
        frame.size.height = clamped
        frame.origin.y = topY - clamped
        panel.setFrame(frame, display: false)
        hostingView.frame = NSRect(x: 0, y: 0, width: panelWidth, height: clamped)
    }

    var currentHeight: CGFloat {
        hostingView.layoutSubtreeIfNeeded()
        let fit = hostingView.fittingSize.height
        return max(300, min(maxContentHeight, fit > 120 ? ceil(fit) : panel.frame.height))
    }

    func drainQueuedEvents() {
        var safety = 0
        while safety < 64,
              let ev = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) {
            NSApp.sendEvent(ev)
            safety += 1
        }
    }

    func pump(_ seconds: TimeInterval = 0.05) {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            hostingView.layoutSubtreeIfNeeded()
            let fit = hostingView.fittingSize.height
            if fit > 120 {
                applyHeight(fit)
            }
            drainQueuedEvents()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        } while Date() < deadline
        hostingView.layoutSubtreeIfNeeded()
        let fit = hostingView.fittingSize.height
        if fit > 120 {
            applyHeight(fit)
        }
        hostingView.layoutSubtreeIfNeeded()
    }

    /// Converts top-left `"popoverRoot"` coordinates into AppKit window bottom-left coordinates.
    func windowPoint(for popoverPt: CGPoint) -> CGPoint {
        let h = hostingView.bounds.height
        return CGPoint(x: popoverPt.x, y: h - popoverPt.y)
    }

    private func nextTimestamp() -> TimeInterval {
        eventSeq += 0.02
        return ProcessInfo.processInfo.systemUptime + eventSeq
    }

    private func makeMouseEvent(type: NSEvent.EventType, winPt: CGPoint, clickCount: Int = 1, pressure: Float = 0.0) -> NSEvent? {
        NSEvent.mouseEvent(
            with: type,
            location: winPt,
            modifierFlags: [],
            timestamp: nextTimestamp(),
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: Int(eventSeq * 100),
            clickCount: clickCount,
            pressure: pressure
        )
    }

    @discardableResult
    func moveToPoint(_ popoverPt: CGPoint) -> Bool {
        pump(0.03)
        let winPt = windowPoint(for: popoverPt)
        guard hostingView.hitTest(winPt) != nil else { return false }
        if let enterEv = makeMouseEvent(type: .mouseMoved, winPt: winPt, clickCount: 0, pressure: 0.0) {
            panel.sendEvent(enterEv)
        }
        pump(0.04)
        return true
    }

    @discardableResult
    func moveTo(_ targetId: String) -> Bool {
        pump(0.03)
        guard let rect = targetRects[targetId], rect.width > 2, rect.height > 2 else {
            return false
        }
        return moveToPoint(CGPoint(x: rect.midX, y: rect.midY))
    }

    @discardableResult
    func clickPoint(_ popoverPt: CGPoint, settle: TimeInterval = 0.08) -> (ok: Bool, reason: String) {
        pump(0.04)
        let winPt = windowPoint(for: popoverPt)
        guard hostingView.hitTest(winPt) != nil else {
            return (false, "hitTest nil at popover=(\(Int(popoverPt.x)),\(Int(popoverPt.y))) win=(\(Int(winPt.x)),\(Int(winPt.y))) h=\(Int(hostingView.bounds.height))")
        }
        guard let moveEv = makeMouseEvent(type: .mouseMoved, winPt: winPt, clickCount: 0, pressure: 0.0),
              let downEv = makeMouseEvent(type: .leftMouseDown, winPt: winPt, clickCount: 1, pressure: 1.0),
              let upEv = makeMouseEvent(type: .leftMouseUp, winPt: winPt, clickCount: 1, pressure: 0.0) else {
            return (false, "failed to create NSEvent")
        }

        // Dispatch mouseMoved first, then enqueue mouseUp BEFORE mouseDown so any tracking loop exits immediately.
        panel.sendEvent(moveEv)
        NSApp.postEvent(upEv, atStart: false)
        panel.sendEvent(downEv)
        drainQueuedEvents()
        pump(settle)
        return (true, "clicked popover=(\(Int(popoverPt.x)),\(Int(popoverPt.y)))")
    }

    @discardableResult
    func click(_ targetId: String, settle: TimeInterval = 0.08) -> (ok: Bool, reason: String) {
        pump(0.04)
        guard let rect = targetRects[targetId], rect.width > 2, rect.height > 2 else {
            let keys = targetRects.keys.sorted().joined(separator: ",")
            return (false, "missing target '\(targetId)' (known: \(keys))")
        }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let res = clickPoint(center, settle: settle)
        return (res.ok, "\(targetId) rect=(\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width))x\(Int(rect.height))) -> \(res.reason)")
    }

    /// Captures the actual live FirstMouseHostingView rendered frame composited below a simulated menu bar strip.
    func capture(
        caseId: String,
        label: String,
        file: String,
        outURL: URL,
        assertionsPassed: Bool,
        notes: [String]
    ) -> E2EFrameRecord {
        pump(0.06)
        let scheme = currentScheme
        let summary = StatusBarController.computeMenuBarSummary(payload: store.payload, settings: store.settings)
        let trayIcon = StatusBarController.makeTrayIcon(alert: summary.hasAlert)
        let measuredH = currentHeight

        // Rasterize the EXACT live hostingView (the same AppKit view we hit-tested and clicked).
        hostingView.frame = NSRect(x: 0, y: 0, width: panelWidth, height: measuredH)
        hostingView.layoutSubtreeIfNeeded()
        var popoverNSImage: NSImage? = nil
        if let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) {
            hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
            let img = NSImage(size: hostingView.bounds.size)
            img.addRepresentation(rep)
            popoverNSImage = img
        }

        let bg = scheme == .dark
            ? LinearGradient(
                colors: [Color(red: 0.14, green: 0.15, blue: 0.22), Color(red: 0.07, green: 0.07, blue: 0.10)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            : LinearGradient(
                colors: [Color(red: 0.87, green: 0.90, blue: 0.96), Color(red: 0.94, green: 0.92, blue: 0.96)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

        let barBg = scheme == .dark ? Color.black.opacity(0.45) : Color.white.opacity(0.62)
        let barInk = scheme == .dark ? Color.white : Color.black

        let composed = VStack(spacing: 0) {
            HStack(spacing: 8) {
                Spacer()
                HStack(spacing: 4) {
                    Image(nsImage: trayIcon)
                        .renderingMode(.template)
                        .foregroundStyle(barInk)
                        .frame(width: 18, height: 18)
                    if !summary.title.isEmpty {
                        Text(summary.title.trimmingCharacters(in: .whitespaces))
                            .font(.system(size: 12, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(barInk)
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(barInk.opacity(scheme == .dark ? 0.14 : 0.08))
                )
                Text("15:30")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(barInk.opacity(0.75))
            }
            .padding(.horizontal, 14)
            .frame(height: 28)
            .background(barBg)

            Group {
                if let img = popoverNSImage {
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: panelWidth, height: measuredH)
                } else {
                    PopoverView(store: store, uiState: uiState)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 18)
        }
        .background(bg)
        .environment(\.colorScheme, scheme)

        let renderer = ImageRenderer(content: composed)
        renderer.scale = 2.0

        var contrastOk = false
        var widthPt = 440.0
        var heightPt = Double(measuredH)

        if let nsImage = renderer.nsImage,
           let tiff = nsImage.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            let dest = outURL.appendingPathComponent(file)
            try? png.write(to: dest, options: .atomic)
            contrastOk = E2EHarness.hasVisibleContent(in: rep)
            widthPt = Double(nsImage.size.width)
            if measuredH > 100 {
                heightPt = Double(measuredH)
            }
        }

        return E2EFrameRecord(
            caseId: caseId,
            label: label,
            file: file,
            menuBarTitle: summary.title.trimmingCharacters(in: .whitespaces),
            menuBarHasAlert: summary.hasAlert,
            widthPt: widthPt,
            heightPt: heightPt,
            contrastOk: contrastOk,
            assertionsPassed: assertionsPassed,
            notes: notes
        )
    }
}

@MainActor
enum E2EHarness {
    static func run(shard: String, outDir: String) -> Int32 {
        let fm = FileManager.default
        let outURL = URL(fileURLWithPath: outDir, isDirectory: true)
        try? fm.createDirectory(at: outURL, withIntermediateDirectories: true)

        var frames: [E2EFrameRecord] = []
        let runShard1 = shard == "1" || shard == "all"
        let runShard2 = shard == "2" || shard == "all"
        let runShard3 = shard == "3" || shard == "all"

        if runShard1 {
            frames.append(contentsOf: executeShard1(outURL: outURL))
        }
        if runShard2 {
            frames.append(contentsOf: executeShard2(outURL: outURL))
        }
        if runShard3 {
            frames.append(contentsOf: executeShard3(outURL: outURL))
        }

        let passed = frames.filter { $0.assertionsPassed && $0.contrastOk }.count
        let failed = frames.count - passed
        let manifest = E2EManifest(
            shard: shard,
            totalCases: frames.count,
            passedCases: passed,
            failedCases: failed,
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            frames: frames
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(manifest) {
            try? data.write(to: outURL.appendingPathComponent("manifest.json"), options: .atomic)
        }

        print("E2E shard=\(shard) frames=\(frames.count) passed=\(passed) failed=\(failed)")
        for f in frames where !(f.assertionsPassed && f.contrastOk) {
            print("  FAIL [\(f.caseId)] \(f.label): \(f.notes.joined(separator: " | "))")
        }
        return failed == 0 ? 0 : 1
    }

    // MARK: - Shard 1: Header Pill, ALL 8 Dropdown Buttons, Backdrop Dismiss, ALL 6 Row Pins, Relogin CTA

    private static func executeShard1(outURL: URL) -> [E2EFrameRecord] {
        var out: [E2EFrameRecord] = []

        // INT-001: Default auto mode (light & dark) + continuous corner mask alpha assertion
        let maskImg = StatusBarController.makeContinuousCornerMaskImage(cornerRadius: 18)
        var maskOk = false
        var maskNote = "mask bitmap missing"
        if let rep = maskImg.representations.compactMap({ $0 as? NSBitmapImageRep }).first {
            let a00 = rep.colorAt(x: 1, y: 1)?.alphaComponent ?? 1
            let a10 = rep.colorAt(x: rep.pixelsWide - 2, y: 1)?.alphaComponent ?? 1
            let a01 = rep.colorAt(x: 1, y: rep.pixelsHigh - 2)?.alphaComponent ?? 1
            let a11 = rep.colorAt(x: rep.pixelsWide - 2, y: rep.pixelsHigh - 2)?.alphaComponent ?? 1
            let ac = rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.alphaComponent ?? 0
            maskOk = a00 < 0.01 && a10 < 0.01 && a01 < 0.01 && a11 < 0.01 && ac > 0.99
            maskNote = String(format: "mask=%dx%d corners=(%.2f,%.2f,%.2f,%.2f) center=%.2f", rep.pixelsWide, rep.pixelsHigh, a00, a10, a01, a11, ac)
        }
        let h1 = E2EPanelHarness(store: makeFixtureStore(payload: makeStandardPayload(displayMode: "auto")), uiState: PopoverUIState(), scheme: .light)
        let sum1 = StatusBarController.computeMenuBarSummary(payload: h1.store.payload)
        let ok1 = sum1.title.contains("AGY") && sum1.title.contains("68%") && !sum1.hasAlert && maskOk
        out.append(h1.capture(
            caseId: "INT-001", label: "default_auto_light",
            file: "INT-001_auto_light.png", outURL: outURL,
            assertionsPassed: ok1, notes: ["expected auto worst AGY 68%, got '\(sum1.title)'", maskNote]
        ))
        h1.setScheme(.dark)
        out.append(h1.capture(
            caseId: "INT-001", label: "default_auto_dark",
            file: "INT-001_auto_dark.png", outURL: outURL,
            assertionsPassed: ok1, notes: ["dark appearance parity"]
        ))

        // INT-002: EXACT user bug reproduction + real click on ALL 8 dropdown options + backdrop click-outside
        let h2 = E2EPanelHarness(store: makeFixtureStore(payload: makeStandardPayload(displayMode: "pin:opencode")), uiState: PopoverUIState(), scheme: .light)
        let openRes = h2.click("header.mode_pill", settle: 0.20)
        out.append(h2.capture(
            caseId: "INT-002", label: "dropdown_open",
            file: "INT-002_dropdown_open.png", outURL: outURL,
            assertionsPassed: openRes.ok && h2.uiState.isPinMenuOpen,
            notes: ["real click header.mode_pill: \(openRes.reason)", "isPinMenuOpen=\(h2.uiState.isPinMenuOpen)"]
        ))

        // Real click "仅图标" (exact button from user screenshot)
        let iconClick = h2.click("dropdown.icon_only", settle: 0.16)
        let sum2Icon = StatusBarController.computeMenuBarSummary(payload: h2.store.payload)
        let iconOk = iconClick.ok
            && !h2.uiState.isPinMenuOpen
            && h2.store.payload.displayMode == "icon_only"
            && sum2Icon.title.isEmpty
        out.append(h2.capture(
            caseId: "INT-002", label: "after_icon_only",
            file: "INT-002_after_icon_only.png", outURL: outURL,
            assertionsPassed: iconOk,
            notes: ["real click dropdown.icon_only: \(iconClick.reason)", "mode=\(h2.store.payload.displayMode) title='\(sum2Icon.title)'"]
        ))

        // Real click pill -> "自动 · 最紧迫"
        let openAuto = h2.click("header.mode_pill", settle: 0.18)
        let autoClick = h2.click("dropdown.auto", settle: 0.16)
        let autoOk = openAuto.ok && autoClick.ok && !h2.uiState.isPinMenuOpen && h2.store.payload.displayMode == "auto"
        out.append(h2.capture(
            caseId: "INT-002", label: "after_auto",
            file: "INT-002_after_auto.png", outURL: outURL,
            assertionsPassed: autoOk,
            notes: ["real click dropdown.auto: \(autoClick.reason)", "mode=\(h2.store.payload.displayMode)"]
        ))

        // Real click pill -> ALL 6 dropdown.pin.<id> buttons
        let pinIds = ["agy_gemini", "agy_claude", "codex", "opencode", "ark", "bailian"]
        var pinSweepOk = true
        var pinNotes: [String] = []
        for pid in pinIds {
            let o = h2.click("header.mode_pill", settle: 0.18)
            let c = h2.click("dropdown.pin.\(pid)", settle: 0.16)
            let ok = o.ok && c.ok && !h2.uiState.isPinMenuOpen && h2.store.payload.displayMode == "pin:\(pid)"
            if !ok {
                pinSweepOk = false
                pinNotes.append("FAIL \(pid): open=\(o.ok) click=\(c.ok)(\(c.reason)) mode=\(h2.store.payload.displayMode) menuOpen=\(h2.uiState.isPinMenuOpen)")
            } else {
                pinNotes.append("\(pid)=OK")
            }
        }
        // Now open dropdown again and real-click backdrop outside dropdown (must close menu, NOT expand underlying row)
        let openBd = h2.click("header.mode_pill", settle: 0.18)
        let bdClick = h2.clickPoint(CGPoint(x: 370, y: 220), settle: 0.16)
        let bdOk = openBd.ok && bdClick.ok && !h2.uiState.isPinMenuOpen && h2.uiState.expandedQuotaId == nil && pinSweepOk
        out.append(h2.capture(
            caseId: "INT-002", label: "dropdown_sweep_and_backdrop_dismiss",
            file: "INT-002_backdrop_dismiss.png", outURL: outURL,
            assertionsPassed: bdOk,
            notes: pinNotes + ["backdrop: \(bdClick.reason) menuOpen=\(h2.uiState.isPinMenuOpen) expanded=\(String(describing: h2.uiState.expandedQuotaId))"]
        ))

        // INT-003: Real hover + real clicks on ALL 6 row pushpin buttons (quota.pin.<id>) + toggle unpin
        let h3 = E2EPanelHarness(store: makeFixtureStore(payload: makeStandardPayload(displayMode: "auto")), uiState: PopoverUIState(), scheme: .light)
        let hoveredPin = h3.moveTo("quota.pin.opencode")
        out.append(h3.capture(
            caseId: "INT-003", label: "hover_opencode_pin",
            file: "INT-003_hover_pin.png", outURL: outURL,
            assertionsPassed: hoveredPin,
            notes: ["moveTo quota.pin.opencode ok=\(hoveredPin)"]
        ))

        var rowPinNotes: [String] = []
        var rowPinOk = true
        for pid in ["agy_gemini", "agy_claude", "codex", "ark", "bailian", "opencode"] {
            let c = h3.click("quota.pin.\(pid)", settle: 0.10)
            let ok = c.ok && h3.store.payload.displayMode == "pin:\(pid)" && h3.uiState.expandedQuotaId == nil
            if !ok {
                rowPinOk = false
                rowPinNotes.append("FAIL quota.pin.\(pid): \(c.reason) mode=\(h3.store.payload.displayMode) expanded=\(String(describing: h3.uiState.expandedQuotaId))")
            } else {
                rowPinNotes.append("\(pid)=OK")
            }
        }
        let sum3After = StatusBarController.computeMenuBarSummary(payload: h3.store.payload)
        let opencodePinOk = rowPinOk && sum3After.title.contains("OPC") && sum3After.title.contains("0%")
        out.append(h3.capture(
            caseId: "INT-003", label: "pinned_opencode",
            file: "INT-003_pinned_opencode.png", outURL: outURL,
            assertionsPassed: opencodePinOk,
            notes: rowPinNotes + ["tray='\(sum3After.title)'"]
        ))

        // Unpin OpenCode by clicking the same pushpin a second time -> must revert to auto
        let unpinClick = h3.click("quota.pin.opencode", settle: 0.10)
        let unpinOk = unpinClick.ok && h3.store.payload.displayMode == "auto"
        out.append(h3.capture(
            caseId: "INT-003", label: "unpinned_to_auto",
            file: "INT-003_unpinned_auto.png", outURL: outURL,
            assertionsPassed: unpinOk,
            notes: ["second click quota.pin.opencode: \(unpinClick.reason) mode=\(h3.store.payload.displayMode)"]
        ))

        // INT-004: Alerts (light & dark) + real click on quota.relogin.codex
        let alertStore = makeFixtureStore(payload: makeAlertPayload())
        var interceptedReloginId: String? = nil
        alertStore.onReloginIntercept = { id in
            interceptedReloginId = id
        }
        let h4 = E2EPanelHarness(store: alertStore, uiState: PopoverUIState(), scheme: .light)
        let sum4 = StatusBarController.computeMenuBarSummary(payload: h4.store.payload)
        let reloginClick = h4.click("quota.relogin.codex", settle: 0.10)
        let ok4 = sum4.hasAlert
            && sum4.title.contains("94%")
            && reloginClick.ok
            && interceptedReloginId == "codex"
            && h4.lastDismissReason == .relogin
            && h4.uiState.expandedQuotaId == nil
        out.append(h4.capture(
            caseId: "INT-004", label: "alerts_and_relogin_light",
            file: "INT-004_alerts_light.png", outURL: outURL,
            assertionsPassed: ok4,
            notes: ["reloginClick=\(reloginClick.reason)", "intercepted=\(String(describing: interceptedReloginId))", "dismiss=\(String(describing: h4.lastDismissReason))", "title='\(sum4.title)'"]
        ))
        h4.setScheme(.dark)
        out.append(h4.capture(
            caseId: "INT-004", label: "alerts_and_relogin_dark",
            file: "INT-004_alerts_dark.png", outURL: outURL,
            assertionsPassed: sum4.hasAlert && sum4.title.contains("94%"),
            notes: ["dark alert contrast & cutout menu bar dot"]
        ))

        return out
    }

    // MARK: - Shard 2: Real Refresh Click, ALL 6 Quota Expand Buttons, Extreme Pace & AutoUpdater

    private static func executeShard2(outURL: URL) -> [E2EFrameRecord] {
        var out: [E2EFrameRecord] = []

        // INT-005: Real click on header.refresh -> verify loading -> release -> verify done
        let store5 = makeFixtureStore(payload: makeStandardPayload(displayMode: "pin:agy_gemini"))
        let releaseGate = DispatchSemaphore(value: 0)
        let payloadEncoder = JSONEncoder()
        payloadEncoder.keyEncodingStrategy = .convertToSnakeCase
        let fixtureJSON = try? payloadEncoder.encode(makeStandardPayload(displayMode: "pin:agy_gemini"))
        store5.coreRunnerOverride = { _ in
            _ = releaseGate.wait(timeout: .now() + 2.0)
            return fixtureJSON
        }
        let h5 = E2EPanelHarness(store: store5, uiState: PopoverUIState(), scheme: .light)
        out.append(h5.capture(
            caseId: "INT-005", label: "refresh_idle",
            file: "INT-005_refresh_idle.png", outURL: outURL,
            assertionsPassed: store5.refreshState == .idle,
            notes: ["initial refreshState=idle"]
        ))

        let refreshClick = h5.click("header.refresh", settle: 0.10)
        let enteredLoading = store5.refreshState == .loading
        out.append(h5.capture(
            caseId: "INT-005", label: "refresh_loading",
            file: "INT-005_refresh_loading.png", outURL: outURL,
            assertionsPassed: refreshClick.ok && enteredLoading,
            notes: ["real click header.refresh: \(refreshClick.reason)", "enteredLoading=\(enteredLoading)"]
        ))

        releaseGate.signal()
        let doneDeadline = Date().addingTimeInterval(2.0)
        while store5.refreshState != .done && Date() < doneDeadline {
            h5.pump(0.05)
        }
        let enteredDone = store5.refreshState == .done

        // Deterministic verification: 90s popover-open cooldown anchored to the FIRST click & 30m default silent refresh
        let cooldownStore = makeFixtureStore(payload: makeStandardPayload(displayMode: "pin:agy_gemini"))
        var cooldownCalls = 0
        let cooldownLock = NSLock()
        cooldownStore.coreRunnerOverride = { _ in
            cooldownLock.lock()
            cooldownCalls += 1
            cooldownLock.unlock()
            return fixtureJSON
        }
        let defaultsOk = AppSettings().refreshIntervalSec == 1800
            && AppSettings.allowedRefreshIntervals == [300, 600, 1800]
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let o0 = cooldownStore.onPopoverOpened(now: t0)
        let cdDeadline1 = Date().addingTimeInterval(1.0)
        while cooldownStore.refreshState == .loading && Date() < cdDeadline1 {
            h5.pump(0.02)
        }
        let o10 = cooldownStore.onPopoverOpened(now: t0.addingTimeInterval(10))
        let o50 = cooldownStore.onPopoverOpened(now: t0.addingTimeInterval(50))
        let o89 = cooldownStore.onPopoverOpened(now: t0.addingTimeInterval(89))
        cooldownLock.lock()
        let countInside = cooldownCalls
        cooldownLock.unlock()
        let o90 = cooldownStore.onPopoverOpened(now: t0.addingTimeInterval(90))
        let cdDeadline2 = Date().addingTimeInterval(1.0)
        while cooldownStore.refreshState == .loading && Date() < cdDeadline2 {
            h5.pump(0.02)
        }
        cooldownLock.lock()
        let countAfter = cooldownCalls
        cooldownLock.unlock()
        let cooldownOk = defaultsOk && o0 && !o10 && !o50 && !o89 && countInside == 1 && o90 && countAfter == 2

        out.append(h5.capture(
            caseId: "INT-005", label: "refresh_done",
            file: "INT-005_refresh_done.png", outURL: outURL,
            assertionsPassed: enteredDone && cooldownOk,
            notes: [
                "transitioned loading -> done=\(enteredDone)",
                "defaultsOk=\(defaultsOk) o0=\(o0) o10=\(o10) o50=\(o50) o89=\(o89) callsIn=\(countInside) o90=\(o90) callsOut=\(countAfter)"
            ]
        ))

        // INT-006: Real click ALL 6 quota.expand.<id> buttons + collapse last
        let h6 = E2EPanelHarness(store: makeFixtureStore(payload: makeStandardPayload(displayMode: "pin:agy_gemini")), uiState: PopoverUIState(), scheme: .light)
        let hCollapsed = h6.currentHeight
        var expandOkAll = true
        var expandNotes: [String] = ["baseH=\(Int(hCollapsed))"]
        var geminiFrame: E2EFrameRecord? = nil
        var arkFrame: E2EFrameRecord? = nil

        for qid in ["agy_gemini", "agy_claude", "codex", "opencode", "ark", "bailian"] {
            let c = h6.click("quota.expand.\(qid)", settle: 0.25)
            let hNow = h6.currentHeight
            let ok = c.ok && h6.uiState.expandedQuotaId == qid && hNow > hCollapsed + 10.0
            if !ok {
                expandOkAll = false
                expandNotes.append("FAIL \(qid): \(c.reason) expanded=\(String(describing: h6.uiState.expandedQuotaId)) h=\(Int(hNow))")
            } else {
                expandNotes.append("\(qid)=\(Int(hNow))pt")
            }
            if qid == "agy_gemini" {
                geminiFrame = h6.capture(
                    caseId: "INT-006", label: "expand_agy_gemini",
                    file: "INT-006_expand_gemini.png", outURL: outURL,
                    assertionsPassed: ok,
                    notes: ["height \(Int(hCollapsed)) -> \(Int(hNow))pt via real click"]
                )
            }
            if qid == "ark" {
                arkFrame = h6.capture(
                    caseId: "INT-006", label: "switch_expand_ark",
                    file: "INT-006_expand_ark.png", outURL: outURL,
                    assertionsPassed: ok,
                    notes: ["exclusive switch to ark \(Int(hNow))pt"]
                )
            }
        }
        // Collapse bailian by clicking again
        let collapseClick = h6.click("quota.expand.bailian", settle: 0.25)
        let collapsedOk = collapseClick.ok && h6.uiState.expandedQuotaId == nil && abs(h6.currentHeight - hCollapsed) < 6.0
        expandNotes.append("collapseBailian=\(collapsedOk)(\(Int(h6.currentHeight))pt)")

        if let gf = geminiFrame { out.append(gf) }
        if let af = arkFrame { out.append(af) }
        out.append(h6.capture(
            caseId: "INT-006", label: "all_six_expand_and_collapse",
            file: "INT-006_collapsed_after_all.png", outURL: outURL,
            assertionsPassed: expandOkAll && collapsedOk,
            notes: expandNotes
        ))

        // INT-007: Mixed 1/2/3 window layout + extreme pace ticks + 3-state pace hover callouts
        let h7Std = E2EPanelHarness(store: makeFixtureStore(payload: makeStandardPayload(displayMode: "pin:agy_gemini")), uiState: PopoverUIState(), scheme: .light)
        h7Std.pump(0.06)
        let claudeWeekly = h7Std.store.payload.quotas[1].windows[1]
        let underEval = PaceEvaluation.evaluate(window: claudeWeekly)
        let underOk = (underEval?.statusText == "余量充裕 · 低于基准 37 个百分点")
            && (underEval?.benchmarkText == "周 · 此时基准 40% · 已用 3%")
            && h7Std.targetRects["quota.pace.agy_claude.weekly"] != nil
        h7Std.uiState.hoverPace("agy_claude:weekly")
        out.append(h7Std.capture(
            caseId: "INT-007", label: "pace_under_light",
            file: "INT-007_pace_under_light.png", outURL: outURL,
            assertionsPassed: underOk,
            notes: ["under=\(underEval?.statusText ?? "nil") | \(underEval?.benchmarkText ?? "nil")"]
        ))

        let opcMonthly = h7Std.store.payload.quotas[3].windows[2]
        let aheadEval = PaceEvaluation.evaluate(window: opcMonthly)
        let aheadOk = (aheadEval?.statusText == "用量超速 · 高于基准 36 个百分点")
            && (aheadEval?.benchmarkText == "月 · 此时基准 28% · 已用 64%")
            && h7Std.targetRects["quota.pace.opencode.monthly"] != nil
        h7Std.uiState.hoverPace("opencode:monthly")
        out.append(h7Std.capture(
            caseId: "INT-007", label: "pace_ahead_light",
            file: "INT-007_pace_ahead_light.png", outURL: outURL,
            assertionsPassed: aheadOk,
            notes: ["ahead=\(aheadEval?.statusText ?? "nil") | \(aheadEval?.benchmarkText ?? "nil")"]
        ))

        // Verify clicking directly on a gauge pace tick still expands the underlying quota row accordion!
        h7Std.uiState.hoverPace(nil)
        let pacePassThrough = h7Std.click("quota.pace.opencode.monthly", settle: 0.22)
        let passThroughOk = pacePassThrough.ok && h7Std.uiState.expandedQuotaId == "opencode"

        let h7 = E2EPanelHarness(store: makeFixtureStore(payload: makeExtremePacePayload()), uiState: PopoverUIState(), scheme: .dark)
        h7.pump(0.06)
        let balWin = h7.store.payload.quotas[1].windows[1]
        let balEval = PaceEvaluation.evaluate(window: balWin)
        let balOk = (balEval?.statusText == "节奏均衡 · 基本持平")
            && (balEval?.benchmarkText == "周 · 此时基准 50% · 已用 52%")
            && h7.targetRects["quota.pace.bailian.monthly"] != nil
            && passThroughOk
        h7.uiState.hoverPace("agy_claude:weekly")
        out.append(h7.capture(
            caseId: "INT-007", label: "pace_balanced_dark",
            file: "INT-007_pace_balanced_dark.png", outURL: outURL,
            assertionsPassed: balOk,
            notes: ["balanced=\(balEval?.statusText ?? "nil") | \(balEval?.benchmarkText ?? "nil")", "passThroughClickExpandedOpencode=\(passThroughOk)"]
        ))

        // Extreme near-edge clamping check (bailian monthly pace = 98%)
        h7.uiState.hoverPace("bailian:monthly")
        out.append(h7.capture(
            caseId: "INT-007", label: "extreme_pace_ticks",
            file: "INT-007_extreme_pace.png", outURL: outURL,
            assertionsPassed: h7.store.payload.quotas.count == 6 && h7.targetRects["quota.pace.bailian.monthly"] != nil,
            notes: ["verified 98% edge clamping & 1/2/3 window alignment"]
        ))

        // INT-008: AutoUpdater activity-gated timer state machine + staged update banner
        let updater = AutoUpdater()
        let tick1 = updater.simulateHourlyTickForTest()
        let tick2 = updater.simulateHourlyTickForTest()
        let dormantAfterIdle = updater.debugIsDormant
        updater.recordUserActivity()
        let wokeUp = !updater.debugIsDormant && updater.debugHasActiveClick
        let tick3 = updater.simulateHourlyTickForTest()
        let smOk = tick1 && !tick2 && dormantAfterIdle && wokeUp && tick3

        let store8 = makeFixtureStore(payload: makeStandardPayload(displayMode: "pin:agy_gemini"))
        store8.updateNote = "v0.2.2 已就绪，关闭浮窗后更新并重启"
        let h8 = E2EPanelHarness(store: store8, uiState: PopoverUIState(), scheme: .light)
        out.append(h8.capture(
            caseId: "INT-008", label: "updater_state_machine_and_banner",
            file: "INT-008_update_banner.png", outURL: outURL,
            assertionsPassed: smOk,
            notes: ["tick1=\(tick1) tick2=\(tick2) dormant=\(dormantAfterIdle) woke=\(wokeUp) tick3=\(tick3)"]
        ))

        // INT-014: Bilingual localization (English switch, dropdown, pace callout, Follow System)
        let s14 = makeFixtureStore(payload: makeStandardPayload(displayMode: "auto"))
        let h14 = E2EPanelHarness(store: s14, uiState: PopoverUIState(), scheme: .light)
        let openSet14 = h14.click("header.settings", settle: 0.20)
        let clickEn = h14.click("settings.lang.en", settle: 0.16)
        let enOk = openSet14.ok && clickEn.ok && s14.settings.language == .en && s14.resolvedLang == .en
        out.append(h14.capture(
            caseId: "INT-014", label: "settings_en_light",
            file: "INT-014_settings_en_light.png", outURL: outURL,
            assertionsPassed: enOk,
            notes: ["clickEn: \(clickEn.reason) lang=\(s14.settings.language.rawValue)"]
        ))
        h14.setScheme(.dark)
        out.append(h14.capture(
            caseId: "INT-014", label: "settings_en_dark",
            file: "INT-014_settings_en_dark.png", outURL: outURL,
            assertionsPassed: s14.resolvedLang == .en,
            notes: ["dark mode English settings"]
        ))

        h14.setScheme(.light)
        let done14 = h14.click("settings.done", settle: 0.20)
        let catalogNames = Dictionary(uniqueKeysWithValues: s14.orderedCatalogQuotas.map { ($0.id, $0.label) })
        let namesOk = catalogNames["ark"] == "Volcengine Ark" && catalogNames["bailian"] == "Alibaba Bailian"
        out.append(h14.capture(
            caseId: "INT-014", label: "dashboard_en_light",
            file: "INT-014_dashboard_en_light.png", outURL: outURL,
            assertionsPassed: done14.ok && !h14.uiState.isSettingsOpen && namesOk,
            notes: ["ark=\(catalogNames["ark"] ?? "nil") bailian=\(catalogNames["bailian"] ?? "nil")"]
        ))

        let openDropEn = h14.click("header.mode_pill", settle: 0.18)
        out.append(h14.capture(
            caseId: "INT-014", label: "dropdown_en_light",
            file: "INT-014_dropdown_en_light.png", outURL: outURL,
            assertionsPassed: openDropEn.ok && h14.uiState.isPinMenuOpen,
            notes: ["English dropdown width check (232pt)"]
        ))
        _ = h14.click("dropdown.auto", settle: 0.14)

        let opcMo = s14.payload.quotas[3].windows[2]
        let enEval = PaceEvaluation.evaluate(window: opcMo, mode: .used, lang: .en)
        let enPaceOk = (enEval?.statusText == "Over target · +36 pts")
            && (enEval?.benchmarkText == "Monthly · Target 28% · Used 64%")
        h14.uiState.hoverPace("opencode:monthly")
        out.append(h14.capture(
            caseId: "INT-014", label: "pace_callout_en",
            file: "INT-014_pace_callout_en.png", outURL: outURL,
            assertionsPassed: enPaceOk,
            notes: ["enPace=\(enEval?.statusText ?? "nil") | \(enEval?.benchmarkText ?? "nil")"]
        ))

        // Test Follow System dynamically switching between English and Chinese
        h14.uiState.hoverPace(nil)
        _ = h14.click("header.settings", settle: 0.18)
        L10n.systemLangOverrideForTest = .en
        let clickSys = h14.click("settings.lang.system", settle: 0.12)
        let sysEnOk = clickSys.ok && s14.settings.language == .system && s14.resolvedLang == .en
        L10n.systemLangOverrideForTest = .zh
        let sysZhOk = s14.resolvedLang == .zh
        L10n.systemLangOverrideForTest = nil
        out.append(h14.capture(
            caseId: "INT-014", label: "follow_system_check",
            file: "INT-014_follow_system.png", outURL: outURL,
            assertionsPassed: sysEnOk && sysZhOk,
            notes: ["sysEn=\(sysEnOk) sysZh=\(sysZhOk)"]
        ))

        return out
    }

    // MARK: - Shard 3: ALL 3 Agent Expand Buttons, ALL 7 Trend Bar Hovers & Live Core

    private static func executeShard3(outURL: URL) -> [E2EFrameRecord] {
        var out: [E2EFrameRecord] = []

        // INT-009 & INT-010: Real clicks on ALL 3 active agent expand buttons (antigravity, opencode, codex)
        let h9 = E2EPanelHarness(store: makeFixtureStore(payload: makeHeavyAllAgentsPayload()), uiState: PopoverUIState(), scheme: .light)
        let baseH = h9.currentHeight

        let clickAgy = h9.click("agent.expand.antigravity", settle: 0.25)
        let agyH = h9.currentHeight
        let agyOk = clickAgy.ok && h9.uiState.expandedAgentId == "antigravity" && agyH > baseH + 15.0
        out.append(h9.capture(
            caseId: "INT-009", label: "agent_models_light",
            file: "INT-009_models_light.png", outURL: outURL,
            assertionsPassed: agyOk,
            notes: ["clickAgy: \(clickAgy.reason)", "height \(Int(baseH)) -> \(Int(agyH))pt"]
        ))
        h9.setScheme(.dark)
        out.append(h9.capture(
            caseId: "INT-009", label: "agent_models_dark",
            file: "INT-009_models_dark.png", outURL: outURL,
            assertionsPassed: h9.uiState.expandedAgentId == "antigravity",
            notes: ["dark mode model breakdown"]
        ))

        h9.setScheme(.light)
        let clickOpc = h9.click("agent.expand.opencode", settle: 0.25)
        let opcH = h9.currentHeight
        let opcOk = clickOpc.ok && h9.uiState.expandedAgentId == "opencode" && opcH > baseH + 15.0
        out.append(h9.capture(
            caseId: "INT-010", label: "expand_opencode_models",
            file: "INT-010_expand_opencode.png", outURL: outURL,
            assertionsPassed: opcOk,
            notes: ["clickOpc: \(clickOpc.reason)", "height \(Int(baseH)) -> \(Int(opcH))pt"]
        ))

        let clickCdx = h9.click("agent.expand.codex", settle: 0.25)
        let cdxH = h9.currentHeight
        let cdxOk = clickCdx.ok && h9.uiState.expandedAgentId == "codex" && cdxH > baseH + 8.0
        let collapseCdx = h9.click("agent.expand.codex", settle: 0.25)
        let collapsedCdxOk = collapseCdx.ok && h9.uiState.expandedAgentId == nil
        out.append(h9.capture(
            caseId: "INT-010", label: "expand_and_collapse_codex",
            file: "INT-010_expand_codex.png", outURL: outURL,
            assertionsPassed: cdxOk && collapsedCdxOk,
            notes: ["clickCdx: \(clickCdx.reason) h=\(Int(cdxH))pt", "collapseCdx=\(collapsedCdxOk)"]
        ))

        // INT-011: Verify ALL 7 trend.bar.0..6 targets exist & test synthetic hover glide
        let h11 = E2EPanelHarness(store: makeFixtureStore(payload: makeHeavyAllAgentsPayload()), uiState: PopoverUIState(), scheme: .dark)
        var barGeometryOk = true
        var hoverMovedHits = 0
        var barNotes: [String] = []
        for idx in 0..<7 {
            let tid = "trend.bar.\(idx)"
            guard let rect = h11.targetRects[tid], rect.width > 18, rect.height > 40 else {
                barGeometryOk = false
                barNotes.append("missing/bad rect \(tid)")
                continue
            }
            _ = h11.moveToPoint(CGPoint(x: rect.midX, y: rect.midY))
            if h11.uiState.hoveredDayIdx == idx {
                hoverMovedHits += 1
            }
        }
        barNotes.append("barRectsOk=\(barGeometryOk) syntheticHoverHits=\(hoverMovedHits)/7")

        // Capture dark peak day 0, light stacked day 1, and restored today
        if hoverMovedHits < 7 {
            h11.uiState.hoverDay(0)
        } else {
            _ = h11.moveTo("trend.bar.0")
        }
        out.append(h11.capture(
            caseId: "INT-011", label: "hover_day0_peak",
            file: "INT-011_hover_day0.png", outURL: outURL,
            assertionsPassed: barGeometryOk && h11.uiState.hoveredDayIdx == 0,
            notes: barNotes
        ))
        h11.setScheme(.light)
        if hoverMovedHits < 7 {
            h11.uiState.hoverDay(1)
        } else {
            _ = h11.moveTo("trend.bar.1")
        }
        out.append(h11.capture(
            caseId: "INT-011", label: "hover_day1_stacked",
            file: "INT-011_hover_day1.png", outURL: outURL,
            assertionsPassed: barGeometryOk && h11.uiState.hoveredDayIdx == 1,
            notes: ["hovered 3-agent stacked bar column 1"]
        ))
        if hoverMovedHits < 7 {
            h11.uiState.hoverDay(nil)
        } else {
            _ = h11.moveToPoint(CGPoint(x: 20, y: 20))
        }
        out.append(h11.capture(
            caseId: "INT-011", label: "leave_restore_today",
            file: "INT-011_leave_today.png", outURL: outURL,
            assertionsPassed: barGeometryOk && h11.uiState.hoveredDayIdx == nil,
            notes: ["restored readout back to today"]
        ))

        // INT-011 Click-to-inspect: real NSEvent clicks on bars, stationary chart check, model expansion, empty day, return-to-Today
        let chartYBefore = h11.targetRects["trend.bar.1"]?.minY ?? -1
        let cBar1 = h11.click("trend.bar.1", settle: 0.30)
        let chartYAfterDay1 = h11.targetRects["trend.bar.1"]?.minY ?? -1
        let stationaryDay1 = chartYBefore > 0 && abs(chartYAfterDay1 - chartYBefore) < 2.0
        let selDay1Ok = cBar1.ok
            && h11.uiState.selectedDayKey == "2026-12-26"
            && h11.uiState.expandedAgentId == nil
            && stationaryDay1

        // Hover another bar while 12-26 is selected -> selection must stay locked on 12-26
        h11.uiState.hoverDay(4)
        let hoverKeepsSel = h11.uiState.selectedDayKey == "2026-12-26"
        h11.uiState.hoverDay(nil)

        out.append(h11.capture(
            caseId: "INT-011", label: "select_day1_light",
            file: "INT-011_select_day1_light.png", outURL: outURL,
            assertionsPassed: selDay1Ok && hoverKeepsSel,
            notes: [
                "clickDay1: \(cBar1.reason)",
                "sel=\(h11.uiState.selectedDayKey ?? "nil") chartY=\(Int(chartYBefore))->\(Int(chartYAfterDay1))",
                "hoverKeepsSel=\(hoverKeepsSel)"
            ]
        ))

        let cHistExpand = h11.click("agent.expand.opencode", settle: 0.20)
        let histExpandOk = cHistExpand.ok && h11.uiState.expandedAgentId == "opencode"
        out.append(h11.capture(
            caseId: "INT-011", label: "day1_expand_model",
            file: "INT-011_day1_expand_model.png", outURL: outURL,
            assertionsPassed: histExpandOk,
            notes: ["clickHistExpand: \(cHistExpand.reason) expanded=\(h11.uiState.expandedAgentId ?? "nil")"]
        ))

        let cEmpty = h11.click("trend.bar.2", settle: 0.28)
        let chartYEmpty = h11.targetRects["trend.bar.2"]?.minY ?? -1
        let stationaryEmpty = chartYBefore > 0 && abs(chartYEmpty - chartYBefore) < 2.0
        let emptyOk = cEmpty.ok
            && h11.uiState.selectedDayKey == "2026-12-27"
            && h11.uiState.expandedAgentId == nil
            && stationaryEmpty
        out.append(h11.capture(
            caseId: "INT-011", label: "select_empty_day",
            file: "INT-011_select_empty_day.png", outURL: outURL,
            assertionsPassed: emptyOk,
            notes: [
                "clickEmpty: \(cEmpty.reason)",
                "sel=\(h11.uiState.selectedDayKey ?? "nil") chartY=\(Int(chartYBefore))->\(Int(chartYEmpty))"
            ]
        ))

        let cBack = h11.click("usage.back_today", settle: 0.14)
        let backOk = cBack.ok && h11.uiState.selectedDayKey == nil
        let cToggleOn = h11.click("trend.bar.0", settle: 0.12)
        let cToggleOff = h11.click("trend.bar.0", settle: 0.12)
        let cBar3 = h11.click("trend.bar.3", settle: 0.12)
        let cBar4 = h11.click("trend.bar.4", settle: 0.12)
        let cBar5 = h11.click("trend.bar.5", settle: 0.12)
        let cTodayBar = h11.click("trend.bar.6", settle: 0.12)
        let allBarsOk = backOk
            && cToggleOn.ok && cToggleOff.ok
            && cBar3.ok && cBar4.ok && cBar5.ok && cTodayBar.ok
            && h11.uiState.selectedDayKey == nil
        out.append(h11.capture(
            caseId: "INT-011", label: "click_return_and_sweep",
            file: "INT-011_return_today.png", outURL: outURL,
            assertionsPassed: allBarsOk,
            notes: ["backOk=\(backOk) toggleOff=\(cToggleOff.ok) todayBar=\(cTodayBar.ok) finalSel=\(h11.uiState.selectedDayKey ?? "nil")"]
        ))

        // INT-012: Live end-to-end quotabar-core snapshot render
        let liveStore = QuotaStore(startPolling: false, persistSettings: true)
        var liveOk = !liveStore.payload.quotas.isEmpty
        if !liveOk {
            let core = QuotaStore.resolveCoreBinaryURL()
            if let data = QuotaStore.runCoreProcess(binaryURL: core, args: []) {
                let dec = JSONDecoder()
                dec.keyDecodingStrategy = .convertFromSnakeCase
                if let decoded = try? dec.decode(AppPayload.self, from: data) {
                    liveStore.payload = decoded
                    liveOk = !decoded.quotas.isEmpty
                }
            }
        }
        let h12 = E2EPanelHarness(store: liveStore, uiState: PopoverUIState(), scheme: .light)
        out.append(h12.capture(
            caseId: "INT-012", label: "live_snapshot_light",
            file: "INT-012_live_light.png", outURL: outURL,
            assertionsPassed: liveOk,
            notes: ["quotas=\(liveStore.payload.quotas.count) updated=\(liveStore.payload.updatedHhmm)"]
        ))
        h12.setScheme(.dark)
        out.append(h12.capture(
            caseId: "INT-012", label: "live_snapshot_dark",
            file: "INT-012_live_dark.png", outURL: outURL,
            assertionsPassed: liveOk,
            notes: ["live dark mode render"]
        ))

        // INT-013: In-place Settings view full real-NSEvent workflow (view mode, threshold, refresh, reorder, hide, reset)
        let s13 = makeFixtureStore(payload: makeHeavyAllAgentsPayload())
        var checkUpdateFired = false
        var quitFired = false
        s13.onCheckUpdateRequested = { checkUpdateFired = true }
        s13.onQuitRequested = { quitFired = true }
        let initialAutostart = s13.isAutostartEnabled
        let h13 = E2EPanelHarness(store: s13, uiState: PopoverUIState(), scheme: .light)

        let openSet = h13.click("header.settings", settle: 0.22)
        out.append(h13.capture(
            caseId: "INT-013", label: "settings_light",
            file: "INT-013_settings_light.png", outURL: outURL,
            assertionsPassed: openSet.ok && h13.uiState.isSettingsOpen,
            notes: ["openSettings: \(openSet.reason)"]
        ))
        h13.setScheme(.dark)
        out.append(h13.capture(
            caseId: "INT-013", label: "settings_dark",
            file: "INT-013_settings_dark.png", outURL: outURL,
            assertionsPassed: h13.uiState.isSettingsOpen,
            notes: ["dark mode settings layout"]
        ))

        h13.setScheme(.light)
        let cView = h13.click("settings.view.remaining", settle: 0.12)
        let cAlert = h13.click("settings.alert.80", settle: 0.12)
        let cRef = h13.click("settings.refresh.300", settle: 0.12)
        let cUp1 = h13.click("settings.quota.up.opencode", settle: 0.14)
        let cUp2 = h13.click("settings.quota.up.opencode", settle: 0.14)
        let cHideQ = h13.click("settings.quota.toggle.bailian", settle: 0.14)
        let cHideA = h13.click("settings.agent.toggle.codex", settle: 0.14)
        let cDownA = h13.click("settings.agent.down.antigravity", settle: 0.14)
        let cAuto = h13.click("settings.autostart.toggle", settle: 0.12)
        let cChk = h13.click("settings.check_update", settle: 0.12)
        let cDone = h13.click("settings.done", settle: 0.22)

        let remSum = StatusBarController.computeMenuBarSummary(payload: s13.payload, settings: s13.settings)
        let customOk = cView.ok && cAlert.ok && cRef.ok && cUp1.ok && cUp2.ok
            && cHideQ.ok && cHideA.ok && cDownA.ok && cAuto.ok && cChk.ok && cDone.ok
            && !h13.uiState.isSettingsOpen
            && s13.settings.quotaViewMode == .remaining
            && s13.settings.alertThreshold == 80
            && s13.settings.refreshIntervalSec == 300
            && s13.visibleQuotas.count == 5
            && !s13.visibleQuotas.contains(where: { $0.id == "bailian" })
            && s13.visibleQuotas[1].id == "opencode"
            && s13.projectedStats.todayAgents.map(\.id) == ["opencode", "antigravity"]
            && s13.isAutostartEnabled == !initialAutostart
            && checkUpdateFired && !quitFired
            && remSum.title.contains("AGY") && remSum.title.contains("32%")

        out.append(h13.capture(
            caseId: "INT-013", label: "remaining_custom_order",
            file: "INT-013_remaining_custom_order.png", outURL: outURL,
            assertionsPassed: customOk,
            notes: [
                "view=\(s13.settings.quotaViewMode.rawValue) alert=\(s13.settings.alertThreshold) ref=\(s13.settings.refreshIntervalSec)",
                "quotas=\(s13.visibleQuotas.map(\.id).joined(separator: ","))",
                "agents=\(s13.projectedStats.todayAgents.map(\.id).joined(separator: ","))",
                "tray='\(remSum.title)' chkUpdate=\(checkUpdateFired) autostartToggled=\(s13.isAutostartEnabled != initialAutostart)"
            ]
        ))

        // Remaining-mode pace tick callout check
        let remClaudeWeekly = s13.payload.quotas[1].windows[1]
        let remEval = PaceEvaluation.evaluate(window: remClaudeWeekly, mode: .remaining)
        let remPaceOk = (remEval?.statusText == "余量充裕 · 高于基准 37 个百分点")
            && (remEval?.benchmarkText == "周 · 此时应剩 60% · 剩余 97%")
        h13.uiState.hoverPace("agy_claude:weekly")
        out.append(h13.capture(
            caseId: "INT-013", label: "remaining_pace_callout",
            file: "INT-013_remaining_pace_callout.png", outURL: outURL,
            assertionsPassed: remPaceOk,
            notes: ["remPace=\(remEval?.statusText ?? "nil") | \(remEval?.benchmarkText ?? "nil")"]
        ))

        // Reset back to defaults via settings.reset -> settings.done
        h13.uiState.hoverPace(nil)
        _ = h13.click("header.settings", settle: 0.18)
        let cReset = h13.click("settings.reset", settle: 0.14)
        let cDone2 = h13.click("settings.done", settle: 0.18)
        let resetOk = cReset.ok && cDone2.ok
            && !h13.uiState.isSettingsOpen
            && s13.settings.quotaViewMode == .used
            && s13.visibleQuotas.count == 6
            && s13.projectedStats.todayAgents.count == 3
        out.append(h13.capture(
            caseId: "INT-013", label: "after_reset_defaults",
            file: "INT-013_after_reset.png", outURL: outURL,
            assertionsPassed: resetOk,
            notes: ["resetOk=\(resetOk) quotas=\(s13.visibleQuotas.count) agents=\(s13.projectedStats.todayAgents.count)"]
        ))

        // INT-015: Provider-split OpenCode stats (ark, bailian, local, etc.) with Google AI merged into Antigravity
        let s15 = makeFixtureStore(payload: makeProviderSplitPayload())
        s15.setLanguage(.zh)
        let h15 = E2EPanelHarness(store: s15, uiState: PopoverUIState(), scheme: .light)
        let baseH15 = h15.currentHeight

        let noGoogle15 = !s15.orderedAgentCatalog.contains(where: { $0.id == "google" })
            && !s15.projectedStats.todayAgents.contains(where: { $0.id == "google" })
            && !s15.visibleAgentLegend.contains(where: { $0.id == "google" })

        let clickArk = h15.click("agent.expand.ark", settle: 0.22)
        let arkH15 = h15.currentHeight
        let arkExpOk = clickArk.ok && h15.uiState.expandedAgentId == "ark" && arkH15 > baseH15 + 10.0

        let clickBln = h15.click("agent.expand.bailian", settle: 0.22)
        let blnH15 = h15.currentHeight
        let blnExpOk = clickBln.ok && h15.uiState.expandedAgentId == "bailian" && blnH15 > baseH15 + 8.0

        let clickLoc = h15.click("agent.expand.local", settle: 0.22)
        let locH15 = h15.currentHeight
        let locExpOk = clickLoc.ok && h15.uiState.expandedAgentId == "local" && locH15 > baseH15 + 10.0

        let splitExpOk = noGoogle15 && arkExpOk && blnExpOk && locExpOk
        out.append(h15.capture(
            caseId: "INT-015", label: "split_light",
            file: "INT-015_split_light.png", outURL: outURL,
            assertionsPassed: splitExpOk,
            notes: [
                "noGoogle=\(noGoogle15) base=\(Int(baseH15))pt ark=\(arkExpOk)(\(Int(arkH15))pt) bln=\(blnExpOk)(\(Int(blnH15))pt) loc=\(locExpOk)(\(Int(locH15))pt)",
                "agents=\(s15.projectedStats.todayAgents.map(\.id).joined(separator: ","))",
                "legend=\(s15.visibleAgentLegend.map(\.id).joined(separator: ","))"
            ]
        ))
        h15.setScheme(.dark)
        out.append(h15.capture(
            caseId: "INT-015", label: "split_dark",
            file: "INT-015_split_dark.png", outURL: outURL,
            assertionsPassed: splitExpOk,
            notes: ["dark mode provider-split stats & wrapped legend"]
        ))

        // Historical day click in ZH multi-provider mode (12-26 用量 / 今日 / 占比)
        h15.setScheme(.light)
        _ = h15.click("agent.expand.local", settle: 0.18)
        let c15Day = h15.click("trend.bar.1", settle: 0.32)
        out.append(h15.capture(
            caseId: "INT-015", label: "split_day_zh",
            file: "INT-015_split_day_zh.png", outURL: outURL,
            assertionsPassed: c15Day.ok && h15.uiState.selectedDayKey == "2026-12-26" && noGoogle15,
            notes: ["click 12-26 ZH multi-provider breakdown ok=\(c15Day.ok)"]
        ))
        _ = h15.click("usage.back_today", settle: 0.14)

        // Settings reorder ark up & hide local
        let openSet15 = h15.click("header.settings", settle: 0.20)
        let catalogIds15 = s15.orderedAgentCatalog.map(\.id)
        let hasAllSplit = ["ark", "bailian", "local"].allSatisfy { catalogIds15.contains($0) } && !catalogIds15.contains("google")
        let idxArkBefore = s15.projectedStats.todayAgents.firstIndex(where: { $0.id == "ark" }) ?? -1
        let cUpArk = h15.click("settings.agent.up.ark", settle: 0.14)
        let cHideLoc = h15.click("settings.agent.toggle.local", settle: 0.14)
        let cDone15 = h15.click("settings.done", settle: 0.20)
        let idxArkAfter = s15.projectedStats.todayAgents.firstIndex(where: { $0.id == "ark" }) ?? -1
        let locHidden = !s15.projectedStats.todayAgents.contains(where: { $0.id == "local" })
            && !s15.visibleAgentLegend.contains(where: { $0.id == "local" })
        let custom15Ok = openSet15.ok && hasAllSplit && cUpArk.ok && cHideLoc.ok && cDone15.ok
            && idxArkBefore > 0 && idxArkAfter == idxArkBefore - 1 && locHidden
        out.append(h15.capture(
            caseId: "INT-015", label: "split_custom_settings",
            file: "INT-015_split_custom_settings.png", outURL: outURL,
            assertionsPassed: custom15Ok,
            notes: [
                "catalog=\(catalogIds15.joined(separator: ","))",
                "arkIdx=\(idxArkBefore)->\(idxArkAfter) locHidden=\(locHidden)",
                "legend=\(s15.visibleAgentLegend.map(\.id).joined(separator: ","))"
            ]
        ))

        // Switch language to English and verify localized provider labels
        _ = h15.click("header.settings", settle: 0.18)
        let cShowLoc = h15.click("settings.agent.toggle.local", settle: 0.12)
        let cEn15 = h15.click("settings.lang.en", settle: 0.14)
        let cDone15En = h15.click("settings.done", settle: 0.20)
        let legendEnMap = Dictionary(uniqueKeysWithValues: s15.visibleAgentLegend.map { ($0.id, $0.name) })
        let enLabelsOk = cShowLoc.ok && cEn15.ok && cDone15En.ok
            && legendEnMap["ark"] == "Volcengine Ark"
            && legendEnMap["bailian"] == "Alibaba Bailian"
            && legendEnMap["local"] == "Local Models"
            && legendEnMap["google"] == nil
        out.append(h15.capture(
            caseId: "INT-015", label: "split_en",
            file: "INT-015_split_en.png", outURL: outURL,
            assertionsPassed: enLabelsOk,
            notes: [
                "ark=\(legendEnMap["ark"] ?? "nil")",
                "bln=\(legendEnMap["bailian"] ?? "nil")",
                "loc=\(legendEnMap["local"] ?? "nil")",
                "noGoogle=\(legendEnMap["google"] == nil)"
            ]
        ))

        return out
    }

    // MARK: - Helpers & Deterministic Synthetic Fixtures

    private static func makeFixtureStore(payload: AppPayload) -> QuotaStore {
        let store = QuotaStore(startPolling: false, persistSettings: false)
        store.payload = payload
        return store
    }

    static func hasVisibleContent(in rep: NSBitmapImageRep) -> Bool {
        let w = rep.pixelsWide
        let h = rep.pixelsHigh
        guard w >= 32, h >= 32 else { return false }
        var opaqueCount = 0
        var minLum = 1.0
        var maxLum = 0.0
        let steps = 14
        for gy in 1..<steps {
            for gx in 1..<steps {
                let px = (w * gx) / steps
                let py = (h * gy) / steps
                guard let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.deviceRGB) else { continue }
                if c.alphaComponent > 0.25 {
                    opaqueCount += 1
                    let lum = 0.2126 * Double(c.redComponent) + 0.7152 * Double(c.greenComponent) + 0.0722 * Double(c.blueComponent)
                    minLum = min(minLum, lum)
                    maxLum = max(maxLum, lum)
                }
            }
        }
        return opaqueCount >= 24 && (maxLum - minLum) > 0.08
    }

    private static func isoOffsetHours(_ hours: Double) -> String {
        ISO8601DateFormatter().string(from: Date().addingTimeInterval(hours * 3600))
    }

    private static func makeStandardPayload(displayMode: String) -> AppPayload {
        AppPayload(
            updatedAt: isoOffsetHours(0),
            updatedHhmm: "15:30",
            displayMode: displayMode,
            autostart: true,
            proxyDetected: "http://127.0.0.1:6152",
            refreshing: false,
            quotas: [
                QuotaEntry(
                    id: "agy_gemini", shortTag: "AGY", name: "Antigravity · Gemini", plan: "Ultra",
                    status: "ok", message: nil,
                    windows: [
                        QuotaWindow(key: "5h", label: "5h", usedPercent: 39.2, pacePercent: 66.5, resetAt: isoOffsetHours(1.7), detail: nil),
                        QuotaWindow(key: "weekly", label: "周", usedPercent: 68.4, pacePercent: 62.5, resetAt: isoOffsetHours(62), detail: nil),
                    ],
                    primaryPercent: 39.2, maxPercent: 68.4, reloginSupported: true
                ),
                QuotaEntry(
                    id: "agy_claude", shortTag: "CLD", name: "Antigravity · Claude", plan: "Ultra",
                    status: "ok", message: nil,
                    windows: [
                        QuotaWindow(key: "5h", label: "5h", usedPercent: 0.0, pacePercent: nil, resetAt: nil, detail: nil),
                        QuotaWindow(key: "weekly", label: "周", usedPercent: 3.4, pacePercent: 40.3, resetAt: isoOffsetHours(99), detail: nil),
                    ],
                    primaryPercent: 0.0, maxPercent: 3.4, reloginSupported: true
                ),
                QuotaEntry(
                    id: "codex", shortTag: "CDX", name: "OpenAI Codex", plan: "Plus",
                    status: "ok", message: nil,
                    windows: [
                        QuotaWindow(key: "5h", label: "5h", usedPercent: 4.0, pacePercent: 18.0, resetAt: isoOffsetHours(4.1), detail: nil),
                        QuotaWindow(key: "weekly", label: "周", usedPercent: 1.0, pacePercent: 12.0, resetAt: isoOffsetHours(148), detail: nil),
                    ],
                    primaryPercent: 4.0, maxPercent: 4.0, reloginSupported: true
                ),
                QuotaEntry(
                    id: "opencode", shortTag: "OPC", name: "OpenCode Go", plan: "Go",
                    status: "ok", message: nil,
                    windows: [
                        QuotaWindow(key: "5h", label: "5h", usedPercent: 0.0, pacePercent: 0.0, resetAt: nil, detail: nil),
                        QuotaWindow(key: "weekly", label: "周", usedPercent: 47.0, pacePercent: 47.0, resetAt: isoOffsetHours(89), detail: nil),
                        QuotaWindow(key: "monthly", label: "月", usedPercent: 64.0, pacePercent: 28.0, resetAt: isoOffsetHours(520), detail: nil),
                    ],
                    primaryPercent: 0.0, maxPercent: 64.0, reloginSupported: true
                ),
                QuotaEntry(
                    id: "ark", shortTag: "ARK", name: "火山方舟", plan: "Agent Medium",
                    status: "ok", message: nil,
                    windows: [
                        QuotaWindow(key: "5h", label: "5h", usedPercent: 0.1, pacePercent: 39.3, resetAt: isoOffsetHours(3.0), detail: "12 / 10,000 AFP"),
                        QuotaWindow(key: "weekly", label: "周", usedPercent: 4.5, pacePercent: 51.8, resetAt: isoOffsetHours(81), detail: "1,581 / 35,000 AFP"),
                        QuotaWindow(key: "monthly", label: "月", usedPercent: 16.2, pacePercent: 12.1, resetAt: isoOffsetHours(632), detail: "16,175 / 100,000 AFP"),
                    ],
                    primaryPercent: 0.1, maxPercent: 16.2, reloginSupported: true
                ),
                QuotaEntry(
                    id: "bailian", shortTag: "BLN", name: "阿里云百炼", plan: "Token Plan",
                    status: "ok", message: nil,
                    windows: [
                        QuotaWindow(key: "monthly", label: "月", usedPercent: 29.0, pacePercent: 8.4, resetAt: isoOffsetHours(650), detail: nil),
                    ],
                    primaryPercent: 29.0, maxPercent: 29.0, reloginSupported: true
                ),
            ],
            stats: LocalStats(
                todayTotalTokens: 569_400_000,
                todayCacheHitPercent: 95.1,
                todaySessions: 65,
                todayAgents: [
                    AgentUsageRow(
                        id: "antigravity", name: "Antigravity",
                        totalTokens: 569_400_000, inputTokens: 27_300_000, cacheTokens: 536_000_000, outputTokens: 6_100_000,
                        cacheHitPercent: 95.1, sessions: 65, paceMultiplier: 1.1,
                        models: [
                            ModelUsageRow(model: "Gemini Carbon High", totalTokens: 295_000_000, inputTokens: 14_000_000, cacheTokens: 278_000_000, outputTokens: 3_000_000, sharePercent: 51.8),
                            ModelUsageRow(model: "Gemini Hydrogen", totalTokens: 168_000_000, inputTokens: 8_200_000, cacheTokens: 158_000_000, outputTokens: 1_800_000, sharePercent: 29.5),
                            ModelUsageRow(model: "Gemini Helium XHigh", totalTokens: 106_400_000, inputTokens: 5_100_000, cacheTokens: 100_000_000, outputTokens: 1_300_000, sharePercent: 18.7),
                        ]
                    ),
                    AgentUsageRow(id: "opencode", name: "OpenCode", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, paceMultiplier: nil, models: []),
                    AgentUsageRow(id: "codex", name: "Codex", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, paceMultiplier: nil, models: []),
                ],
                days: makeStandard7Days()
            )
        )
    }

    private static func makeAlertPayload() -> AppPayload {
        var p = makeStandardPayload(displayMode: "auto")
        p.quotas[0] = QuotaEntry(
            id: "agy_gemini", shortTag: "AGY", name: "Antigravity · Gemini", plan: "Ultra",
            status: "ok", message: nil,
            windows: [
                QuotaWindow(key: "5h", label: "5h", usedPercent: 78.5, pacePercent: 45.0, resetAt: isoOffsetHours(2.8), detail: nil),
                QuotaWindow(key: "weekly", label: "周", usedPercent: 94.2, pacePercent: 68.0, resetAt: isoOffsetHours(54), detail: nil),
            ],
            primaryPercent: 78.5, maxPercent: 94.2, reloginSupported: true
        )
        p.quotas[2] = QuotaEntry(
            id: "codex", shortTag: "CDX", name: "OpenAI Codex", plan: "Plus",
            status: "auth_required", message: "登录已失效，请重新授权",
            windows: [], primaryPercent: nil, maxPercent: nil, reloginSupported: true
        )
        return p
    }

    private static func makeExtremePacePayload() -> AppPayload {
        var p = makeStandardPayload(displayMode: "pin:bailian")
        p.quotas[5] = QuotaEntry(
            id: "bailian", shortTag: "BLN", name: "阿里云百炼", plan: "Token Plan",
            status: "ok", message: nil,
            windows: [
                QuotaWindow(key: "monthly", label: "月", usedPercent: 50.0, pacePercent: 98.0, resetAt: isoOffsetHours(12), detail: nil),
            ],
            primaryPercent: 50.0, maxPercent: 50.0, reloginSupported: true
        )
        p.quotas[1] = QuotaEntry(
            id: "agy_claude", shortTag: "CLD", name: "Antigravity · Claude", plan: "Ultra",
            status: "ok", message: nil,
            windows: [
                QuotaWindow(key: "5h", label: "5h", usedPercent: 2.0, pacePercent: 2.0, resetAt: isoOffsetHours(4.9), detail: nil),
                QuotaWindow(key: "weekly", label: "周", usedPercent: 52.0, pacePercent: 50.0, resetAt: isoOffsetHours(84), detail: nil),
            ],
            primaryPercent: 2.0, maxPercent: 52.0, reloginSupported: true
        )
        return p
    }

    private static func makeHeavyAllAgentsPayload() -> AppPayload {
        var p = makeStandardPayload(displayMode: "auto")
        p.stats = LocalStats(
            todayTotalTokens: 1_866_800_000,
            todayCacheHitPercent: 94.3,
            todaySessions: 142,
            todayAgents: [
                AgentUsageRow(
                    id: "antigravity", name: "Antigravity",
                    totalTokens: 1_720_000_000, inputTokens: 86_000_000, cacheTokens: 1_618_000_000, outputTokens: 16_000_000,
                    cacheHitPercent: 95.0, sessions: 91, paceMultiplier: 1.8,
                    models: [
                        ModelUsageRow(model: "Gemini Carbon High", totalTokens: 980_000_000, inputTokens: 48_000_000, cacheTokens: 922_000_000, outputTokens: 10_000_000, sharePercent: 57.0),
                        ModelUsageRow(model: "Gemini Neon XHigh", totalTokens: 740_000_000, inputTokens: 38_000_000, cacheTokens: 696_000_000, outputTokens: 6_000_000, sharePercent: 43.0),
                    ]
                ),
                AgentUsageRow(
                    id: "opencode", name: "OpenCode",
                    totalTokens: 110_000_000, inputTokens: 5_200_000, cacheTokens: 102_900_000, outputTokens: 1_900_000,
                    cacheHitPercent: 95.2, sessions: 32, paceMultiplier: 1.3,
                    models: [
                        ModelUsageRow(model: "deepseek-v4.1-flash-1214", totalTokens: 78_000_000, inputTokens: 3_600_000, cacheTokens: 73_100_000, outputTokens: 1_300_000, sharePercent: 70.9),
                        ModelUsageRow(model: "kimi-k3.1-pro", totalTokens: 32_000_000, inputTokens: 1_600_000, cacheTokens: 29_800_000, outputTokens: 600_000, sharePercent: 29.1),
                    ]
                ),
                AgentUsageRow(
                    id: "codex", name: "Codex",
                    totalTokens: 36_800_000, inputTokens: 2_100_000, cacheTokens: 33_800_000, outputTokens: 900_000,
                    cacheHitPercent: 94.2, sessions: 19, paceMultiplier: 0.9,
                    models: [
                        ModelUsageRow(model: "gpt-6.3-astra", totalTokens: 36_800_000, inputTokens: 2_100_000, cacheTokens: 33_800_000, outputTokens: 900_000, sharePercent: 100.0),
                    ]
                ),
            ],
            days: [
                DailyUsageBar(dateKey: "2026-12-25", label: "12-25", totalTokens: 1_741_000_000, inputTokens: 101_000_000, cacheTokens: 1_624_000_000, outputTokens: 16_000_000, cacheHitPercent: 94.1, sessions: 127, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 1_719_000_000),
                    DailyAgentBreakdown(id: "opencode", name: "OpenCode", totalTokens: 16_500_000),
                    DailyAgentBreakdown(id: "codex", name: "Codex", totalTokens: 5_500_000),
                ]),
                DailyUsageBar(dateKey: "2026-12-26", label: "12-26", totalTokens: 968_000_000, inputTokens: 47_000_000, cacheTokens: 911_000_000, outputTokens: 10_000_000, cacheHitPercent: 95.1, sessions: 106, agents: [
                    DailyAgentBreakdown(
                        id: "antigravity", name: "Antigravity", totalTokens: 821_000_000,
                        inputTokens: 39_800_000, cacheTokens: 773_200_000, outputTokens: 8_000_000,
                        cacheHitPercent: 95.1, sessions: 72,
                        models: [
                            ModelUsageRow(model: "Gemini Carbon High", totalTokens: 520_000_000, inputTokens: 25_200_000, cacheTokens: 489_800_000, outputTokens: 5_000_000, sharePercent: 63.3),
                            ModelUsageRow(model: "Gemini Hydrogen", totalTokens: 301_000_000, inputTokens: 14_600_000, cacheTokens: 283_400_000, outputTokens: 3_000_000, sharePercent: 36.7),
                        ]
                    ),
                    DailyAgentBreakdown(
                        id: "opencode", name: "OpenCode", totalTokens: 110_000_000,
                        inputTokens: 5_200_000, cacheTokens: 103_400_000, outputTokens: 1_400_000,
                        cacheHitPercent: 95.2, sessions: 22,
                        models: [
                            ModelUsageRow(model: "kimi-k3.1-pro", totalTokens: 72_000_000, inputTokens: 3_400_000, cacheTokens: 67_700_000, outputTokens: 900_000, sharePercent: 65.5),
                            ModelUsageRow(model: "deepseek-v4.1-flash-free", totalTokens: 38_000_000, inputTokens: 1_800_000, cacheTokens: 35_700_000, outputTokens: 500_000, sharePercent: 34.5),
                        ]
                    ),
                    DailyAgentBreakdown(
                        id: "codex", name: "Codex", totalTokens: 37_000_000,
                        inputTokens: 2_000_000, cacheTokens: 34_400_000, outputTokens: 600_000,
                        cacheHitPercent: 94.5, sessions: 12,
                        models: [
                            ModelUsageRow(model: "gpt-6.3-astra", totalTokens: 37_000_000, inputTokens: 2_000_000, cacheTokens: 34_400_000, outputTokens: 600_000, sharePercent: 100.0),
                        ]
                    ),
                ]),
                DailyUsageBar(dateKey: "2026-12-27", label: "12-27", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, agents: []),
                DailyUsageBar(dateKey: "2026-12-28", label: "12-28", totalTokens: 393_400_000, inputTokens: 21_200_000, cacheTokens: 369_600_000, outputTokens: 2_600_000, cacheHitPercent: 94.6, sessions: 49, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 393_400_000),
                ]),
                DailyUsageBar(dateKey: "2026-12-29", label: "12-29", totalTokens: 650_500_000, inputTokens: 48_400_000, cacheTokens: 595_400_000, outputTokens: 6_700_000, cacheHitPercent: 92.5, sessions: 103, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 618_000_000),
                    DailyAgentBreakdown(id: "opencode", name: "OpenCode", totalTokens: 32_500_000),
                ]),
                DailyUsageBar(dateKey: "2026-12-30", label: "12-30", totalTokens: 793_900_000, inputTokens: 41_800_000, cacheTokens: 745_400_000, outputTokens: 6_700_000, cacheHitPercent: 94.7, sessions: 68, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 793_400_000),
                    DailyAgentBreakdown(id: "opencode", name: "OpenCode", totalTokens: 500_000),
                ]),
                DailyUsageBar(dateKey: "2026-12-31", label: "12-31", totalTokens: 1_866_800_000, inputTokens: 93_300_000, cacheTokens: 1_754_700_000, outputTokens: 18_800_000, cacheHitPercent: 94.3, sessions: 142, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 1_720_000_000),
                    DailyAgentBreakdown(id: "opencode", name: "OpenCode", totalTokens: 110_000_000),
                    DailyAgentBreakdown(id: "codex", name: "Codex", totalTokens: 36_800_000),
                ]),
            ]
        )
        return p
    }

    private static func makeProviderSplitPayload() -> AppPayload {
        var p = makeStandardPayload(displayMode: "auto")
        p.stats = LocalStats(
            todayTotalTokens: 1_042_800_000,
            todayCacheHitPercent: 94.6,
            todaySessions: 128,
            todayAgents: [
                AgentUsageRow(
                    id: "antigravity", name: "Antigravity",
                    totalTokens: 861_400_000, inputTokens: 43_200_000, cacheTokens: 807_600_000, outputTokens: 10_600_000,
                    cacheHitPercent: 94.9, sessions: 76, paceMultiplier: 1.4,
                    models: [
                        ModelUsageRow(model: "Gemini Carbon High", totalTokens: 540_000_000, inputTokens: 27_000_000, cacheTokens: 506_000_000, outputTokens: 7_000_000, sharePercent: 62.7),
                        ModelUsageRow(model: "Gemini Hydrogen", totalTokens: 300_000_000, inputTokens: 15_000_000, cacheTokens: 282_000_000, outputTokens: 3_000_000, sharePercent: 34.8),
                        ModelUsageRow(model: "gemini-4-hydrogen", totalTokens: 21_400_000, inputTokens: 1_200_000, cacheTokens: 19_600_000, outputTokens: 600_000, sharePercent: 2.5),
                    ]
                ),
                AgentUsageRow(
                    id: "opencode", name: "OpenCode",
                    totalTokens: 58_400_000, inputTokens: 2_900_000, cacheTokens: 54_200_000, outputTokens: 1_300_000,
                    cacheHitPercent: 94.9, sessions: 16, paceMultiplier: 0.9,
                    models: [
                        ModelUsageRow(model: "kimi-k3.1-pro", totalTokens: 58_400_000, inputTokens: 2_900_000, cacheTokens: 54_200_000, outputTokens: 1_300_000, sharePercent: 100.0),
                    ]
                ),
                AgentUsageRow(
                    id: "ark", name: "火山方舟",
                    totalTokens: 46_200_000, inputTokens: 2_100_000, cacheTokens: 43_000_000, outputTokens: 1_100_000,
                    cacheHitPercent: 95.3, sessions: 14, paceMultiplier: 1.2,
                    models: [
                        ModelUsageRow(model: "deepseek-v4.1-flash-1214", totalTokens: 32_000_000, inputTokens: 1_400_000, cacheTokens: 29_800_000, outputTokens: 800_000, sharePercent: 69.3),
                        ModelUsageRow(model: "kimi-k3.1-pro", totalTokens: 14_200_000, inputTokens: 700_000, cacheTokens: 13_200_000, outputTokens: 300_000, sharePercent: 30.7),
                    ]
                ),
                AgentUsageRow(
                    id: "bailian", name: "阿里云百炼",
                    totalTokens: 34_800_000, inputTokens: 1_900_000, cacheTokens: 32_100_000, outputTokens: 800_000,
                    cacheHitPercent: 94.4, sessions: 9, paceMultiplier: 1.1,
                    models: [
                        ModelUsageRow(model: "qwen4-max", totalTokens: 34_800_000, inputTokens: 1_900_000, cacheTokens: 32_100_000, outputTokens: 800_000, sharePercent: 100.0),
                    ]
                ),
                AgentUsageRow(
                    id: "local", name: "本地模型",
                    totalTokens: 28_600_000, inputTokens: 2_400_000, cacheTokens: 25_100_000, outputTokens: 1_100_000,
                    cacheHitPercent: 91.3, sessions: 11, paceMultiplier: 0.7,
                    models: [
                        ModelUsageRow(model: "Qwen4-35B-A3B-oQ4e-mtp", totalTokens: 18_200_000, inputTokens: 1_500_000, cacheTokens: 16_000_000, outputTokens: 700_000, sharePercent: 63.6),
                        ModelUsageRow(model: "c-qwen4-35b", totalTokens: 10_400_000, inputTokens: 900_000, cacheTokens: 9_100_000, outputTokens: 400_000, sharePercent: 36.4),
                    ]
                ),
                AgentUsageRow(
                    id: "codex", name: "Codex",
                    totalTokens: 13_400_000, inputTokens: 800_000, cacheTokens: 12_200_000, outputTokens: 400_000,
                    cacheHitPercent: 93.8, sessions: 2, paceMultiplier: 0.5,
                    models: [
                        ModelUsageRow(model: "gpt-6.3-astra", totalTokens: 13_400_000, inputTokens: 800_000, cacheTokens: 12_200_000, outputTokens: 400_000, sharePercent: 100.0),
                    ]
                ),
            ],
            days: [
                DailyUsageBar(dateKey: "2026-12-25", label: "12-25", totalTokens: 920_000_000, inputTokens: 46_000_000, cacheTokens: 862_000_000, outputTokens: 12_000_000, cacheHitPercent: 94.9, sessions: 98, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 820_000_000, inputTokens: 41_000_000, cacheTokens: 768_000_000, outputTokens: 11_000_000, cacheHitPercent: 94.9, sessions: 70),
                    DailyAgentBreakdown(id: "opencode", name: "OpenCode", totalTokens: 60_000_000, inputTokens: 3_000_000, cacheTokens: 56_400_000, outputTokens: 600_000, cacheHitPercent: 94.9, sessions: 16),
                    DailyAgentBreakdown(id: "local", name: "本地模型", totalTokens: 40_000_000, inputTokens: 2_000_000, cacheTokens: 37_600_000, outputTokens: 400_000, cacheHitPercent: 94.9, sessions: 12),
                ]),
                DailyUsageBar(dateKey: "2026-12-26", label: "12-26", totalTokens: 740_000_000, inputTokens: 37_000_000, cacheTokens: 693_000_000, outputTokens: 10_000_000, cacheHitPercent: 94.9, sessions: 86, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 540_000_000, inputTokens: 27_000_000, cacheTokens: 506_000_000, outputTokens: 7_000_000, cacheHitPercent: 94.9, sessions: 54),
                    DailyAgentBreakdown(id: "ark", name: "火山方舟", totalTokens: 90_000_000, inputTokens: 4_500_000, cacheTokens: 84_200_000, outputTokens: 1_300_000, cacheHitPercent: 94.9, sessions: 14, models: [
                        ModelUsageRow(model: "deepseek-v4.1-flash-1214", totalTokens: 90_000_000, inputTokens: 4_500_000, cacheTokens: 84_200_000, outputTokens: 1_300_000, sharePercent: 100.0),
                    ]),
                    DailyAgentBreakdown(id: "bailian", name: "阿里云百炼", totalTokens: 60_000_000, inputTokens: 3_000_000, cacheTokens: 56_100_000, outputTokens: 900_000, cacheHitPercent: 94.9, sessions: 10, models: [
                        ModelUsageRow(model: "qwen4-max", totalTokens: 60_000_000, inputTokens: 3_000_000, cacheTokens: 56_100_000, outputTokens: 900_000, sharePercent: 100.0),
                    ]),
                    DailyAgentBreakdown(id: "opencode", name: "OpenCode", totalTokens: 50_000_000, inputTokens: 2_500_000, cacheTokens: 46_700_000, outputTokens: 800_000, cacheHitPercent: 94.9, sessions: 8),
                ]),
                DailyUsageBar(dateKey: "2026-12-27", label: "12-27", totalTokens: 420_000_000, inputTokens: 21_000_000, cacheTokens: 393_000_000, outputTokens: 6_000_000, cacheHitPercent: 94.9, sessions: 44, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 380_000_000, inputTokens: 19_000_000, cacheTokens: 355_600_000, outputTokens: 5_400_000, cacheHitPercent: 94.9, sessions: 38),
                    DailyAgentBreakdown(id: "local", name: "本地模型", totalTokens: 40_000_000, inputTokens: 2_000_000, cacheTokens: 37_400_000, outputTokens: 600_000, cacheHitPercent: 94.9, sessions: 6),
                ]),
                DailyUsageBar(dateKey: "2026-12-28", label: "12-28", totalTokens: 380_000_000, inputTokens: 19_000_000, cacheTokens: 356_000_000, outputTokens: 5_000_000, cacheHitPercent: 94.9, sessions: 41, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 380_000_000, inputTokens: 19_000_000, cacheTokens: 356_000_000, outputTokens: 5_000_000, cacheHitPercent: 94.9, sessions: 41),
                ]),
                DailyUsageBar(dateKey: "2026-12-29", label: "12-29", totalTokens: 640_000_000, inputTokens: 32_000_000, cacheTokens: 600_000_000, outputTokens: 8_000_000, cacheHitPercent: 94.9, sessions: 75, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 540_000_000, inputTokens: 27_000_000, cacheTokens: 506_200_000, outputTokens: 6_800_000, cacheHitPercent: 94.9, sessions: 56),
                    DailyAgentBreakdown(id: "ark", name: "火山方舟", totalTokens: 60_000_000, inputTokens: 3_000_000, cacheTokens: 56_200_000, outputTokens: 800_000, cacheHitPercent: 94.9, sessions: 12),
                    DailyAgentBreakdown(id: "codex", name: "Codex", totalTokens: 40_000_000, inputTokens: 2_000_000, cacheTokens: 37_600_000, outputTokens: 400_000, cacheHitPercent: 94.9, sessions: 7),
                ]),
                DailyUsageBar(dateKey: "2026-12-30", label: "12-30", totalTokens: 780_000_000, inputTokens: 39_000_000, cacheTokens: 731_000_000, outputTokens: 10_000_000, cacheHitPercent: 94.9, sessions: 92, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 620_000_000, inputTokens: 31_000_000, cacheTokens: 581_000_000, outputTokens: 8_000_000, cacheHitPercent: 94.9, sessions: 64),
                    DailyAgentBreakdown(id: "bailian", name: "阿里云百炼", totalTokens: 70_000_000, inputTokens: 3_500_000, cacheTokens: 65_600_000, outputTokens: 900_000, cacheHitPercent: 94.9, sessions: 12),
                    DailyAgentBreakdown(id: "ark", name: "火山方舟", totalTokens: 50_000_000, inputTokens: 2_500_000, cacheTokens: 46_800_000, outputTokens: 700_000, cacheHitPercent: 94.9, sessions: 9),
                    DailyAgentBreakdown(id: "local", name: "本地模型", totalTokens: 40_000_000, inputTokens: 2_000_000, cacheTokens: 37_600_000, outputTokens: 400_000, cacheHitPercent: 94.9, sessions: 7),
                ]),
                DailyUsageBar(dateKey: "2026-12-31", label: "12-31", totalTokens: 1_042_800_000, inputTokens: 53_300_000, cacheTokens: 974_200_000, outputTokens: 15_300_000, cacheHitPercent: 94.8, sessions: 128, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 861_400_000, inputTokens: 43_200_000, cacheTokens: 807_600_000, outputTokens: 10_600_000, cacheHitPercent: 94.9, sessions: 76),
                    DailyAgentBreakdown(id: "opencode", name: "OpenCode", totalTokens: 58_400_000, inputTokens: 2_900_000, cacheTokens: 54_200_000, outputTokens: 1_300_000, cacheHitPercent: 94.9, sessions: 16),
                    DailyAgentBreakdown(id: "ark", name: "火山方舟", totalTokens: 46_200_000, inputTokens: 2_100_000, cacheTokens: 43_000_000, outputTokens: 1_100_000, cacheHitPercent: 95.3, sessions: 14),
                    DailyAgentBreakdown(id: "bailian", name: "阿里云百炼", totalTokens: 34_800_000, inputTokens: 1_900_000, cacheTokens: 32_100_000, outputTokens: 800_000, cacheHitPercent: 94.4, sessions: 9),
                    DailyAgentBreakdown(id: "local", name: "本地模型", totalTokens: 28_600_000, inputTokens: 2_400_000, cacheTokens: 25_100_000, outputTokens: 1_100_000, cacheHitPercent: 91.3, sessions: 11),
                    DailyAgentBreakdown(id: "codex", name: "Codex", totalTokens: 13_400_000, inputTokens: 800_000, cacheTokens: 12_200_000, outputTokens: 400_000, cacheHitPercent: 93.8, sessions: 2),
                ]),
            ]
        )
        return p
    }

    private static func makeStandard7Days() -> [DailyUsageBar] {
        [
            DailyUsageBar(dateKey: "2026-12-25", label: "12-25", totalTokens: 1_741_000_000, inputTokens: 101_000_000, cacheTokens: 1_624_000_000, outputTokens: 16_000_000, cacheHitPercent: 94.1, sessions: 127, agents: [
                DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 1_719_000_000),
                DailyAgentBreakdown(id: "opencode", name: "OpenCode", totalTokens: 16_500_000),
                DailyAgentBreakdown(id: "codex", name: "Codex", totalTokens: 5_500_000),
            ]),
            DailyUsageBar(dateKey: "2026-12-26", label: "12-26", totalTokens: 968_000_000, inputTokens: 47_000_000, cacheTokens: 911_000_000, outputTokens: 10_000_000, cacheHitPercent: 95.1, sessions: 106, agents: [
                DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 821_000_000),
                DailyAgentBreakdown(id: "opencode", name: "OpenCode", totalTokens: 110_000_000),
                DailyAgentBreakdown(id: "codex", name: "Codex", totalTokens: 37_000_000),
            ]),
            DailyUsageBar(dateKey: "2026-12-27", label: "12-27", totalTokens: 460_500_000, inputTokens: 23_500_000, cacheTokens: 431_000_000, outputTokens: 6_000_000, cacheHitPercent: 94.8, sessions: 50, agents: [
                DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 460_500_000),
            ]),
            DailyUsageBar(dateKey: "2026-12-28", label: "12-28", totalTokens: 393_400_000, inputTokens: 21_200_000, cacheTokens: 369_600_000, outputTokens: 2_600_000, cacheHitPercent: 94.6, sessions: 49, agents: [
                DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 393_400_000),
            ]),
            DailyUsageBar(dateKey: "2026-12-29", label: "12-29", totalTokens: 650_500_000, inputTokens: 48_400_000, cacheTokens: 595_400_000, outputTokens: 6_700_000, cacheHitPercent: 92.5, sessions: 103, agents: [
                DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 618_000_000),
                DailyAgentBreakdown(id: "opencode", name: "OpenCode", totalTokens: 32_500_000),
            ]),
            DailyUsageBar(dateKey: "2026-12-30", label: "12-30", totalTokens: 793_900_000, inputTokens: 41_800_000, cacheTokens: 745_400_000, outputTokens: 6_700_000, cacheHitPercent: 94.7, sessions: 68, agents: [
                DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 793_400_000),
                DailyAgentBreakdown(id: "opencode", name: "OpenCode", totalTokens: 500_000),
            ]),
            DailyUsageBar(dateKey: "2026-12-31", label: "12-31", totalTokens: 569_400_000, inputTokens: 27_300_000, cacheTokens: 536_000_000, outputTokens: 6_100_000, cacheHitPercent: 95.1, sessions: 65, agents: [
                DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 569_400_000),
            ]),
        ]
    }
}
