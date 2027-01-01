import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import SwiftUI

struct MotionFrameTelemetry: Codable {
    let tMs: Int
    let panelHeightPt: Double
    let panelMaxYPt: Double
    let brandRectMinYPt: Double
    let brandPixelTopPx: Int
    let maxOverlapPt: Double
    let progress: Double
}

struct MotionCaseSummary: Codable {
    let id: String
    let label: String
    let passed: Bool
    let videoFile: String
    let filmstripFile: String
    let jsonFile: String
    let frameCount: Int
    let distinctHeights: Int
    let maxBrandDriftPx: Int
    let maxBrandRectDriftPt: Double
    let maxPanelTopDriftPt: Double
    let maxOverlapPt: Double
    let monotonicOk: Bool
    let notes: [String]
}

private struct MotionJSONReport: Codable {
    let summary: MotionCaseSummary
    let frames: [MotionFrameTelemetry]
}

enum MotionMonotonicity {
    case expanding
    case collapsing
    case any
}

struct E2EFrameRecord: Codable {
    let caseId: String
    let label: String
    let file: String
    let menuBarTitle: String
    let menuBarHasAlert: Bool
    let widthPt: Double
    let heightPt: Double
    let contrastOk: Bool
    let invariantsOk: Bool
    let assertionsPassed: Bool
    let notes: [String]
}

struct E2EManifest: Codable {
    let shard: String
    let totalCases: Int
    let passedCases: Int
    let failedCases: Int
    let generatedAt: String
    let coveredTargets: [String]
    let missingTargets: [String]
    let frames: [E2EFrameRecord]
    let motionCases: [MotionCaseSummary]
}

/// Hosts PopoverView inside a real offscreen NonActivatingPanel + FirstMouseHostingView and
/// dispatches synthetic AppKit NSEvents (mouseMoved, leftMouseDown, leftMouseUp) directly to
/// `panel.sendEvent` — zero physical cursor movement, zero focus stealing, zero `fittingSize` cheats.
@MainActor
private final class E2EPanelHarness {
    let store: QuotaStore
    let uiState: PopoverUIState
    let panel: NonActivatingPanel
    let fxView: NSVisualEffectView
    let hostingView: FirstMouseHostingView<PopoverView>
    let panelWidth: CGFloat = 404
    let maxContentHeight: CGFloat

    var targetRects: [String: CGRect] = [:]
    var lastDismissReason: PopoverDismissReason? = nil
    var clickedTargets: Set<String> = []
    var baselineBrandOrigin: CGPoint? = nil

    private var anchorTopY: CGFloat
    private let resizeCoordinator = PanelResizeCoordinator()
    private var currentScheme: ColorScheme = .light
    private var eventSeq: TimeInterval = 1.0
    private var enteredTrackingAreas: [ObjectIdentifier: (owner: AnyObject, trackingNumber: Int)] = [:]

    init(
        store: QuotaStore,
        uiState: PopoverUIState,
        scheme: ColorScheme = .light,
        maxContentHeight: CGFloat = 720
    ) {
        self.store = store
        self.uiState = uiState
        self.currentScheme = scheme
        self.maxContentHeight = maxContentHeight

        let initialH = min(maxContentHeight, 560)
        let rect = NSRect(x: -16000, y: -16000, width: panelWidth, height: initialH)
        self.anchorTopY = rect.maxY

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
        self.panel.acceptsMouseMovedEvents = true
        self.panel.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)

        let fx = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: initialH))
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
        self.resizeCoordinator.attach(
            panel: self.panel,
            hostingView: self.hostingView,
            anchorTopY: self.anchorTopY,
            maxContentHeight: self.maxContentHeight
        )

        rebuildRootView()
        self.panel.orderFrontRegardless()
        self.panel.makeKey()
        pump(0.18)
        if let brand = targetRects["header.brand"] {
            baselineBrandOrigin = brand.origin
        }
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
        pump(0.10)
    }

    /// Uses the EXACT production `PanelResizeCoordinator` driven solely by `PopoverView.onHeightChange`.
    private func applyHeight(_ h: CGFloat) {
        resizeCoordinator.maxContentHeight = maxContentHeight
        resizeCoordinator.anchorTopY = anchorTopY
        resizeCoordinator.applyHeight(h)
    }

    func waitForMotionSettle(timeout: TimeInterval = 0.8) {
        _ = waitUntil(timeout: timeout) { !self.uiState.motion.isAnimating() }
        pump(0.08)
    }

    /// Scans the live `hostingView` bitmap top-left badge column to measure actual rendered pixel Y
    /// of the brand mark top edge (catches vertical bounce inside `NSHostingView` even when relative
    /// SwiftUI coordinates stay `(14, 14)`).
    static func detectBrandPixelTop(in rep: NSBitmapImageRep, darkMode: Bool) -> Int? {
        let w = rep.pixelsWide
        let h = rep.pixelsHigh
        guard w >= 90, h >= 90 else { return nil }
        let xStart = 32
        let xEnd = min(w - 1, 68)
        let yEnd = min(h - 1, 96)
        if let base = rep.bitmapData, rep.bitsPerPixel == 32, rep.samplesPerPixel == 4 {
            let bpr = rep.bytesPerRow
            for y in 4..<yEnd {
                var badgeHits = 0
                let row = base + y * bpr
                for x in xStart..<xEnd {
                    let px = row + x * 4
                    let r = Double(px[0]) / 255.0
                    let g = Double(px[1]) / 255.0
                    let b = Double(px[2]) / 255.0
                    let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    if darkMode ? (lum > 0.78) : (lum < 0.25) {
                        badgeHits += 1
                    }
                }
                if badgeHits >= 16 {
                    return y
                }
            }
            return nil
        }
        for y in 4..<yEnd {
            var badgeHits = 0
            for x in xStart..<xEnd {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let lum = 0.2126 * Double(c.redComponent) + 0.7152 * Double(c.greenComponent) + 0.0722 * Double(c.blueComponent)
                if darkMode ? (lum > 0.78) : (lum < 0.25) {
                    badgeHits += 1
                }
            }
            if badgeHits >= 16 {
                return y
            }
        }
        return nil
    }

    private func computeMaxOverlapPt() -> Double {
        guard !uiState.isSettingsOpen else { return 0.0 }
        var maxOv = 0.0
        if let divider = targetRects["usage.divider"], let trend = targetRects["trend.section"] {
            let rowEntries = targetRects
                .filter { $0.key.hasPrefix("usage.row.") && $0.value.height > 2 }
                .sorted { $0.value.minY < $1.value.minY }
            for i in 0..<rowEntries.count {
                let (key, r) = rowEntries[i]
                let aid = String(key.dropFirst("usage.row.".count))
                maxOv = max(maxOv, Double(r.maxY - divider.minY))
                if i + 1 < rowEntries.count {
                    let nextR = rowEntries[i + 1].value
                    maxOv = max(maxOv, Double(r.maxY - nextR.minY))
                    if let d = targetRects["usage.models.\(aid)"], d.height > 1 {
                        maxOv = max(maxOv, Double(d.maxY - nextR.minY))
                    }
                } else if let d = targetRects["usage.models.\(aid)"], d.height > 1 {
                    maxOv = max(maxOv, Double(d.maxY - divider.minY))
                }
            }
            maxOv = max(maxOv, Double(divider.maxY - trend.minY))
        }
        // Check quota drawer non-overlap against next quota row.
        let quotaExpandEntries = targetRects
            .filter { $0.key.hasPrefix("quota.expand.") && $0.value.height > 2 }
            .sorted { $0.value.minY < $1.value.minY }
        for i in 0..<quotaExpandEntries.count {
            let qid = String(quotaExpandEntries[i].key.dropFirst("quota.expand.".count))
            if i + 1 < quotaExpandEntries.count,
               let d = targetRects["quota.drawer.\(qid)"], d.height > 1 {
                let nextMinY = quotaExpandEntries[i + 1].value.minY
                maxOv = max(maxOv, Double(d.maxY - nextMinY))
            }
        }
        return max(0.0, maxOv)
    }

    private func snapshotLiveHostingRep() -> NSBitmapImageRep? {
        hostingView.layoutSubtreeIfNeeded()
        guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) else {
            return nil
        }
        hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
        return rep
    }

    /// Records a real offscreen 60fps motion sequence to H.264 `motion.mp4`, contact-sheet `filmstrip@2x.png`,
    /// and `motion.json` telemetry — ZERO screen recording, ZERO cursor movement.
    func recordMotion(
        id: String,
        label: String,
        dirURL: URL,
        relDir: String,
        durationSec: Double = 0.32,
        expectMonotonic: MotionMonotonicity = .expanding,
        expectIntermediateFrames: Bool = true,
        progressKey: String? = nil,
        midAction: ((Int) -> Void)? = nil,
        trigger: () -> Void
    ) -> MotionCaseSummary {
        let fm = FileManager.default
        try? fm.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let darkMode = (currentScheme == .dark)
        var rawFrames: [(tMs: Int, rep: NSBitmapImageRep, telemetry: MotionFrameTelemetry)] = []

        func sample(tMs: Int) {
            guard let rep = snapshotLiveHostingRep() else { return }
            let brandPx = Self.detectBrandPixelTop(in: rep, darkMode: darkMode) ?? -1
            let brandRectY = Double(targetRects["header.brand"]?.minY ?? -1)
            let ov = computeMaxOverlapPt()
            let prog = progressKey.map { Double(uiState.motion.progress(for: $0)) } ?? 0.0
            let tel = MotionFrameTelemetry(
                tMs: tMs,
                panelHeightPt: Double(panel.frame.height),
                panelMaxYPt: Double(panel.frame.maxY),
                brandRectMinYPt: brandRectY,
                brandPixelTopPx: brandPx,
                maxOverlapPt: ov,
                progress: prog
            )
            rawFrames.append((tMs, rep, tel))
        }

        // Frame 0 (before click)
        let prevManual = uiState.motion.manualClockMode
        let baseClock: TimeInterval = 1000.0
        uiState.motion.manualClockMode = true
        uiState.motion.currentTimeOverride = baseClock
        defer {
            uiState.motion.manualClockMode = prevManual
            uiState.motion.currentTimeOverride = nil
        }

        pump(0.05)
        sample(tMs: 0)
        let baselineH = panel.frame.height
        let baselineMaxY = panel.frame.maxY
        let baselineBrandPx = rawFrames.first?.telemetry.brandPixelTopPx ?? -1
        let baselineBrandRectY = rawFrames.first?.telemetry.brandRectMinYPt ?? 14.0

        trigger()
        // Allow initial ExpandableDrawer measurement pass at t=0 before stepping progress.
        pump(0.025)

        var midFired = false
        let fps = 60
        let totalFrames = Int(ceil(durationSec * Double(fps)))
        for frameIdx in 1...totalFrames {
            let simNow = baseClock + Double(frameIdx) / Double(fps)
            let tMs = Int((Double(frameIdx) * 1000.0 / Double(fps)).rounded())
            uiState.motion.step(at: simNow)
            pump(0.016)
            if !midFired, let mid = midAction, frameIdx >= 5 {
                midFired = true
                mid(tMs)
                pump(0.012)
            }
            hostingView.layoutSubtreeIfNeeded()
            sample(tMs: tMs)
        }

        let tels = rawFrames.map(\.telemetry)
        let heights = tels.map { Int($0.panelHeightPt.rounded()) }
        let distinctHeights = Set(heights).count
        let maxBrandDriftPx = tels.reduce(0) { acc, t in
            guard baselineBrandPx >= 0, t.brandPixelTopPx >= 0 else { return max(acc, 999) }
            return max(acc, abs(t.brandPixelTopPx - baselineBrandPx))
        }
        let maxBrandRectDriftPt = tels.reduce(0.0) { acc, t in
            max(acc, abs(t.brandRectMinYPt - baselineBrandRectY))
        }
        let maxPanelTopDriftPt = tels.reduce(0.0) { acc, t in
            max(acc, abs(t.panelMaxYPt - Double(baselineMaxY)))
        }
        let maxOverlapPt = tels.reduce(0.0) { max($0, $1.maxOverlapPt) }

        var monotonicOk = true
        if expectMonotonic == .expanding {
            for i in 1..<heights.count where heights[i] < heights[i - 1] - 1 {
                monotonicOk = false
            }
        } else if expectMonotonic == .collapsing {
            for i in 1..<heights.count where heights[i] > heights[i - 1] + 1 {
                monotonicOk = false
            }
        }

        // Fixed-height top-aligned @2x canvas so MP4 shows growth strictly downward with zero scaling.
        let canvasWPx = 880
        let maxRepH = rawFrames.map(\.rep.pixelsHigh).max() ?? 1200
        let canvasHPx = ((maxRepH + 96) + 1) & ~1 // even H.264 dimension

        let videoURL = dirURL.appendingPathComponent("motion.mp4")
        let videoOk = MotionMediaExporter.writeMP4(
            frames: rawFrames.map { (tMs: $0.tMs, rep: $0.rep) },
            canvasSize: (canvasWPx, canvasHPx),
            darkMode: darkMode,
            outURL: videoURL
        )

        let filmURL = dirURL.appendingPathComponent("filmstrip@2x.png")
        let filmOk = MotionMediaExporter.writeFilmstrip(
            frames: rawFrames,
            targetMs: [0, 40, 80, 120, 160, 200, 280],
            canvasSize: (canvasWPx, canvasHPx),
            darkMode: darkMode,
            outURL: filmURL
        )

        let intermediatesOk = !expectIntermediateFrames || distinctHeights >= 3
        var notes: [String] = [
            "frames=\(rawFrames.count) heights=\(Int(baselineH))->\(heights.last ?? 0) distinct=\(distinctHeights)",
            "brandPx=\(baselineBrandPx) maxDriftPx=\(maxBrandDriftPx) rectDrift=\(String(format: "%.2f", maxBrandRectDriftPt))pt",
            "topDrift=\(String(format: "%.2f", maxPanelTopDriftPt))pt maxOverlap=\(String(format: "%.2f", maxOverlapPt))pt",
            "monotonic=\(monotonicOk) video=\(videoOk) filmstrip=\(filmOk)",
        ]
        let passed = videoOk && filmOk
            && rawFrames.count >= 8
            && intermediatesOk
            && maxBrandDriftPx == 0
            && maxBrandRectDriftPt <= 0.15
            && maxPanelTopDriftPt <= 0.1
            && maxOverlapPt <= 0.5
            && monotonicOk

        if !passed {
            notes.append("MOTION GATE FAILED")
        }

        let summary = MotionCaseSummary(
            id: id,
            label: label,
            passed: passed,
            videoFile: "\(relDir)/motion.mp4",
            filmstripFile: "\(relDir)/filmstrip@2x.png",
            jsonFile: "\(relDir)/motion.json",
            frameCount: rawFrames.count,
            distinctHeights: distinctHeights,
            maxBrandDriftPx: maxBrandDriftPx,
            maxBrandRectDriftPt: maxBrandRectDriftPt,
            maxPanelTopDriftPt: maxPanelTopDriftPt,
            maxOverlapPt: maxOverlapPt,
            monotonicOk: monotonicOk,
            notes: notes
        )

        let report = MotionJSONReport(summary: summary, frames: tels)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(report) {
            try? data.write(to: dirURL.appendingPathComponent("motion.json"), options: .atomic)
        }
        return summary
    }

    /// Returns the actual live panel height (NEVER polls `fittingSize`).
    var currentHeight: CGFloat {
        panel.frame.height
    }

    func drainQueuedEvents() {
        var safety = 0
        while safety < 64,
              let ev = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) {
            NSApp.sendEvent(ev)
            safety += 1
        }
    }

    /// Runs the main RunLoop WITHOUT polling `fittingSize` or forcing panel resize.
    func pump(_ seconds: TimeInterval = 0.08) {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            hostingView.layoutSubtreeIfNeeded()
            drainQueuedEvents()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        } while Date() < deadline
        hostingView.layoutSubtreeIfNeeded()
    }

    func waitUntil(timeout: TimeInterval = 1.5, _ cond: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            pump(0.025)
        }
        return cond()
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

    private func collectTrackingAreas(in view: NSView) -> [(NSView, NSTrackingArea)] {
        var out: [(NSView, NSTrackingArea)] = view.trackingAreas.map { (view, $0) }
        for sub in view.subviews {
            out.append(contentsOf: collectTrackingAreas(in: sub))
        }
        return out
    }

    private func dispatchTrackingAreaHover(at winPt: CGPoint) {
        let areas = collectTrackingAreas(in: hostingView)
        var stillInside = Set<ObjectIdentifier>()

        // 1. Exit any previously entered tracking area no longer containing winPt (or removed from tree).
        for (view, area) in areas {
            let localPt = view.convert(winPt, from: nil)
            let bounds = area.options.contains(.inVisibleRect) ? view.visibleRect : area.rect
            let inside = bounds.contains(localPt)
            if inside {
                stillInside.insert(ObjectIdentifier(area))
            }
        }

        for (oid, info) in Array(enteredTrackingAreas) where !stillInside.contains(oid) {
            if let exitEv = NSEvent.enterExitEvent(
                with: .mouseExited,
                location: winPt,
                modifierFlags: [],
                timestamp: nextTimestamp(),
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: Int(eventSeq * 100),
                trackingNumber: info.trackingNumber,
                userData: nil
            ), let resp = info.owner as? NSResponder {
                resp.mouseExited(with: exitEv)
            }
            enteredTrackingAreas.removeValue(forKey: oid)
        }

        // 2. Enter / move inside matching tracking areas.
        for (_, area) in areas {
            let oid = ObjectIdentifier(area)
            guard stillInside.contains(oid), let owner = area.owner else { continue }
            if enteredTrackingAreas[oid] == nil {
                enteredTrackingAreas[oid] = (owner: owner, trackingNumber: area.hash)
                if let enterEv = NSEvent.enterExitEvent(
                    with: .mouseEntered,
                    location: winPt,
                    modifierFlags: [],
                    timestamp: nextTimestamp(),
                    windowNumber: panel.windowNumber,
                    context: nil,
                    eventNumber: Int(eventSeq * 100),
                    trackingNumber: area.hash,
                    userData: nil
                ), let resp = owner as? NSResponder {
                    resp.mouseEntered(with: enterEv)
                }
            }
            if area.options.contains(.mouseMoved),
               let mvEv = makeMouseEvent(type: .mouseMoved, winPt: winPt, clickCount: 0, pressure: 0.0),
               let resp = owner as? NSResponder {
                resp.mouseMoved(with: mvEv)
            }
        }
    }

    @discardableResult
    func moveToPoint(_ popoverPt: CGPoint) -> Bool {
        pump(0.03)
        let winPt = windowPoint(for: popoverPt)
        guard hostingView.hitTest(winPt) != nil else { return false }
        if let moveEv = makeMouseEvent(type: .mouseMoved, winPt: winPt, clickCount: 0, pressure: 0.0) {
            panel.sendEvent(moveEv)
        }
        dispatchTrackingAreaHover(at: winPt)
        pump(0.06)
        return true
    }

    @discardableResult
    func moveTo(_ targetId: String) -> Bool {
        pump(0.03)
        guard let rect = targetRects[targetId], rect.width > 1, rect.height > 1 else {
            return false
        }
        return moveToPoint(CGPoint(x: rect.midX, y: rect.midY))
    }

    @discardableResult
    func clickPoint(_ popoverPt: CGPoint, settle: TimeInterval = 0.14) -> (ok: Bool, reason: String) {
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

        panel.sendEvent(moveEv)
        NSApp.postEvent(upEv, atStart: false)
        panel.sendEvent(downEv)
        drainQueuedEvents()
        if settle > 0 {
            pump(settle)
            if uiState.motion.isAnimating() {
                waitForMotionSettle(timeout: 0.6)
            }
        }
        return (true, "clicked popover=(\(Int(popoverPt.x)),\(Int(popoverPt.y)))")
    }

    @discardableResult
    func click(_ targetId: String, settle: TimeInterval = 0.14) -> (ok: Bool, reason: String) {
        pump(0.04)
        guard let rect = targetRects[targetId], rect.width > 1, rect.height > 1 else {
            let keys = targetRects.keys.sorted().joined(separator: ",")
            return (false, "missing target '\(targetId)' (known: \(keys))")
        }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let res = clickPoint(center, settle: settle)
        if res.ok {
            clickedTargets.insert(targetId)
        }
        return (res.ok, "\(targetId) rect=(\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width))x\(Int(rect.height))) -> \(res.reason)")
    }

    func findScrollView(in view: NSView) -> NSScrollView? {
        if let sv = view as? NSScrollView { return sv }
        for sub in view.subviews {
            if let found = findScrollView(in: sub) { return found }
        }
        return nil
    }

    @discardableResult
    func scrollToBottom() -> Bool {
        pump(0.06)
        guard let sv = findScrollView(in: hostingView),
              let doc = sv.documentView else { return false }
        let maxY = max(0, doc.frame.height - sv.contentView.bounds.height)
        sv.contentView.scroll(to: NSPoint(x: 0, y: doc.isFlipped ? maxY : 0))
        sv.reflectScrolledClipView(sv.contentView)
        pump(0.12)
        return true
    }

    @discardableResult
    func scrollToShowTarget(_ targetId: String) -> Bool {
        pump(0.04)
        guard let sv = findScrollView(in: hostingView),
              let doc = sv.documentView,
              let rect = targetRects[targetId],
              let vp = targetRects["cards.viewport"] else { return false }
        let currentOriginY = sv.contentView.bounds.origin.y
        let docHeight = doc.frame.height
        let viewHeight = sv.contentView.bounds.height
        let maxOffset = max(0, docHeight - viewHeight)
        if rect.minY >= vp.minY + 4 && rect.maxY <= vp.maxY - 4 {
            return true
        }
        let delta = rect.midY - vp.midY
        let targetY = max(0, min(maxOffset, currentOriginY + (doc.isFlipped ? delta : -delta)))
        sv.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        sv.reflectScrolledClipView(sv.contentView)
        pump(0.12)
        return true
    }

    /// Strict layout geometry invariants enforced on EVERY captured frame.
    func checkLayoutInvariants(expectScrollable: Bool = false) -> (ok: Bool, notes: [String]) {
        var ok = true
        var notes: [String] = []

        // 1. Brand icon strictly pinned at (14, 14) with <= 0.15pt drift.
        if let brand = targetRects["header.brand"] {
            let base = baselineBrandOrigin ?? CGPoint(x: 14.0, y: 14.0)
            let dx = abs(brand.minX - base.x)
            let dy = abs(brand.minY - base.y)
            if dx > 0.15 || dy > 0.15 {
                ok = false
                notes.append(String(format: "INVARIANT FAIL header.brand drifted (%.2f,%.2f) vs (%.2f,%.2f)", brand.minX, brand.minY, base.x, base.y))
            }
        } else {
            ok = false
            notes.append("INVARIANT FAIL header.brand rect missing")
        }

        // 2. Panel height must never exceed maxContentHeight.
        if panel.frame.height > maxContentHeight + 1.0 {
            ok = false
            notes.append("INVARIANT FAIL panel.height=\(Int(panel.frame.height)) > max=\(Int(maxContentHeight))")
        }

        // 3. Usage card row / model-drawer / divider / trend non-overlap checks (when visible & un-scrolled).
        if !uiState.isSettingsOpen,
           !expectScrollable,
           let divider = targetRects["usage.divider"],
           let trend = targetRects["trend.section"] {
            let rowEntries = targetRects
                .filter { $0.key.hasPrefix("usage.row.") && $0.value.height > 2 }
                .sorted { $0.value.minY < $1.value.minY }

            for i in 0..<rowEntries.count {
                let (key, r) = rowEntries[i]
                let agentId = String(key.dropFirst("usage.row.".count))
                if r.maxY > divider.minY + 0.5 {
                    ok = false
                    notes.append(String(format: "INVARIANT FAIL %@ maxY=%.1f > divider.minY=%.1f", key, r.maxY, divider.minY))
                }
                if i + 1 < rowEntries.count {
                    let (nextKey, nextR) = rowEntries[i + 1]
                    if r.maxY > nextR.minY + 0.5 {
                        ok = false
                        notes.append(String(format: "INVARIANT FAIL %@ maxY=%.1f > %@ minY=%.1f", key, r.maxY, nextKey, nextR.minY))
                    }
                    if let drawer = targetRects["usage.models.\(agentId)"], drawer.height > 1,
                       uiState.expandedAgentId == agentId {
                        if drawer.maxY > nextR.minY + 0.5 {
                            ok = false
                            notes.append(String(format: "INVARIANT FAIL usage.models.%@ maxY=%.1f > %@ minY=%.1f", agentId, drawer.maxY, nextKey, nextR.minY))
                        }
                    }
                } else if let drawer = targetRects["usage.models.\(agentId)"], drawer.height > 1,
                          uiState.expandedAgentId == agentId {
                    if drawer.maxY > divider.minY + 0.5 {
                        ok = false
                        notes.append(String(format: "INVARIANT FAIL usage.models.%@ maxY=%.1f > divider.minY=%.1f", agentId, drawer.maxY, divider.minY))
                    }
                }
            }

            if divider.maxY > trend.minY + 0.5 {
                ok = false
                notes.append(String(format: "INVARIANT FAIL divider.maxY=%.1f > trend.minY=%.1f", divider.maxY, trend.minY))
            }
            if let vp = targetRects["cards.viewport"], vp.height > 20, trend.maxY > vp.maxY + 2.0 {
                ok = false
                notes.append(String(format: "INVARIANT FAIL trend.maxY=%.1f clipped by viewport.maxY=%.1f", trend.maxY, vp.maxY))
            }
        } else if !uiState.isSettingsOpen,
                  expectScrollable,
                  let divider = targetRects["usage.divider"],
                  let trend = targetRects["trend.section"] {
            // Even when scrolling is enabled, internal card non-overlap invariants STILL strictly hold!
            let rowEntries = targetRects
                .filter { $0.key.hasPrefix("usage.row.") && $0.value.height > 2 }
                .sorted { $0.value.minY < $1.value.minY }
            for i in 0..<rowEntries.count {
                let (key, r) = rowEntries[i]
                let agentId = String(key.dropFirst("usage.row.".count))
                if r.maxY > divider.minY + 0.5 {
                    ok = false
                    notes.append(String(format: "INVARIANT FAIL [scroll] %@ maxY=%.1f > divider.minY=%.1f", key, r.maxY, divider.minY))
                }
                if i + 1 < rowEntries.count {
                    let (nextKey, nextR) = rowEntries[i + 1]
                    if r.maxY > nextR.minY + 0.5 {
                        ok = false
                        notes.append(String(format: "INVARIANT FAIL [scroll] %@ maxY=%.1f > %@ minY=%.1f", key, r.maxY, nextKey, nextR.minY))
                    }
                    if let drawer = targetRects["usage.models.\(agentId)"], drawer.height > 1,
                       uiState.expandedAgentId == agentId, drawer.maxY > nextR.minY + 0.5 {
                        ok = false
                        notes.append(String(format: "INVARIANT FAIL [scroll] usage.models.%@ maxY=%.1f > %@ minY=%.1f", agentId, drawer.maxY, nextKey, nextR.minY))
                    }
                }
            }
            if divider.maxY > trend.minY + 0.5 {
                ok = false
                notes.append(String(format: "INVARIANT FAIL [scroll] divider.maxY=%.1f > trend.minY=%.1f", divider.maxY, trend.minY))
            }
        }

        return (ok, notes)
    }

    /// Captures the EXACT live FirstMouseHostingView frame composited under a simulated menu bar strip.
    /// NO `fittingSize` resizing and NO fallback render of a fresh `PopoverView`.
    func capture(
        caseId: String,
        label: String,
        file: String,
        outURL: URL,
        assertionsPassed: Bool,
        notes: [String],
        expectScrollable: Bool = false
    ) -> E2EFrameRecord {
        pump(0.10)
        let inv = checkLayoutInvariants(expectScrollable: expectScrollable)
        let scheme = currentScheme
        let summary = StatusBarController.computeMenuBarSummary(payload: store.payload, settings: store.settings)
        let trayIcon = StatusBarController.makeTrayIcon(alert: summary.hasAlert)
        let liveH = panel.frame.height

        hostingView.layoutSubtreeIfNeeded()
        var popoverNSImage: NSImage? = nil
        if let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) {
            hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
            let img = NSImage(size: hostingView.bounds.size)
            img.addRepresentation(rep)
            popoverNSImage = img
        }

        var contrastOk = false
        var widthPt = 440.0
        var heightPt = Double(liveH)
        var finalNotes = notes + inv.notes

        guard let liveImg = popoverNSImage else {
            finalNotes.append("CAPTURE FAIL: bitmapImageRepForCachingDisplay returned nil")
            return E2EFrameRecord(
                caseId: caseId,
                label: label,
                file: file,
                menuBarTitle: summary.title.trimmingCharacters(in: .whitespaces),
                menuBarHasAlert: summary.hasAlert,
                widthPt: widthPt,
                heightPt: heightPt,
                contrastOk: false,
                invariantsOk: inv.ok,
                assertionsPassed: false,
                notes: finalNotes
            )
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

            Image(nsImage: liveImg)
                .resizable()
                .interpolation(.high)
                .frame(width: panelWidth, height: liveH)
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 18)
        }
        .background(bg)
        .environment(\.colorScheme, scheme)

        let renderer = ImageRenderer(content: composed)
        renderer.scale = 2.0

        if let nsImage = renderer.nsImage,
           let tiff = nsImage.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            let dest = outURL.appendingPathComponent(file)
            try? png.write(to: dest, options: .atomic)
            contrastOk = E2EHarness.hasVisibleContent(in: rep)
            widthPt = Double(nsImage.size.width)
            heightPt = Double(liveH)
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
            invariantsOk: inv.ok,
            assertionsPassed: assertionsPassed && inv.ok,
            notes: finalNotes
        )
    }
}

private enum MotionMediaExporter {
    static func compositeFrame(
        rep: NSBitmapImageRep,
        canvasSize: (Int, Int),
        darkMode: Bool
    ) -> CGImage? {
        let (cw, ch) = canvasSize
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: cw,
            height: ch,
            bitsPerComponent: 8,
            bytesPerRow: cw * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return nil }

        // Background fills entire fixed canvas (top-aligned popover grows strictly downward).
        if darkMode {
            ctx.setFillColor(red: 0.11, green: 0.12, blue: 0.16, alpha: 1.0)
        } else {
            ctx.setFillColor(red: 0.90, green: 0.92, blue: 0.96, alpha: 1.0)
        }
        ctx.fill(CGRect(x: 0, y: 0, width: cw, height: ch))

        // Top anchor gap (36px = 18pt top margin).
        if let cg = rep.cgImage {
            let drawW = CGFloat(rep.pixelsWide)
            let drawH = CGFloat(rep.pixelsHigh)
            let x = (CGFloat(cw) - drawW) / 2.0
            let y = CGFloat(ch) - 36.0 - drawH // CGContext origin is bottom-left
            ctx.draw(cg, in: CGRect(x: x, y: y, width: drawW, height: drawH))
        }
        return ctx.makeImage()
    }

    static func writeMP4(
        frames: [(tMs: Int, rep: NSBitmapImageRep)],
        canvasSize: (Int, Int),
        darkMode: Bool,
        outURL: URL,
        fps: Int32 = 60
    ) -> Bool {
        guard !frames.isEmpty else { return false }
        let (cw, ch) = canvasSize
        try? FileManager.default.removeItem(at: outURL)

        guard let writer = try? AVAssetWriter(outputURL: outURL, fileType: .mp4) else {
            return false
        }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: cw,
            AVVideoHeightKey: ch,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32ARGB),
                kCVPixelBufferWidthKey as String: cw,
                kCVPixelBufferHeightKey as String: ch,
            ]
        )
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

        let cs = CGColorSpaceCreateDeviceRGB()
        var appendedCount: Int64 = 0
        for f in frames {
            guard let cg = compositeFrame(rep: f.rep, canvasSize: canvasSize, darkMode: darkMode) else { continue }
            var pbOut: CVPixelBuffer? = nil
            guard let pool = adaptor.pixelBufferPool,
                  CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut) == kCVReturnSuccess,
                  let pb = pbOut else { continue }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb),
               let ctx = CGContext(
                   data: base,
                   width: cw,
                   height: ch,
                   bitsPerComponent: 8,
                   bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                   space: cs,
                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
               ) {
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cw, height: ch))
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            let pts = CMTime(value: appendedCount, timescale: fps)

            var waits = 0
            while !input.isReadyForMoreMediaData && waits < 100 {
                Thread.sleep(forTimeInterval: 0.005)
                waits += 1
            }
            if !adaptor.append(pb, withPresentationTime: pts) {
                writer.cancelWriting()
                return false
            }
            appendedCount += 1
        }

        writer.endSession(atSourceTime: CMTime(value: appendedCount, timescale: fps))
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        _ = sem.wait(timeout: .now() + 10.0)
        return writer.status == .completed
    }

    static func writeFilmstrip(
        frames: [(tMs: Int, rep: NSBitmapImageRep, telemetry: MotionFrameTelemetry)],
        targetMs: [Int],
        canvasSize: (Int, Int),
        darkMode: Bool,
        outURL: URL
    ) -> Bool {
        guard !frames.isEmpty else { return false }
        let selected = targetMs.map { tgt in
            frames.min(by: { abs($0.tMs - tgt) < abs($1.tMs - tgt) })!
        }

        let tileW: CGFloat = 220
        let aspect = CGFloat(canvasSize.1) / CGFloat(max(1, canvasSize.0))
        let tileH = (tileW * aspect).rounded()
        let labelH: CGFloat = 34
        let gap: CGFloat = 8
        let totalW = CGFloat(selected.count) * tileW + CGFloat(selected.count + 1) * gap
        let totalH = tileH + labelH + gap * 2

        let img = NSImage(size: NSSize(width: totalW, height: totalH), flipped: false) { _ in
            (darkMode ? NSColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1) : NSColor(red: 0.93, green: 0.94, blue: 0.97, alpha: 1)).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: 0, width: totalW, height: totalH)).fill()

            for (idx, item) in selected.enumerated() {
                let x = gap + CGFloat(idx) * (tileW + gap)
                let y = gap + labelH
                if let cg = compositeFrame(rep: item.rep, canvasSize: canvasSize, darkMode: darkMode) {
                    let nsTile = NSImage(cgImage: cg, size: NSSize(width: tileW, height: tileH))
                    nsTile.draw(in: NSRect(x: x, y: y, width: tileW, height: tileH))
                }
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold),
                    .foregroundColor: darkMode ? NSColor.white : NSColor.black,
                ]
                let subAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular),
                    .foregroundColor: darkMode ? NSColor(white: 0.72, alpha: 1) : NSColor(white: 0.35, alpha: 1),
                ]
                let title = "t=\(item.tMs)ms · H=\(Int(item.telemetry.panelHeightPt))pt"
                let sub = "brandY=\(item.telemetry.brandPixelTopPx)px · ov=\(String(format: "%.1f", item.telemetry.maxOverlapPt))pt"
                (title as NSString).draw(at: NSPoint(x: x + 4, y: gap + 16), withAttributes: attrs)
                (sub as NSString).draw(at: NSPoint(x: x + 4, y: gap + 2), withAttributes: subAttrs)
            }
            return true
        }

        guard let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            return false
        }
        do {
            try png.write(to: outURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

@MainActor
enum E2EHarness {
    static let shard1RequiredTargets: [String] = [
        "header.mode_pill", "dropdown.auto", "dropdown.icon_only",
        "dropdown.pin.agy_gemini", "dropdown.pin.agy_claude", "dropdown.pin.codex",
        "dropdown.pin.opencode", "dropdown.pin.ark", "dropdown.pin.bailian",
        "quota.pin.agy_gemini", "quota.pin.agy_claude", "quota.pin.codex",
        "quota.pin.opencode", "quota.pin.ark", "quota.pin.bailian",
        "quota.relogin.agy_gemini", "quota.relogin.agy_claude", "quota.relogin.codex",
        "quota.relogin.opencode", "quota.relogin.ark", "quota.relogin.bailian",
    ]

    static let shard2RequiredTargets: [String] = [
        "header.refresh", "header.settings",
        "quota.expand.agy_gemini", "quota.expand.agy_claude", "quota.expand.codex",
        "quota.expand.opencode", "quota.expand.ark", "quota.expand.bailian",
        "quota.pace.opencode.monthly",
        "settings.lang.system", "settings.lang.zh", "settings.lang.en",
        "settings.view.used", "settings.view.remaining",
        "settings.alert.80", "settings.alert.85", "settings.alert.90", "settings.alert.0",
        "settings.refresh.900", "settings.refresh.1800", "settings.refresh.3600",
        "settings.quota.toggle.agy_gemini", "settings.quota.toggle.agy_claude",
        "settings.quota.toggle.codex", "settings.quota.toggle.opencode",
        "settings.quota.toggle.ark", "settings.quota.toggle.bailian",
        "settings.quota.up.agy_claude", "settings.quota.up.codex",
        "settings.quota.up.opencode", "settings.quota.up.ark", "settings.quota.up.bailian",
        "settings.quota.down.agy_gemini", "settings.quota.down.agy_claude",
        "settings.quota.down.codex", "settings.quota.down.opencode", "settings.quota.down.ark",
        "settings.stats.toggle",
        "settings.agent.toggle.antigravity", "settings.agent.toggle.opencode",
        "settings.agent.toggle.ark", "settings.agent.toggle.bailian",
        "settings.agent.toggle.local", "settings.agent.toggle.codex",
        "settings.agent.up.opencode", "settings.agent.up.ark",
        "settings.agent.up.bailian", "settings.agent.up.local", "settings.agent.up.codex",
        "settings.agent.down.antigravity", "settings.agent.down.opencode",
        "settings.agent.down.ark", "settings.agent.down.bailian", "settings.agent.down.local",
        "settings.autostart.toggle", "settings.check_update", "settings.quit",
        "settings.reset", "settings.done",
    ]

    static let shard3RequiredTargets: [String] = [
        "agent.expand.antigravity", "agent.expand.opencode", "agent.expand.codex",
        "agent.expand.ark", "agent.expand.bailian", "agent.expand.local",
        "trend.bar.0", "trend.bar.1", "trend.bar.2", "trend.bar.3",
        "trend.bar.4", "trend.bar.5", "trend.bar.6",
        "trend.unit_toggle",
        "trend.period_toggle",
        "trend.hour.bar.0", "trend.hour.bar.1", "trend.hour.bar.2", "trend.hour.bar.3",
        "trend.hour.bar.4", "trend.hour.bar.5", "trend.hour.bar.6", "trend.hour.bar.7",
        "trend.hour.bar.8", "trend.hour.bar.9", "trend.hour.bar.10", "trend.hour.bar.11",
        "trend.hour.bar.12", "trend.hour.bar.13", "trend.hour.bar.14", "trend.hour.bar.15",
        "trend.hour.bar.16", "trend.hour.bar.17", "trend.hour.bar.18", "trend.hour.bar.19",
        "trend.hour.bar.20", "trend.hour.bar.21", "trend.hour.bar.22", "trend.hour.bar.23",
        "trend.month.bar.0", "trend.month.bar.1", "trend.month.bar.2",
        "trend.month.bar.3", "trend.month.bar.4", "trend.month.bar.5",
        "usage.back_today",
    ]

    static func run(shard: String, outDir: String) -> Int32 {
        let fm = FileManager.default
        let outURL = URL(fileURLWithPath: outDir, isDirectory: true)
        try? fm.createDirectory(at: outURL, withIntermediateDirectories: true)

        var frames: [E2EFrameRecord] = []
        var covered: Set<String> = []
        var required: [String] = []
        var motionCases: [MotionCaseSummary] = []

        if shard == "1" || shard == "all" {
            let res = executeShard1(outURL: outURL)
            frames.append(contentsOf: res.frames)
            covered.formUnion(res.covered)
            motionCases.append(contentsOf: res.motionCases)
            required.append(contentsOf: shard1RequiredTargets)
        }
        if shard == "2" || shard == "all" {
            let res = executeShard2(outURL: outURL)
            frames.append(contentsOf: res.frames)
            covered.formUnion(res.covered)
            motionCases.append(contentsOf: res.motionCases)
            required.append(contentsOf: shard2RequiredTargets)
        }
        if shard == "3" || shard == "all" {
            let res = executeShard3(outURL: outURL)
            frames.append(contentsOf: res.frames)
            covered.formUnion(res.covered)
            motionCases.append(contentsOf: res.motionCases)
            required.append(contentsOf: shard3RequiredTargets)
        }

        let missing = required.filter { !covered.contains($0) }.sorted()
        let passed = frames.filter { $0.assertionsPassed && $0.contrastOk && $0.invariantsOk }.count
        let failed = frames.count - passed
        let motionFailed = motionCases.filter { !$0.passed }.count

        let manifest = E2EManifest(
            shard: shard,
            totalCases: frames.count,
            passedCases: passed,
            failedCases: failed,
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            coveredTargets: covered.sorted(),
            missingTargets: missing,
            frames: frames,
            motionCases: motionCases
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(manifest) {
            try? data.write(to: outURL.appendingPathComponent("manifest.json"), options: .atomic)
        }

        print("E2E shard=\(shard) frames=\(frames.count) passed=\(passed) failed=\(failed) motion=\(motionCases.count - motionFailed)/\(motionCases.count) covered=\(covered.count) missing=\(missing.count)")
        for f in frames where !(f.assertionsPassed && f.contrastOk && f.invariantsOk) {
            print("  FAIL [\(f.caseId)] \(f.label): \(f.notes.joined(separator: " | "))")
        }
        for mc in motionCases where !mc.passed {
            print("  MOTION FAIL [\(mc.id)] \(mc.label): \(mc.notes.joined(separator: " | "))")
        }
        if !missing.isEmpty {
            print("  MISSING TARGETS: \(missing.joined(separator: ", "))")
        }
        return (failed == 0 && missing.isEmpty && motionFailed == 0) ? 0 : 1
    }

    // MARK: - Shard 1: Header, ALL 8 Dropdown Options, ALL 6 Pins, ALL 6 Relogins, Context Menu & Escape Chain

    private static func executeShard1(outURL: URL) -> (frames: [E2EFrameRecord], covered: Set<String>, motionCases: [MotionCaseSummary]) {
        var out: [E2EFrameRecord] = []
        var covered: Set<String> = []

        // INT-001: Default auto mode (light & dark) + continuous corner mask alpha + brand (14,14) anchor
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
            assertionsPassed: ok1, notes: ["auto worst AGY 68% got '\(sum1.title)'", maskNote]
        ))
        h1.setScheme(.dark)
        out.append(h1.capture(
            caseId: "INT-001", label: "default_auto_dark",
            file: "INT-001_auto_dark.png", outURL: outURL,
            assertionsPassed: ok1, notes: ["dark appearance parity"]
        ))

        // INT-002: Header pill + ALL 8 dropdown options + reselect active + remaining/auth labels + backdrop dismiss
        let h2 = E2EPanelHarness(store: makeFixtureStore(payload: makeStandardPayload(displayMode: "pin:opencode")), uiState: PopoverUIState(), scheme: .light)
        let openRes = h2.click("header.mode_pill", settle: 0.22)
        out.append(h2.capture(
            caseId: "INT-002", label: "dropdown_open",
            file: "INT-002_dropdown_open.png", outURL: outURL,
            assertionsPassed: openRes.ok && h2.uiState.isPinMenuOpen,
            notes: ["open dropdown: \(openRes.reason)"]
        ))

        let iconClick = h2.click("dropdown.icon_only", settle: 0.16)
        let sum2Icon = StatusBarController.computeMenuBarSummary(payload: h2.store.payload)
        out.append(h2.capture(
            caseId: "INT-002", label: "after_icon_only",
            file: "INT-002_after_icon_only.png", outURL: outURL,
            assertionsPassed: iconClick.ok && !h2.uiState.isPinMenuOpen && h2.store.payload.displayMode == "icon_only" && sum2Icon.title.isEmpty,
            notes: ["icon_only: \(iconClick.reason) title='\(sum2Icon.title)'"]
        ))

        let openAuto = h2.click("header.mode_pill", settle: 0.18)
        let autoClick = h2.click("dropdown.auto", settle: 0.16)
        // Reselect active mode ("auto") stays valid & closes dropdown
        let openAuto2 = h2.click("header.mode_pill", settle: 0.18)
        let autoClick2 = h2.click("dropdown.auto", settle: 0.16)
        out.append(h2.capture(
            caseId: "INT-002", label: "after_auto",
            file: "INT-002_after_auto.png", outURL: outURL,
            assertionsPassed: openAuto.ok && autoClick.ok && openAuto2.ok && autoClick2.ok && !h2.uiState.isPinMenuOpen && h2.store.payload.displayMode == "auto",
            notes: ["auto + reselect OK"]
        ))

        let pinIds = ["agy_gemini", "agy_claude", "codex", "opencode", "ark", "bailian"]
        var pinSweepOk = true
        var pinNotes: [String] = []
        for pid in pinIds {
            let o = h2.click("header.mode_pill", settle: 0.18)
            let c = h2.click("dropdown.pin.\(pid)", settle: 0.16)
            let ok = o.ok && c.ok && !h2.uiState.isPinMenuOpen && h2.store.payload.displayMode == "pin:\(pid)"
            if !ok { pinSweepOk = false }
            pinNotes.append("\(pid)=\(ok)")
        }

        // Remaining-mode + auth_required dropdown labels
        h2.store.setQuotaViewMode(.remaining)
        var authP = makeStandardPayload(displayMode: "pin:codex")
        authP.quotas[2] = QuotaEntry(
            id: "codex", shortTag: "CDX", name: "OpenAI Codex", plan: "Plus",
            status: "auth_required", message: "登录已失效，请重新授权",
            windows: [], primaryPercent: nil, maxPercent: nil, reloginSupported: true
        )
        h2.store.payload = authP
        let openRemAuth = h2.click("header.mode_pill", settle: 0.20)
        out.append(h2.capture(
            caseId: "INT-002", label: "dropdown_remaining_auth",
            file: "INT-002_dropdown_remaining_auth.png", outURL: outURL,
            assertionsPassed: openRemAuth.ok && pinSweepOk && h2.uiState.isPinMenuOpen,
            notes: pinNotes + ["remaining+auth dropdown open=\(openRemAuth.ok)"]
        ))

        // Backdrop click outside dropdown must close menu WITHOUT expanding underlying row
        let bdClick = h2.clickPoint(CGPoint(x: 370, y: 220), settle: 0.16)
        let bdOk = bdClick.ok && !h2.uiState.isPinMenuOpen && h2.uiState.expandedQuotaId == nil
        out.append(h2.capture(
            caseId: "INT-002", label: "backdrop_dismiss",
            file: "INT-002_backdrop_dismiss.png", outURL: outURL,
            assertionsPassed: bdOk,
            notes: ["backdrop: \(bdClick.reason) menuOpen=\(h2.uiState.isPinMenuOpen) expanded=\(String(describing: h2.uiState.expandedQuotaId))"]
        ))
        covered.formUnion(h2.clickedTargets)

        // INT-003: Real hover + real click ALL 6 row pushpins + unpin toggle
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
            if !ok { rowPinOk = false }
            rowPinNotes.append("\(pid)=\(ok)")
        }
        let sum3After = StatusBarController.computeMenuBarSummary(payload: h3.store.payload)
        out.append(h3.capture(
            caseId: "INT-003", label: "pinned_opencode",
            file: "INT-003_pinned_opencode.png", outURL: outURL,
            assertionsPassed: rowPinOk && sum3After.title.contains("OPC") && sum3After.title.contains("0%"),
            notes: rowPinNotes + ["tray='\(sum3After.title)'"]
        ))
        let unpinClick = h3.click("quota.pin.opencode", settle: 0.10)
        out.append(h3.capture(
            caseId: "INT-003", label: "unpinned_to_auto",
            file: "INT-003_unpinned_auto.png", outURL: outURL,
            assertionsPassed: unpinClick.ok && h3.store.payload.displayMode == "auto",
            notes: ["second click unpin -> auto mode=\(h3.store.payload.displayMode)"]
        ))
        covered.formUnion(h3.clickedTargets)

        // INT-004: Alerts (light & dark) + ALL 6 quota.relogin.<id> clicks + reloginSupported=false hides CTA
        let alertStore = makeFixtureStore(payload: makeAlertPayload())
        var interceptedReloginId: String? = nil
        alertStore.onReloginIntercept = { id in interceptedReloginId = id }
        let h4 = E2EPanelHarness(store: alertStore, uiState: PopoverUIState(), scheme: .light)
        let sum4 = StatusBarController.computeMenuBarSummary(payload: h4.store.payload)
        let reloginCodex = h4.click("quota.relogin.codex", settle: 0.10)
        let ok4 = sum4.hasAlert && sum4.title.contains("94%") && reloginCodex.ok && interceptedReloginId == "codex" && h4.lastDismissReason == .relogin && h4.uiState.expandedQuotaId == nil
        out.append(h4.capture(
            caseId: "INT-004", label: "alerts_and_relogin_light",
            file: "INT-004_alerts_light.png", outURL: outURL,
            assertionsPassed: ok4,
            notes: ["reloginCodex=\(reloginCodex.ok) intercepted=\(interceptedReloginId ?? "nil")"]
        ))
        h4.setScheme(.dark)
        out.append(h4.capture(
            caseId: "INT-004", label: "alerts_and_relogin_dark",
            file: "INT-004_alerts_dark.png", outURL: outURL,
            assertionsPassed: sum4.hasAlert && sum4.title.contains("94%"),
            notes: ["dark alert contrast & cutout menu bar dot"]
        ))

        // Sweep remaining 5 relogin buttons + verify reloginSupported=false hides CTA
        let allAuthStore = makeFixtureStore(payload: makeAllAuthRequiredPayload())
        var reloginHits: [String] = []
        allAuthStore.onReloginIntercept = { id in reloginHits.append(id) }
        let h4All = E2EPanelHarness(store: allAuthStore, uiState: PopoverUIState(), scheme: .light)
        var allReloginOk = true
        for pid in pinIds {
            h4All.lastDismissReason = nil
            let c = h4All.click("quota.relogin.\(pid)", settle: 0.08)
            let ok = c.ok && reloginHits.last == pid && h4All.lastDismissReason == .relogin
            if !ok { allReloginOk = false }
        }
        // Verify reloginSupported: false hides button
        var noReloginP = makeStandardPayload(displayMode: "auto")
        noReloginP.quotas[2] = QuotaEntry(
            id: "codex", shortTag: "CDX", name: "OpenAI Codex", plan: "Plus",
            status: "auth_required", message: "需手动授权",
            windows: [], primaryPercent: nil, maxPercent: nil, reloginSupported: false
        )
        let h4No = E2EPanelHarness(store: makeFixtureStore(payload: noReloginP), uiState: PopoverUIState(), scheme: .light)
        let noCtaHidden = h4No.targetRects["quota.relogin.codex"] == nil
        out.append(h4All.capture(
            caseId: "INT-004", label: "all_six_relogin_sweep",
            file: "INT-004_all_relogin.png", outURL: outURL,
            assertionsPassed: allReloginOk && noCtaHidden,
            notes: ["hits=\(reloginHits.joined(separator: ",")) noCtaHidden=\(noCtaHidden)"]
        ))
        covered.formUnion(h4.clickedTargets)
        covered.formUnion(h4All.clickedTargets)

        // INT-016: Native context menu + 4-level Escape priority chain + computeMenuBarSummary matrix
        let s16 = makeFixtureStore(payload: makeStandardPayload(displayMode: "pin:opencode"))
        s16.settings.hiddenQuotas = ["bailian"]
        s16.updateNote = "v0.9.9 ready"
        let u16 = AutoUpdater()
        let menuZh = StatusBarController.buildContextMenu(store: s16, updater: u16)
        let hasUpdateNote = menuZh.items.contains { $0.title == "v0.9.9 ready" }
        let hiddenOmitted = !menuZh.items.contains { $0.representedObject as? String == "pin:bailian" }
        let opcChecked = menuZh.items.first { $0.representedObject as? String == "pin:opencode" }?.state == .on
        s16.setLanguage(.en)
        s16.updateNote = nil
        let menuEn = StatusBarController.buildContextMenu(store: s16, updater: u16)
        let enTitleOk = menuEn.items.contains { $0.title == "Preferences…" } && menuEn.items.contains { $0.title.hasPrefix("Check for Updates") }

        let s16Sum = makeStandardPayload(displayMode: "pin:codex")
        var st16 = AppSettings(quotaViewMode: .remaining, alertThreshold: 80)
        let sumRem = StatusBarController.computeMenuBarSummary(payload: s16Sum, settings: st16)
        var auth16 = s16Sum
        auth16.quotas[2] = QuotaEntry(id: "codex", shortTag: "CDX", name: "OpenAI Codex", plan: "Plus", status: "auth_required", message: "expired", windows: [], primaryPercent: nil, maxPercent: nil, reloginSupported: true)
        let sumAuth = StatusBarController.computeMenuBarSummary(payload: auth16, settings: st16)
        st16.hiddenQuotas = ["agy_gemini", "agy_claude", "codex", "opencode", "ark", "bailian"]
        let sumAllHid = StatusBarController.computeMenuBarSummary(payload: s16Sum, settings: st16)
        let summaryOk = sumRem.title.contains("96%") && sumAuth.hasAlert && sumAuth.title.contains("!") && !sumAllHid.title.isEmpty

        // 4-level Escape chain: dropdown -> settings -> selectedDay -> hidePopover; non-Escape ignored
        let h16 = E2EPanelHarness(store: makeFixtureStore(payload: makeHeavyAllAgentsPayload()), uiState: PopoverUIState(), scheme: .light)
        h16.uiState.selectedDayKey = "2026-12-26"
        h16.uiState.openSettings()
        h16.uiState.isPinMenuOpen = true
        var hidCount = 0
        let nonEsc = StatusBarController.handleEscapeChain(keyCode: 36, uiState: h16.uiState) { hidCount += 1 }
        let e1 = StatusBarController.handleEscapeChain(keyCode: 53, uiState: h16.uiState) { hidCount += 1 }
        let e1Ok = !nonEsc && e1 && !h16.uiState.isPinMenuOpen && h16.uiState.isSettingsOpen && hidCount == 0
        // Escape from Settings
        let e2 = StatusBarController.handleEscapeChain(keyCode: 53, uiState: h16.uiState) { hidCount += 1 }
        let e2Ok = e2 && !h16.uiState.isSettingsOpen && h16.uiState.selectedDayKey == "2026-12-26" && hidCount == 0
        // Escape from selectedDay
        let e3 = StatusBarController.handleEscapeChain(keyCode: 53, uiState: h16.uiState) { hidCount += 1 }
        let e3Ok = e3 && h16.uiState.selectedDayKey == nil && hidCount == 0
        // Escape hides popover
        let e4 = StatusBarController.handleEscapeChain(keyCode: 53, uiState: h16.uiState) { hidCount += 1 }
        let e4Ok = e4 && hidCount == 1

        // Wait a beat for Escape transitions & numeric text to settle before capturing frame.
        h16.pump(0.28)
        out.append(h16.capture(
            caseId: "INT-016", label: "context_menu_and_escape_chain",
            file: "INT-016_escape_and_menu.png", outURL: outURL,
            assertionsPassed: hasUpdateNote && hiddenOmitted && opcChecked && enTitleOk && summaryOk && e1Ok && e2Ok && e3Ok && e4Ok,
            notes: [
                "menu note=\(hasUpdateNote) hiddenOmitted=\(hiddenOmitted) opcChk=\(opcChecked) en=\(enTitleOk)",
                "summaryOk=\(summaryOk) esc=(\(e1Ok),\(e2Ok),\(e3Ok),\(e4Ok))"
            ]
        ))

        return (out, covered, [])
    }

    // MARK: - Shard 2: Refresh, Quotas, Pace, Updater, 100% Preferences Buttons & Localization

    private static func executeShard2(outURL: URL) -> (frames: [E2EFrameRecord], covered: Set<String>, motionCases: [MotionCaseSummary]) {
        var out: [E2EFrameRecord] = []
        var covered: Set<String> = []

        // INT-005: Refresh idle -> loading -> done, in-flight ignore, 2s debounce, 90s cooldown, malformed JSON recovery, mid-flight displayMode preservation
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
            notes: ["initial idle"]
        ))

        let refreshClick = h5.click("header.refresh", settle: 0.10)
        let enteredLoading = store5.refreshState == .loading
        // Change displayMode mid-flight; completion MUST preserve user's newer displayMode
        store5.setDisplayMode("pin:codex")
        store5.refreshAll(manual: true) // ignored while collecting
        out.append(h5.capture(
            caseId: "INT-005", label: "refresh_loading",
            file: "INT-005_refresh_loading.png", outURL: outURL,
            assertionsPassed: refreshClick.ok && enteredLoading,
            notes: ["loading=\(enteredLoading) mid-flight mode switched to pin:codex"]
        ))

        releaseGate.signal()
        let enteredDone = h5.waitUntil(timeout: 2.0) { store5.refreshState == .done }
        let keptMode = store5.payload.displayMode == "pin:codex"

        // Deterministic no-open-auto-refresh + 90s placebo cooldown (manual & after auto/silent) + 15/30/60m migration + malformed JSON recovery
        let cdStore = makeFixtureStore(payload: makeStandardPayload(displayMode: "pin:agy_gemini"))
        cdStore.placeboDurationSec = 0.06
        var cdCalls = 0
        var returnMalformed = false
        let cdLock = NSLock()
        cdStore.coreRunnerOverride = { _ in
            cdLock.lock()
            cdCalls += 1
            let bad = returnMalformed
            cdLock.unlock()
            return bad ? Data("{bad-json".utf8) : fixtureJSON
        }
        let defaultsOk = AppSettings().refreshIntervalSec == 900
            && AppSettings.allowedRefreshIntervals == [900, 1800, 3600]
        let legacyDec = JSONDecoder()
        legacyDec.keyDecodingStrategy = .convertFromSnakeCase
        let legacy60 = try? legacyDec.decode(AppSettings.self, from: Data(#"{"refresh_interval_sec":60}"#.utf8))
        let legacy180 = try? legacyDec.decode(AppSettings.self, from: Data(#"{"refresh_interval_sec":180}"#.utf8))
        let legacy300 = try? legacyDec.decode(AppSettings.self, from: Data(#"{"refresh_interval_sec":300}"#.utf8))
        let legacy600 = try? legacyDec.decode(AppSettings.self, from: Data(#"{"refresh_interval_sec":600}"#.utf8))
        let kept1800 = try? legacyDec.decode(AppSettings.self, from: Data(#"{"refresh_interval_sec":1800}"#.utf8))
        let migrationOk = legacy60?.refreshIntervalSec == 900
            && legacy180?.refreshIntervalSec == 900
            && legacy300?.refreshIntervalSec == 900
            && legacy600?.refreshIntervalSec == 900
            && kept1800?.refreshIntervalSec == 1800

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // Fresh store/harness launch MUST NOT auto-refresh
        cdLock.lock(); let callsAfterOpen = cdCalls; cdLock.unlock()

        // First real manual refresh at t0 -> calls == 1
        cdStore.refreshAll(manual: true, silent: false, now: t0)
        let firstDone = h5.waitUntil(timeout: 1.0) { cdStore.refreshState == .done }
        cdLock.lock(); let callsAfterFirst = cdCalls; cdLock.unlock()

        // Manual refresh at t0 + 10s -> placebo loading -> done, calls stays 1
        cdStore.refreshAll(manual: true, silent: false, now: t0.addingTimeInterval(10))
        let p1Loading = cdStore.refreshState == .loading
        let p1Done = h5.waitUntil(timeout: 1.0) { cdStore.refreshState == .done }
        cdLock.lock(); let callsAfterP1 = cdCalls; cdLock.unlock()

        // Manual refresh at t0 + 89s -> placebo loading -> done, calls stays 1
        cdStore.refreshAll(manual: true, silent: false, now: t0.addingTimeInterval(89))
        let p2Loading = cdStore.refreshState == .loading
        let p2Done = h5.waitUntil(timeout: 1.0) { cdStore.refreshState == .done }
        cdLock.lock(); let callsAfterP2 = cdCalls; cdLock.unlock()

        // Silent background refresh at t0 + 120s -> real request, calls == 2
        cdStore.refreshAll(manual: false, silent: true, now: t0.addingTimeInterval(120))
        h5.pump(0.10)
        cdLock.lock(); let callsAfterAuto = cdCalls; cdLock.unlock()

        // Manual refresh at t0 + 150s (30s after auto!) -> placebo loading -> done, calls stays 2
        cdStore.refreshAll(manual: true, silent: false, now: t0.addingTimeInterval(150))
        let p3Loading = cdStore.refreshState == .loading
        let p3Done = h5.waitUntil(timeout: 1.0) { cdStore.refreshState == .done }
        cdLock.lock(); let callsAfterP3 = cdCalls; cdLock.unlock()

        // Manual refresh at t0 + 210s (90s after auto) -> real request (malformed JSON recovery), calls == 3
        returnMalformed = true
        cdStore.refreshAll(manual: true, silent: false, now: t0.addingTimeInterval(210))
        let recoveredOk = h5.waitUntil(timeout: 1.0) { cdStore.refreshState == .idle } && !cdStore.payload.quotas.isEmpty
        cdLock.lock(); let callsOut = cdCalls; cdLock.unlock()

        // Real manual click on header.refresh during an IN-FLIGHT silent background refresh:
        // must stay idle during silent start, promote to .loading on manual click, spawn ZERO duplicate request, finish .done!
        let promoStore = makeFixtureStore(payload: makeStandardPayload(displayMode: "pin:agy_gemini"))
        let promoGate = DispatchSemaphore(value: 0)
        var promoCalls = 0
        let promoLock = NSLock()
        promoStore.coreRunnerOverride = { _ in
            promoLock.lock(); promoCalls += 1; promoLock.unlock()
            _ = promoGate.wait(timeout: .now() + 2.0)
            return fixtureJSON
        }
        let hPromo = E2EPanelHarness(store: promoStore, uiState: PopoverUIState(), scheme: .light)
        promoStore.refreshAll(manual: false, silent: true, now: t0.addingTimeInterval(300))
        hPromo.pump(0.06)
        let promoIdleBefore = promoStore.refreshState == .idle
        let promoClick = hPromo.click("header.refresh", settle: 0.05)
        let promoLoadingAfter = promoStore.refreshState == .loading
        promoLock.lock(); let promoMidCalls = promoCalls; promoLock.unlock()
        promoGate.signal()
        let promoDone = hPromo.waitUntil(timeout: 2.0) { promoStore.refreshState == .done }
        promoLock.lock(); let promoEndCalls = promoCalls; promoLock.unlock()
        let promoOk = promoIdleBefore && promoClick.ok && promoLoadingAfter && promoMidCalls == 1 && promoDone && promoEndCalls == 1
        covered.formUnion(hPromo.clickedTargets)

        let cooldownOk = defaultsOk && migrationOk
            && callsAfterOpen == 0
            && firstDone && callsAfterFirst == 1
            && p1Loading && p1Done && callsAfterP1 == 1
            && p2Loading && p2Done && callsAfterP2 == 1
            && callsAfterAuto == 2
            && p3Loading && p3Done && callsAfterP3 == 2
            && recoveredOk && callsOut == 3
            && promoOk

        out.append(h5.capture(
            caseId: "INT-005", label: "refresh_done",
            file: "INT-005_refresh_done.png", outURL: outURL,
            assertionsPassed: enteredDone && keptMode && cooldownOk,
            notes: ["done=\(enteredDone) keptMode=\(keptMode) cooldownOk=\(cooldownOk) promoOk=\(promoOk) calls=(\(callsAfterOpen),\(callsAfterFirst),\(callsAfterP1),\(callsAfterP2),\(callsAfterAuto),\(callsAfterP3),\(callsOut)) migrationOk=\(migrationOk) recovered=\(recoveredOk)"]
        ))
        covered.formUnion(h5.clickedTargets)

        // INT-006: ALL 6 quota.expand.<id> + individual collapse + error/empty window expand + countdown boundaries
        let h6 = E2EPanelHarness(store: makeFixtureStore(payload: makeStandardPayload(displayMode: "pin:agy_gemini")), uiState: PopoverUIState(), scheme: .light)
        let hCollapsed = h6.currentHeight
        var expandOkAll = true
        var expandNotes: [String] = ["baseH=\(Int(hCollapsed))"]
        for qid in ["agy_gemini", "agy_claude", "codex", "opencode", "ark", "bailian"] {
            let c = h6.click("quota.expand.\(qid)", settle: 0.25)
            let hNow = h6.currentHeight
            let ok = c.ok && h6.uiState.expandedQuotaId == qid && hNow > hCollapsed + 8.0
            if !ok { expandOkAll = false }
            expandNotes.append("\(qid)=\(ok)(\(Int(hNow))pt)")
            if qid == "agy_gemini" || qid == "ark" {
                out.append(h6.capture(
                    caseId: "INT-006", label: "expand_\(qid)",
                    file: "INT-006_expand_\(qid).png", outURL: outURL,
                    assertionsPassed: ok,
                    notes: ["expanded \(qid): \(Int(hCollapsed)) -> \(Int(hNow))pt"]
                ))
            }
        }
        let collapseLast = h6.click("quota.expand.bailian", settle: 0.25)
        let collapsedOk = collapseLast.ok && h6.uiState.expandedQuotaId == nil && abs(h6.currentHeight - hCollapsed) < 6.0

        // Error/empty-window expansion + countdown boundaries
        var errP = makeStandardPayload(displayMode: "auto")
        errP.quotas[4] = QuotaEntry(id: "ark", shortTag: "ARK", name: "火山方舟", plan: "Agent Medium", status: "error", message: "服务暂不可用", windows: [], primaryPercent: nil, maxPercent: nil, reloginSupported: false)
        let h6Err = E2EPanelHarness(store: makeFixtureStore(payload: errP), uiState: PopoverUIState(), scheme: .light)
        let cErrExp = h6Err.click("quota.expand.ark", settle: 0.22)
        let cdNow = Date(timeIntervalSince1970: 1_800_000_000)
        let cdUnknown = Formatters.countdown(iso: nil, now: cdNow, lang: .en) == "Reset time unknown"
        let cdSoon = Formatters.countdown(iso: ISO8601DateFormatter().string(from: cdNow.addingTimeInterval(-5)), now: cdNow, lang: .en) == "Resetting soon"
        let cdMin = Formatters.countdown(iso: ISO8601DateFormatter().string(from: cdNow.addingTimeInterval(600)), now: cdNow, lang: .en) == "Resets in 10m"
        let cdHour = Formatters.countdown(iso: ISO8601DateFormatter().string(from: cdNow.addingTimeInterval(7200)), now: cdNow, lang: .en) == "Resets in 2h"
        let cdDay = Formatters.countdown(iso: ISO8601DateFormatter().string(from: cdNow.addingTimeInterval(90000)), now: cdNow, lang: .zh) == "1 天 1 小时后重置"
        let countdownOk = cdUnknown && cdSoon && cdMin && cdHour && cdDay
        out.append(h6Err.capture(
            caseId: "INT-006", label: "expand_error_and_collapsed",
            file: "INT-006_collapsed_after_all.png", outURL: outURL,
            assertionsPassed: expandOkAll && collapsedOk && cErrExp.ok && countdownOk,
            notes: expandNotes + ["collapse=\(collapsedOk) errExp=\(cErrExp.ok) countdownOk=\(countdownOk)"]
        ))
        covered.formUnion(h6.clickedTargets)

        // INT-007: Real synthetic hover on pace ticks (4 tones, used & remaining, ±2/±3, flip, edge clamp, click-through)
        let h7Std = E2EPanelHarness(store: makeFixtureStore(payload: makeStandardPayload(displayMode: "pin:agy_gemini")), uiState: PopoverUIState(), scheme: .light)
        let underHoverOk = h7Std.moveTo("quota.pace.agy_claude.weekly") && h7Std.uiState.hoveredPaceId == "agy_claude:weekly"
        let underEval = PaceEvaluation.evaluate(window: h7Std.store.payload.quotas[1].windows[1])
        out.append(h7Std.capture(
            caseId: "INT-007", label: "pace_under_light",
            file: "INT-007_pace_under_light.png", outURL: outURL,
            assertionsPassed: underHoverOk && underEval?.tone == .under,
            notes: ["real hover under=\(underHoverOk) hovered=\(h7Std.uiState.hoveredPaceId ?? "nil")"]
        ))

        let aheadHoverOk = h7Std.moveTo("quota.pace.opencode.monthly") && h7Std.uiState.hoveredPaceId == "opencode:monthly"
        let aheadEval = PaceEvaluation.evaluate(window: h7Std.store.payload.quotas[3].windows[2])
        // Boundary ±2 / ±3 + critical tone checks
        let bBal = PaceEvaluation.evaluate(window: QuotaWindow(key: "w", label: "W", usedPercent: 52, pacePercent: 50, resetAt: nil, detail: nil))?.tone == .balanced
        let bAhead = PaceEvaluation.evaluate(window: QuotaWindow(key: "w", label: "W", usedPercent: 53, pacePercent: 50, resetAt: nil, detail: nil))?.tone == .ahead
        let bCrit = PaceEvaluation.evaluate(window: QuotaWindow(key: "w", label: "W", usedPercent: 92, pacePercent: 50, resetAt: nil, detail: nil))?.tone == .aheadCritical
        let bUnder = PaceEvaluation.evaluate(window: QuotaWindow(key: "w", label: "W", usedPercent: 47, pacePercent: 50, resetAt: nil, detail: nil))?.tone == .under
        let bNil = PaceEvaluation.evaluate(window: QuotaWindow(key: "w", label: "W", usedPercent: 47, pacePercent: nil, resetAt: nil, detail: nil)) == nil
        out.append(h7Std.capture(
            caseId: "INT-007", label: "pace_ahead_light",
            file: "INT-007_pace_ahead_light.png", outURL: outURL,
            assertionsPassed: aheadHoverOk && aheadEval?.tone == .aheadCritical && bBal && bAhead && bCrit && bUnder && bNil,
            notes: ["real hover ahead=\(aheadHoverOk) boundaries=(\(bBal),\(bAhead),\(bCrit),\(bUnder),\(bNil))"]
        ))

        // Top-row flip check (agy_gemini 5h is top row)
        let flipHoverOk = h7Std.moveTo("quota.pace.agy_gemini.5h") && h7Std.uiState.hoveredPaceId == "agy_gemini:5h"
        out.append(h7Std.capture(
            caseId: "INT-007", label: "pace_top_row_flip",
            file: "INT-007_pace_flip.png", outURL: outURL,
            assertionsPassed: flipHoverOk,
            notes: ["top-row flip hover=\(flipHoverOk)"]
        ))

        // Click-through directly on pace tick expands underlying quota row!
        let passClick = h7Std.click("quota.pace.opencode.monthly", settle: 0.22)
        let passThroughOk = passClick.ok && h7Std.uiState.expandedQuotaId == "opencode"

        let h7 = E2EPanelHarness(store: makeFixtureStore(payload: makeExtremePacePayload()), uiState: PopoverUIState(), scheme: .dark)
        let balHoverOk = h7.moveTo("quota.pace.agy_claude.weekly") && h7.uiState.hoveredPaceId == "agy_claude:weekly"
        out.append(h7.capture(
            caseId: "INT-007", label: "pace_balanced_dark",
            file: "INT-007_pace_balanced_dark.png", outURL: outURL,
            assertionsPassed: balHoverOk && passThroughOk,
            notes: ["dark balanced hover=\(balHoverOk) passThrough=\(passThroughOk)"]
        ))
        let edgeHoverOk = h7.moveTo("quota.pace.bailian.monthly") && h7.uiState.hoveredPaceId == "bailian:monthly"

        // Full sweep across ALL 12 standard non-nil pace ticks via real NSTrackingArea hover.
        let h7All = E2EPanelHarness(store: makeFixtureStore(payload: makeStandardPayload(displayMode: "auto")), uiState: PopoverUIState(), scheme: .light)
        let allPaceTicks: [(String, String)] = [
            ("quota.pace.agy_gemini.5h", "agy_gemini:5h"),
            ("quota.pace.agy_gemini.weekly", "agy_gemini:weekly"),
            ("quota.pace.agy_claude.weekly", "agy_claude:weekly"),
            ("quota.pace.codex.5h", "codex:5h"),
            ("quota.pace.codex.weekly", "codex:weekly"),
            ("quota.pace.opencode.5h", "opencode:5h"),
            ("quota.pace.opencode.weekly", "opencode:weekly"),
            ("quota.pace.opencode.monthly", "opencode:monthly"),
            ("quota.pace.ark.5h", "ark:5h"),
            ("quota.pace.ark.weekly", "ark:weekly"),
            ("quota.pace.ark.monthly", "ark:monthly"),
            ("quota.pace.bailian.monthly", "bailian:monthly"),
        ]
        var missedTicks: [String] = []
        for (tid, expectedId) in allPaceTicks {
            let ok = h7All.moveTo(tid) && h7All.uiState.hoveredPaceId == expectedId
            if !ok { missedTicks.append(tid) }
        }
        let allTicksOk = missedTicks.isEmpty
        out.append(h7.capture(
            caseId: "INT-007", label: "extreme_pace_ticks",
            file: "INT-007_extreme_pace.png", outURL: outURL,
            assertionsPassed: edgeHoverOk && allTicksOk,
            notes: ["98% edge hover=\(edgeHoverOk)", "all12TicksOk=\(allTicksOk) missed=\(missedTicks.joined(separator: ","))"]
        ))
        covered.formUnion(h7Std.clickedTargets)

        // INT-008: AutoUpdater state machine + SemVer comparisons + update-ready banner
        let updater = AutoUpdater()
        let tick1 = updater.simulateHourlyTickForTest()
        let tick2 = updater.simulateHourlyTickForTest()
        let dormant = updater.debugIsDormant
        updater.recordUserActivity()
        let woke = !updater.debugIsDormant && updater.debugHasActiveClick
        let tick3 = updater.simulateHourlyTickForTest()
        let semverOk = (SemVer("v0.3.3")! > SemVer("0.3.2")!)
            && (SemVer("0.3.2")! == SemVer("v0.3.2")!)
            && (SemVer("0.3.1")! < SemVer("0.3.2")!)
            && (SemVer("bad") == nil)
        let store8 = makeFixtureStore(payload: makeStandardPayload(displayMode: "pin:agy_gemini"))
        store8.updateNote = "v0.3.3 已就绪，关闭浮窗后更新并重启"
        let h8 = E2EPanelHarness(store: store8, uiState: PopoverUIState(), scheme: .light)
        out.append(h8.capture(
            caseId: "INT-008", label: "updater_state_machine_and_banner",
            file: "INT-008_update_banner.png", outURL: outURL,
            assertionsPassed: tick1 && !tick2 && dormant && woke && tick3 && semverOk,
            notes: ["sm=(\(tick1),\(!tick2),\(dormant),\(woke),\(tick3)) semver=\(semverOk)"]
        ))

        // INT-013: 100% of Preferences buttons + brand icon 0.0pt jump sampling BEFORE/DURING/AFTER Settings & Done
        let s13 = makeFixtureStore(payload: makeProviderSplitPayload())
        var checkUpdateFired = false
        var quitFired = false
        s13.onCheckUpdateRequested = { checkUpdateFired = true }
        s13.onQuitRequested = { quitFired = true }
        let initialAutostart = s13.isAutostartEnabled
        let h13 = E2EPanelHarness(store: s13, uiState: PopoverUIState(), scheme: .light)
        let brandBefore = h13.targetRects["header.brand"]?.origin ?? .zero

        let openSet = h13.click("header.settings", settle: 0.02)
        let brandDuring1 = h13.targetRects["header.brand"]?.origin ?? .zero
        h13.pump(0.06)
        let brandDuring2 = h13.targetRects["header.brand"]?.origin ?? .zero
        h13.pump(0.14)
        let brandSettled = h13.targetRects["header.brand"]?.origin ?? .zero
        let noBrandJumpOpen = abs(brandDuring1.y - brandBefore.y) < 0.15
            && abs(brandDuring2.y - brandBefore.y) < 0.15
            && abs(brandSettled.y - brandBefore.y) < 0.15
            && abs(brandSettled.x - brandBefore.x) < 0.15

        out.append(h13.capture(
            caseId: "INT-013", label: "settings_light",
            file: "INT-013_settings_light.png", outURL: outURL,
            assertionsPassed: openSet.ok && h13.uiState.isSettingsOpen && noBrandJumpOpen,
            notes: [String(format: "brand before=(%.2f,%.2f) d1=(%.2f,%.2f) d2=(%.2f,%.2f) settled=(%.2f,%.2f)",
                           brandBefore.x, brandBefore.y, brandDuring1.x, brandDuring1.y,
                           brandDuring2.x, brandDuring2.y, brandSettled.x, brandSettled.y)]
        ))
        h13.setScheme(.dark)
        out.append(h13.capture(
            caseId: "INT-013", label: "settings_dark",
            file: "INT-013_settings_dark.png", outURL: outURL,
            assertionsPassed: h13.uiState.isSettingsOpen,
            notes: ["dark mode settings layout"]
        ))
        h13.setScheme(.light)

        // Click EVERY segmented control button
        let segOk = h13.click("settings.lang.zh", settle: 0.08).ok
            && h13.click("settings.lang.en", settle: 0.08).ok
            && h13.click("settings.lang.system", settle: 0.08).ok
            && h13.click("settings.view.remaining", settle: 0.08).ok
            && h13.click("settings.view.used", settle: 0.08).ok
            && h13.click("settings.view.remaining", settle: 0.08).ok
            && h13.click("settings.alert.80", settle: 0.08).ok
            && h13.click("settings.alert.85", settle: 0.08).ok
            && h13.click("settings.alert.90", settle: 0.08).ok
            && h13.click("settings.alert.0", settle: 0.08).ok
            && h13.click("settings.alert.80", settle: 0.08).ok
            && h13.click("settings.refresh.900", settle: 0.08).ok
            && h13.click("settings.refresh.1800", settle: 0.08).ok
            && h13.click("settings.refresh.3600", settle: 0.08).ok
            && h13.click("settings.refresh.900", settle: 0.08).ok

        // Click ALL 6 quota toggles (hide then unhide; test hiding pinned quota resets displayMode to auto)
        s13.setDisplayMode("pin:bailian")
        var qToggleOk = true
        for qid in ["agy_gemini", "agy_claude", "codex", "opencode", "ark", "bailian"] {
            let h = h13.click("settings.quota.toggle.\(qid)", settle: 0.08).ok
            let s = h13.click("settings.quota.toggle.\(qid)", settle: 0.08).ok
            if !(h && s) { qToggleOk = false }
        }
        let unpinnedHidden = s13.settings.displayMode == "auto"
        // Hide 5 leaving 1; attempting to hide the last visible MUST be guarded
        for qid in ["agy_claude", "codex", "opencode", "ark", "bailian"] {
            _ = h13.click("settings.quota.toggle.\(qid)", settle: 0.06)
        }
        s13.toggleQuotaHidden(id: "agy_gemini")
        let lastGuardOk = s13.visibleQuotas.count == 1
        for qid in ["agy_claude", "codex", "opencode", "ark", "bailian"] {
            _ = h13.click("settings.quota.toggle.\(qid)", settle: 0.06)
        }

        // Click ALL enabled quota up & down arrows
        var qMoveOk = true
        for qid in ["agy_claude", "codex", "opencode", "ark", "bailian"] {
            let up = h13.click("settings.quota.up.\(qid)", settle: 0.06).ok
            // after moving up, move back down so all neighbor IDs stay predictable
            let backId = (qid == "agy_claude") ? "agy_claude" : qid
            if !up { qMoveOk = false }
            _ = backId
        }
        _ = h13.click("settings.reset", settle: 0.10)
        for qid in ["agy_gemini", "agy_claude", "codex", "opencode", "ark"] {
            let down = h13.click("settings.quota.down.\(qid)", settle: 0.06).ok
            if !down { qMoveOk = false }
        }
        _ = h13.click("settings.reset", settle: 0.10)

        // Toggle local stats OFF (screenshot!) then back ON
        let statsOff = h13.click("settings.stats.toggle", settle: 0.14).ok && !s13.settings.showLocalStats
        out.append(h13.capture(
            caseId: "INT-013", label: "stats_disabled",
            file: "INT-013_stats_disabled.png", outURL: outURL,
            assertionsPassed: statsOff,
            notes: ["stats toggle OFF ok=\(statsOff)"]
        ))
        let statsOn = h13.click("settings.stats.toggle", settle: 0.14).ok && s13.settings.showLocalStats

        // Click ALL 6 agent toggles, ALL agent up & down arrows
        var aToggleOk = true
        for aid in ["antigravity", "opencode", "ark", "bailian", "local", "codex"] {
            let h = h13.click("settings.agent.toggle.\(aid)", settle: 0.06).ok
            let s = h13.click("settings.agent.toggle.\(aid)", settle: 0.06).ok
            if !(h && s) { aToggleOk = false }
        }
        var aMoveOk = true
        for aid in ["opencode", "ark", "bailian", "local", "codex"] {
            if !h13.click("settings.agent.up.\(aid)", settle: 0.06).ok { aMoveOk = false }
        }
        _ = h13.click("settings.reset", settle: 0.10)
        for aid in ["antigravity", "opencode", "ark", "bailian", "local"] {
            if !h13.click("settings.agent.down.\(aid)", settle: 0.06).ok { aMoveOk = false }
        }
        _ = h13.click("settings.reset", settle: 0.10)

        // Autostart toggle on/off, check update, quit (intercepted)
        let cAuto = h13.click("settings.autostart.toggle", settle: 0.08).ok
        let autoToggled = s13.isAutostartEnabled == !initialAutostart
        let cChk = h13.click("settings.check_update", settle: 0.08).ok
        let cQuit = h13.click("settings.quit", settle: 0.08).ok

        // Apply custom remaining/reorder/hide for screenshot, verify brand 0.0pt jump on Done!
        _ = h13.click("settings.view.remaining", settle: 0.06)
        _ = h13.click("settings.alert.80", settle: 0.06)
        _ = h13.click("settings.refresh.900", settle: 0.06)
        _ = h13.click("settings.quota.toggle.bailian", settle: 0.06)
        _ = h13.click("settings.agent.toggle.codex", settle: 0.06)
        let cDone = h13.click("settings.done", settle: 0.02)
        let brandClose1 = h13.targetRects["header.brand"]?.origin ?? .zero
        h13.pump(0.06)
        let brandClose2 = h13.targetRects["header.brand"]?.origin ?? .zero
        h13.pump(0.14)
        let brandCloseSettled = h13.targetRects["header.brand"]?.origin ?? .zero
        let noBrandJumpClose = abs(brandClose1.y - brandBefore.y) < 0.15
            && abs(brandClose2.y - brandBefore.y) < 0.15
            && abs(brandCloseSettled.y - brandBefore.y) < 0.15

        out.append(h13.capture(
            caseId: "INT-013", label: "remaining_custom_order",
            file: "INT-013_remaining_custom_order.png", outURL: outURL,
            assertionsPassed: segOk && qToggleOk && unpinnedHidden && lastGuardOk && qMoveOk && statsOn && aToggleOk && aMoveOk && cAuto && autoToggled && cChk && cQuit && checkUpdateFired && quitFired && cDone.ok && noBrandJumpClose,
            notes: [
                "seg=\(segOk) qTog=\(qToggleOk) unpin=\(unpinnedHidden) lastGuard=\(lastGuardOk) qMove=\(qMoveOk)",
                "aTog=\(aToggleOk) aMove=\(aMoveOk) auto=\(autoToggled) chk=\(checkUpdateFired) quit=\(quitFired) brandCloseOk=\(noBrandJumpClose)"
            ]
        ))

        // Remaining-mode pace tick hover
        let remHoverOk = h13.moveTo("quota.pace.agy_claude.weekly") && h13.uiState.hoveredPaceId == "agy_claude:weekly"
        out.append(h13.capture(
            caseId: "INT-013", label: "remaining_pace_callout",
            file: "INT-013_remaining_pace_callout.png", outURL: outURL,
            assertionsPassed: remHoverOk,
            notes: ["remaining pace hover=\(remHoverOk)"]
        ))

        // Reset preserves displayMode!
        s13.setDisplayMode("pin:codex")
        _ = h13.click("header.settings", settle: 0.14)
        let cReset = h13.click("settings.reset", settle: 0.10)
        let cDone2 = h13.click("settings.done", settle: 0.14)
        out.append(h13.capture(
            caseId: "INT-013", label: "after_reset_defaults",
            file: "INT-013_after_reset.png", outURL: outURL,
            assertionsPassed: cReset.ok && cDone2.ok && s13.settings.quotaViewMode == .used && s13.settings.displayMode == "pin:codex",
            notes: ["reset preserves displayMode=\(s13.settings.displayMode)"]
        ))
        covered.formUnion(h13.clickedTargets)

        // INT-014: Bilingual localization
        let s14 = makeFixtureStore(payload: makeStandardPayload(displayMode: "auto"))
        let h14 = E2EPanelHarness(store: s14, uiState: PopoverUIState(), scheme: .light)
        let openSet14 = h14.click("header.settings", settle: 0.16)
        let clickEn = h14.click("settings.lang.en", settle: 0.12)
        out.append(h14.capture(
            caseId: "INT-014", label: "settings_en_light",
            file: "INT-014_settings_en_light.png", outURL: outURL,
            assertionsPassed: openSet14.ok && clickEn.ok && s14.resolvedLang == .en,
            notes: ["EN settings light"]
        ))
        h14.setScheme(.dark)
        out.append(h14.capture(
            caseId: "INT-014", label: "settings_en_dark",
            file: "INT-014_settings_en_dark.png", outURL: outURL,
            assertionsPassed: s14.resolvedLang == .en,
            notes: ["EN settings dark"]
        ))
        h14.setScheme(.light)
        _ = h14.click("settings.done", settle: 0.16)
        out.append(h14.capture(
            caseId: "INT-014", label: "dashboard_en_light",
            file: "INT-014_dashboard_en_light.png", outURL: outURL,
            assertionsPassed: !h14.uiState.isSettingsOpen && s14.resolvedLang == .en,
            notes: ["EN dashboard"]
        ))
        let openDropEn = h14.click("header.mode_pill", settle: 0.16)
        out.append(h14.capture(
            caseId: "INT-014", label: "dropdown_en_light",
            file: "INT-014_dropdown_en_light.png", outURL: outURL,
            assertionsPassed: openDropEn.ok && h14.uiState.isPinMenuOpen,
            notes: ["EN dropdown"]
        ))
        _ = h14.click("dropdown.auto", settle: 0.12)
        let enHoverOk = h14.moveTo("quota.pace.opencode.monthly") && h14.uiState.hoveredPaceId == "opencode:monthly"
        out.append(h14.capture(
            caseId: "INT-014", label: "pace_callout_en",
            file: "INT-014_pace_callout_en.png", outURL: outURL,
            assertionsPassed: enHoverOk,
            notes: ["EN pace hover=\(enHoverOk)"]
        ))
        _ = h14.click("header.settings", settle: 0.14)
        L10n.systemLangOverrideForTest = .en
        let sysClick = h14.click("settings.lang.system", settle: 0.10)
        let sysEn = sysClick.ok && s14.resolvedLang == .en
        L10n.systemLangOverrideForTest = .zh
        let sysZh = s14.resolvedLang == .zh
        L10n.systemLangOverrideForTest = nil
        out.append(h14.capture(
            caseId: "INT-014", label: "follow_system_check",
            file: "INT-014_follow_system.png", outURL: outURL,
            assertionsPassed: sysEn && sysZh,
            notes: ["sysEn=\(sysEn) sysZh=\(sysZh)"]
        ))
        covered.formUnion(h14.clickedTargets)

        // INT-018 (Shard 2 Motion): MOT-03 Ark 3-window quota expand, MOT-04 Open Settings, MOT-05 Close Settings
        var motionCases: [MotionCaseSummary] = []
        let hMotQ = E2EPanelHarness(store: makeFixtureStore(payload: makeUserImage1FiveModelPayload()), uiState: PopoverUIState(), scheme: .dark, maxContentHeight: 900)
        motionCases.append(hMotQ.recordMotion(
            id: "MOT-03",
            label: "ark_3window_quota_expand",
            dirURL: outURL.appendingPathComponent("motion/MOT-03", isDirectory: true),
            relDir: "motion/MOT-03",
            durationSec: 0.32,
            expectMonotonic: .expanding,
            expectIntermediateFrames: true,
            progressKey: "quota:ark"
        ) {
            _ = hMotQ.click("quota.expand.ark", settle: 0.0)
        })
        covered.formUnion(hMotQ.clickedTargets)

        let hMotS = E2EPanelHarness(store: makeFixtureStore(payload: makeUserImage1FiveModelPayload()), uiState: PopoverUIState(), scheme: .dark, maxContentHeight: 900)
        motionCases.append(hMotS.recordMotion(
            id: "MOT-04",
            label: "open_settings",
            dirURL: outURL.appendingPathComponent("motion/MOT-04", isDirectory: true),
            relDir: "motion/MOT-04",
            durationSec: 0.24,
            expectMonotonic: .any,
            expectIntermediateFrames: false
        ) {
            _ = hMotS.click("header.settings", settle: 0.0)
        })
        motionCases.append(hMotS.recordMotion(
            id: "MOT-05",
            label: "close_settings",
            dirURL: outURL.appendingPathComponent("motion/MOT-05", isDirectory: true),
            relDir: "motion/MOT-05",
            durationSec: 0.24,
            expectMonotonic: .any,
            expectIntermediateFrames: false
        ) {
            _ = hMotS.click("settings.done", settle: 0.0)
        })

        return (out, covered, motionCases)
    }

    // MARK: - Shard 3: Agent Models, 7-Day Chart, Split Providers, Image 1 & Image 2 Regressions, Scroll & Live Core

    private static func executeShard3(outURL: URL) -> (frames: [E2EFrameRecord], covered: Set<String>, motionCases: [MotionCaseSummary]) {
        var out: [E2EFrameRecord] = []
        var covered: Set<String> = []

        // INT-009 & INT-010: Expand ALL 3 active agents (capturing EACH screenshot WHILE expanded!)
        let h9 = E2EPanelHarness(store: makeFixtureStore(payload: makeHeavyAllAgentsPayload()), uiState: PopoverUIState(), scheme: .light)
        let baseH = h9.currentHeight
        let cAgy = h9.click("agent.expand.antigravity", settle: 0.25)
        let agyH = h9.currentHeight
        out.append(h9.capture(
            caseId: "INT-009", label: "agent_models_light",
            file: "INT-009_models_light.png", outURL: outURL,
            assertionsPassed: cAgy.ok && h9.uiState.expandedAgentId == "antigravity" && agyH > baseH + 12.0,
            notes: ["antigravity expanded \(Int(baseH))->\(Int(agyH))pt"]
        ))
        h9.setScheme(.dark)
        out.append(h9.capture(
            caseId: "INT-009", label: "agent_models_dark",
            file: "INT-009_models_dark.png", outURL: outURL,
            assertionsPassed: h9.uiState.expandedAgentId == "antigravity",
            notes: ["antigravity dark expanded"]
        ))

        h9.setScheme(.light)
        let cOpc = h9.click("agent.expand.opencode", settle: 0.25)
        let opcH = h9.currentHeight
        out.append(h9.capture(
            caseId: "INT-010", label: "expand_opencode_models",
            file: "INT-010_expand_opencode.png", outURL: outURL,
            assertionsPassed: cOpc.ok && h9.uiState.expandedAgentId == "opencode" && opcH > baseH + 12.0,
            notes: ["opencode expanded \(Int(baseH))->\(Int(opcH))pt"]
        ))

        let cCdx = h9.click("agent.expand.codex", settle: 0.25)
        let cdxH = h9.currentHeight
        out.append(h9.capture(
            caseId: "INT-010", label: "expand_codex_models",
            file: "INT-010_expand_codex.png", outURL: outURL,
            assertionsPassed: cCdx.ok && h9.uiState.expandedAgentId == "codex" && cdxH > baseH + 8.0,
            notes: ["codex captured WHILE expanded \(Int(baseH))->\(Int(cdxH))pt"]
        ))
        let colCdx = h9.click("agent.expand.codex", settle: 0.25)
        out.append(h9.capture(
            caseId: "INT-010", label: "collapse_codex_models",
            file: "INT-010_collapse_codex.png", outURL: outURL,
            assertionsPassed: colCdx.ok && h9.uiState.expandedAgentId == nil && abs(h9.currentHeight - baseH) < 3.0,
            notes: ["codex collapsed \(Int(h9.currentHeight))pt vs base=\(Int(baseH))pt"]
        ))
        covered.formUnion(h9.clickedTargets)

        // INT-011: ALL 7 trend.bar.0..6 hover + click + stationary chart 0.0pt check
        let h11 = E2EPanelHarness(store: makeFixtureStore(payload: makeHeavyAllAgentsPayload()), uiState: PopoverUIState(), scheme: .dark)
        var hoverHits = 0
        for idx in 0..<7 {
            if h11.moveTo("trend.bar.\(idx)") && h11.uiState.hoveredDayIdx == idx {
                hoverHits += 1
            }
        }
        let hover0Ok = h11.moveTo("trend.bar.0") && h11.uiState.hoveredDayIdx == 0
        out.append(h11.capture(
            caseId: "INT-011", label: "hover_day0_peak",
            file: "INT-011_hover_day0.png", outURL: outURL,
            assertionsPassed: hoverHits == 7 && hover0Ok,
            notes: ["real syntheticHoverHits=\(hoverHits)/7"]
        ))
        h11.setScheme(.light)
        let hover1Ok = h11.moveTo("trend.bar.1") && h11.uiState.hoveredDayIdx == 1
        out.append(h11.capture(
            caseId: "INT-011", label: "hover_day1_stacked",
            file: "INT-011_hover_day1.png", outURL: outURL,
            assertionsPassed: hover1Ok,
            notes: ["real hover day1=\(hover1Ok)"]
        ))
        let leaveOk = h11.moveToPoint(CGPoint(x: 20, y: 20)) && h11.uiState.hoveredDayIdx == nil
        out.append(h11.capture(
            caseId: "INT-011", label: "leave_restore_today",
            file: "INT-011_leave_today.png", outURL: outURL,
            assertionsPassed: leaveOk,
            notes: ["real leave restore today=\(leaveOk)"]
        ))

        let chartYBefore = h11.targetRects["trend.section"]?.minY ?? -1
        let cBar1 = h11.click("trend.bar.1", settle: 0.34)
        let chartYDay1 = h11.targetRects["trend.section"]?.minY ?? -1
        let stationaryDay1 = chartYBefore > 0 && abs(chartYDay1 - chartYBefore) < 0.5
        // Hover another bar while selected keeps selection locked on 12-26
        _ = h11.moveTo("trend.bar.4")
        let hoverKeepsSel = h11.uiState.selectedDayKey == "2026-12-26"
        _ = h11.moveToPoint(CGPoint(x: 20, y: 20))
        out.append(h11.capture(
            caseId: "INT-011", label: "select_day1_light",
            file: "INT-011_select_day1_light.png", outURL: outURL,
            assertionsPassed: cBar1.ok && h11.uiState.selectedDayKey == "2026-12-26" && stationaryDay1 && hoverKeepsSel,
            notes: [String(format: "chartY=%.2f->%.2f hoverKeepsSel=%d", chartYBefore, chartYDay1, hoverKeepsSel ? 1 : 0)]
        ))

        let cHistExp = h11.click("agent.expand.opencode", settle: 0.25)
        out.append(h11.capture(
            caseId: "INT-011", label: "day1_expand_model",
            file: "INT-011_day1_expand_model.png", outURL: outURL,
            assertionsPassed: cHistExp.ok && h11.uiState.expandedAgentId == "opencode",
            notes: ["12-26 expanded opencode ok=\(cHistExp.ok)"]
        ))

        let cEmpty = h11.click("trend.bar.2", settle: 0.26)
        let chartYEmpty = h11.targetRects["trend.section"]?.minY ?? -1
        let stationaryEmpty = chartYBefore > 0 && abs(chartYEmpty - chartYBefore) < 0.5
        out.append(h11.capture(
            caseId: "INT-011", label: "select_empty_day",
            file: "INT-011_select_empty_day.png", outURL: outURL,
            assertionsPassed: cEmpty.ok && h11.uiState.selectedDayKey == "2026-12-27" && stationaryEmpty && h11.targetRects["usage.empty_state"] != nil,
            notes: [String(format: "empty day chartY=%.2f->%.2f", chartYBefore, chartYEmpty)]
        ))

        let cBack = h11.click("usage.back_today", settle: 0.16)
        let c0On = h11.click("trend.bar.0", settle: 0.14).ok && h11.uiState.selectedDayKey == "2026-12-25"
        let y0 = h11.targetRects["trend.section"]?.minY ?? -1
        let c0Off = h11.click("trend.bar.0", settle: 0.14).ok && h11.uiState.selectedDayKey == nil
        let c3 = h11.click("trend.bar.3", settle: 0.14).ok
        let y3 = h11.targetRects["trend.section"]?.minY ?? -1
        let c4 = h11.click("trend.bar.4", settle: 0.14).ok
        let y4 = h11.targetRects["trend.section"]?.minY ?? -1
        let c5 = h11.click("trend.bar.5", settle: 0.14).ok
        let y5 = h11.targetRects["trend.section"]?.minY ?? -1
        let c6 = h11.click("trend.bar.6", settle: 0.14).ok && h11.uiState.selectedDayKey == nil
        let allStationary = [y0, y3, y4, y5].allSatisfy { abs($0 - chartYBefore) < 0.5 }
        out.append(h11.capture(
            caseId: "INT-011", label: "click_return_and_sweep",
            file: "INT-011_return_today.png", outURL: outURL,
            assertionsPassed: cBack.ok && c0On && c0Off && c3 && c4 && c5 && c6 && allStationary,
            notes: ["allBarsOk=\(c0On && c0Off && c3 && c4 && c5 && c6) allStationary=\(allStationary)"]
        ))

        let pairM = Formatters.tokenPair(day: 520_000_000, total: 1_500_000_000, unit: .m)
        let pairB1 = Formatters.tokenPair(day: 520_000_000, total: 15_000_000_000, unit: .b)
        let pairB2 = Formatters.tokenPair(day: 520_000_000, total: 1_500_000_000, unit: .b)
        let pairZeroM = Formatters.tokenPair(day: 0, total: 1_500_000_000, unit: .m)
        let pairZeroB = Formatters.tokenPair(day: 0, total: 1_500_000_000, unit: .b)
        let pairK = Formatters.tokenPair(day: 12_000, total: 45_000, unit: .m)
        let pairsOk = pairM == ("520M", "1500M")
            && pairB1 == ("0.5B", "15B")
            && pairB2 == ("0.5B", "1.5B")
            && pairZeroM == ("0M", "1500M")
            && pairZeroB == ("0B", "1.5B")
            && pairK == ("12K", "45K")

        let cUnitB = h11.click("trend.unit_toggle", settle: 0.16)
        out.append(h11.capture(
            caseId: "INT-011", label: "unit_toggle_B",
            file: "INT-011_unit_toggle_B.png", outURL: outURL,
            assertionsPassed: cUnitB.ok && h11.store.settings.trendTokenUnit == .b && pairsOk,
            notes: ["unit=\(h11.store.settings.trendTokenUnit.rawValue) pairsOk=\(pairsOk)"]
        ))

        let cUnitM = h11.click("trend.unit_toggle", settle: 0.16)
        out.append(h11.capture(
            caseId: "INT-011", label: "unit_toggle_M",
            file: "INT-011_unit_toggle_M.png", outURL: outURL,
            assertionsPassed: cUnitM.ok && h11.store.settings.trendTokenUnit == .m && pairsOk,
            notes: ["unit=\(h11.store.settings.trendTokenUnit.rawValue) pairsOk=\(pairsOk)"]
        ))
        covered.formUnion(h11.clickedTargets)

        // INT-015: Provider-split OpenCode stats + merged Antigravity + custom oc_* + ZH/EN/Dark
        let s15 = makeFixtureStore(payload: makeProviderSplitPayload())
        s15.setLanguage(.zh)
        let h15 = E2EPanelHarness(store: s15, uiState: PopoverUIState(), scheme: .light)
        let baseH15 = h15.currentHeight
        let noGoogle = !s15.orderedAgentCatalog.contains { $0.id == "google" }
        let cArk = h15.click("agent.expand.ark", settle: 0.22)
        let cBln = h15.click("agent.expand.bailian", settle: 0.22)
        let cLoc = h15.click("agent.expand.local", settle: 0.22)
        out.append(h15.capture(
            caseId: "INT-015", label: "split_light",
            file: "INT-015_split_light.png", outURL: outURL,
            assertionsPassed: noGoogle && cArk.ok && cBln.ok && cLoc.ok && h15.currentHeight > baseH15 + 10.0,
            notes: ["ark/bailian/local expanded clean, noGoogle=\(noGoogle)"]
        ))
        h15.setScheme(.dark)
        out.append(h15.capture(
            caseId: "INT-015", label: "split_dark",
            file: "INT-015_split_dark.png", outURL: outURL,
            assertionsPassed: noGoogle,
            notes: ["dark split stats"]
        ))
        h15.setScheme(.light)
        _ = h15.click("agent.expand.local", settle: 0.18)
        let c15Day = h15.click("trend.bar.1", settle: 0.28)
        out.append(h15.capture(
            caseId: "INT-015", label: "split_day_zh",
            file: "INT-015_split_day_zh.png", outURL: outURL,
            assertionsPassed: c15Day.ok && h15.uiState.selectedDayKey == "2026-12-26",
            notes: ["ZH 12-26 split breakdown"]
        ))
        _ = h15.click("usage.back_today", settle: 0.16)
        s15.setLanguage(.en)
        out.append(h15.capture(
            caseId: "INT-015", label: "split_en",
            file: "INT-015_split_en.png", outURL: outURL,
            assertionsPassed: s15.visibleAgentLegend.contains { $0.id == "ark" && $0.name == "Volcengine Ark" },
            notes: ["EN localized split legend"]
        ))
        covered.formUnion(h15.clickedTargets)

        // INT-017: EXACT User Bug Regressions (Image 1 Zero-Usage, Image 2 Model Overlap, Short-Screen Scroll)
        // 17a: Mixed zero-usage today (2 active + 3 inactive -> zero dimmed dash rows, quiet summary line)
        let s17Mix = makeFixtureStore(payload: makeMixedZeroUsagePayload())
        s17Mix.setLanguage(.en)
        let h17Mix = E2EPanelHarness(store: s17Mix, uiState: PopoverUIState(), scheme: .dark)
        let noDashCodex = h17Mix.targetRects["usage.row.codex"] == nil && h17Mix.targetRects["usage.row.opencode"] == nil
        let hasInactiveLine = h17Mix.targetRects["usage.inactive_summary"] != nil
        out.append(h17Mix.capture(
            caseId: "INT-017", label: "zero_usage_mixed_today_en_dark",
            file: "INT-017_zero_mixed_en_dark.png", outURL: outURL,
            assertionsPassed: noDashCodex && hasInactiveLine,
            notes: ["noDashRows=\(noDashCodex) hasInactiveSummary=\(hasInactiveLine)"]
        ))
        s17Mix.setLanguage(.zh)
        h17Mix.setScheme(.light)
        out.append(h17Mix.capture(
            caseId: "INT-017", label: "zero_usage_mixed_today_zh_light",
            file: "INT-017_zero_mixed_zh_light.png", outURL: outURL,
            assertionsPassed: h17Mix.targetRects["usage.inactive_summary"] != nil,
            notes: ["ZH mixed zero-usage"]
        ))

        // 17b: All-empty today + all-hidden agents hides card
        let s17Empty = makeFixtureStore(payload: makeAllEmptyWeekPayload())
        s17Empty.setLanguage(.en)
        let h17Empty = E2EPanelHarness(store: s17Empty, uiState: PopoverUIState(), scheme: .light)
        let emptyShown = h17Empty.targetRects["usage.empty_state"] != nil
        out.append(h17Empty.capture(
            caseId: "INT-017", label: "all_empty_today_and_week",
            file: "INT-017_all_empty_week.png", outURL: outURL,
            assertionsPassed: emptyShown,
            notes: ["all-empty state shown=\(emptyShown)"]
        ))
        s17Empty.settings.hiddenAgents = ["antigravity", "opencode", "codex"]
        h17Empty.pump(0.18)
        let cardHiddenAll = h17Empty.targetRects["trend.section"] == nil
        out.append(h17Empty.capture(
            caseId: "INT-017", label: "all_agents_hidden_hides_card",
            file: "INT-017_all_agents_hidden.png", outURL: outURL,
            assertionsPassed: cardHiddenAll,
            notes: ["usage card hidden when all agents hidden=\(cardHiddenAll)"]
        ))

        // 17c: EXACT Image 2 Regression — 5 active providers on 12-26, expand OpenCode (3 models) + 6-model drawers + simultaneous quota+model expand
        let s17Ov = makeFixtureStore(payload: makeImage2OverlapRegressionPayload())
        s17Ov.setLanguage(.en)
        let h17Ov = E2EPanelHarness(store: s17Ov, uiState: PopoverUIState(), scheme: .dark, maxContentHeight: 900)
        let cSel26 = h17Ov.click("trend.bar.1", settle: 0.24)
        let h26Collapsed = h17Ov.currentHeight
        let cExpOpc = h17Ov.click("agent.expand.opencode", settle: 0.26)
        let h26Expanded = h17Ov.currentHeight
        out.append(h17Ov.capture(
            caseId: "INT-017", label: "image2_exact_5row_opencode_3models",
            file: "INT-017_image2_fixed_dark.png", outURL: outURL,
            assertionsPassed: cSel26.ok && cExpOpc.ok && h26Expanded > h26Collapsed + 30.0,
            notes: ["5-row 12-26 collapsed=\(Int(h26Collapsed))pt expanded=\(Int(h26Expanded))pt"]
        ))

        // 6-model drawer at LAST row (local) + simultaneous quota expansion!
        let cExpQ = h17Ov.click("quota.expand.ark", settle: 0.24)
        let cExpLoc6 = h17Ov.click("agent.expand.local", settle: 0.28)
        let hBoth = h17Ov.currentHeight
        out.append(h17Ov.capture(
            caseId: "INT-017", label: "6models_last_row_plus_quota_expand",
            file: "INT-017_6models_plus_quota.png", outURL: outURL,
            assertionsPassed: cExpQ.ok && cExpLoc6.ok && hBoth > h26Expanded + 20.0,
            notes: ["simultaneous ark+local(6 models) height=\(Int(hBoth))pt"]
        ))

        // 17d: Short-screen constrained viewport (maxContentHeight = 520): ACTUALLY scroll, click trend.bar.1, expand OpenCode (3 models), verify zero overlap + visible chart!
        let h17Scroll = E2EPanelHarness(store: makeFixtureStore(payload: makeImage2OverlapRegressionPayload()), uiState: PopoverUIState(), scheme: .dark, maxContentHeight: 520)
        let scrolledDown1 = h17Scroll.scrollToBottom()
        let cScrollDay = h17Scroll.click("trend.bar.1", settle: 0.26)
        let scrollSelOk = cScrollDay.ok && h17Scroll.uiState.selectedDayKey == "2026-12-26"
        _ = h17Scroll.scrollToShowTarget("agent.expand.opencode")
        let cScrollExp = h17Scroll.click("agent.expand.opencode", settle: 0.26)
        let scrollExpOk = cScrollExp.ok && h17Scroll.uiState.expandedAgentId == "opencode"
        let scrolledDown2 = h17Scroll.scrollToBottom()
        let scrollCapped = h17Scroll.currentHeight <= 521.0
        let scrollChartVisible: Bool = {
            guard let vp = h17Scroll.targetRects["cards.viewport"],
                  let trend = h17Scroll.targetRects["trend.section"] else { return false }
            return trend.minY >= vp.minY - 2 && trend.maxY <= vp.maxY + 4
        }()
        out.append(h17Scroll.capture(
            caseId: "INT-017", label: "short_screen_scroll_520pt",
            file: "INT-017_short_screen_scroll.png", outURL: outURL,
            assertionsPassed: scrolledDown1 && scrolledDown2 && scrollSelOk && scrollExpOk && scrollCapped && scrollChartVisible,
            notes: [
                "max=520pt actual=\(Int(h17Scroll.currentHeight))pt",
                "scrolled=(\(scrolledDown1),\(scrolledDown2)) sel=\(scrollSelOk) exp=\(scrollExpOk) chartVis=\(scrollChartVisible)"
            ],
            expectScrollable: true
        ))
        covered.formUnion(h17Ov.clickedTargets)

        // INT-012: Live end-to-end packaged quotabar-core execution (NO cached snapshot fallback!)
        let coreURL = QuotaStore.resolveCoreBinaryURL()
        var liveOk = false
        var liveNote = "core binary missing: \(coreURL.path)"
        let liveStore = QuotaStore(startPolling: false, persistSettings: false)
        if let data = QuotaStore.runCoreProcess(binaryURL: coreURL, args: ["--stats-only"]) {
            let dec = JSONDecoder()
            dec.keyDecodingStrategy = .convertFromSnakeCase
            if let stats = try? dec.decode(LocalStats.self, from: data) {
                var p = makeStandardPayload(displayMode: "auto")
                p.stats = stats
                liveStore.payload = p
                let hasAgy = stats.todayAgents.contains { $0.id == "antigravity" }
                let hasBln = stats.todayAgents.first(where: { $0.id == "bailian" })?.totalTokens ?? 0
                let hasCdx = stats.todayAgents.first(where: { $0.id == "codex" })?.totalTokens ?? 0
                liveOk = hasAgy && stats.days.count == 7
                liveNote = "live stats-only OK today=\(stats.todayTotalTokens) bln=\(hasBln) cdx=\(hasCdx)"
            } else {
                liveNote = "failed to decode --stats-only JSON"
            }
        }
        let h12 = E2EPanelHarness(store: liveStore, uiState: PopoverUIState(), scheme: .light)
        out.append(h12.capture(
            caseId: "INT-012", label: "live_collector_light",
            file: "INT-012_live_light.png", outURL: outURL,
            assertionsPassed: liveOk,
            notes: [liveNote]
        ))
        h12.setScheme(.dark)
        out.append(h12.capture(
            caseId: "INT-012", label: "live_collector_dark",
            file: "INT-012_live_dark.png", outURL: outURL,
            assertionsPassed: liveOk,
            notes: ["live dark mode render"]
        ))

        // INT-018 (Shard 3 Motion): EXACT User Image 1 Reproduction — MOT-01 expand 5 models, MOT-02 collapse, MOT-06 mid-flight reversal
        var motionCases: [MotionCaseSummary] = []
        let sMot = makeFixtureStore(payload: makeUserImage1FiveModelPayload())
        sMot.setLanguage(.en)
        let hMot = E2EPanelHarness(store: sMot, uiState: PopoverUIState(), scheme: .dark, maxContentHeight: 900)
        motionCases.append(hMot.recordMotion(
            id: "MOT-01",
            label: "antigravity_5models_expand_dark",
            dirURL: outURL.appendingPathComponent("motion/MOT-01", isDirectory: true),
            relDir: "motion/MOT-01",
            durationSec: 0.34,
            expectMonotonic: .expanding,
            expectIntermediateFrames: true,
            progressKey: "agent:antigravity"
        ) {
            _ = hMot.click("agent.expand.antigravity", settle: 0.0)
        })

        motionCases.append(hMot.recordMotion(
            id: "MOT-02",
            label: "antigravity_5models_collapse_dark",
            dirURL: outURL.appendingPathComponent("motion/MOT-02", isDirectory: true),
            relDir: "motion/MOT-02",
            durationSec: 0.34,
            expectMonotonic: .collapsing,
            expectIntermediateFrames: true,
            progressKey: "agent:antigravity"
        ) {
            _ = hMot.click("agent.expand.antigravity", settle: 0.0)
        })

        motionCases.append(hMot.recordMotion(
            id: "MOT-06",
            label: "rapid_midflight_reversal_dark",
            dirURL: outURL.appendingPathComponent("motion/MOT-06", isDirectory: true),
            relDir: "motion/MOT-06",
            durationSec: 0.36,
            expectMonotonic: .any,
            expectIntermediateFrames: true,
            progressKey: "agent:antigravity",
            midAction: { _ in
                _ = hMot.click("agent.expand.antigravity", settle: 0.0)
            }
        ) {
            _ = hMot.click("agent.expand.antigravity", settle: 0.0)
        })

        // Production-clock regression check: verify manualClockMode == false never leaks
        // currentTimeOverride across idle gaps > 210ms and animates smoothly on the 2nd action.
        let prodInitialClean = !hMot.uiState.motion.manualClockMode && hMot.uiState.motion.currentTimeOverride == nil
        _ = hMot.click("agent.expand.antigravity", settle: 0.0)
        hMot.waitForMotionSettle()
        let prodAfterFirstOk = hMot.uiState.motion.progress(for: "agent:antigravity") >= 0.99
            && hMot.uiState.motion.currentTimeOverride == nil
        hMot.pump(0.30)
        _ = hMot.click("agent.expand.antigravity", settle: 0.0)
        hMot.pump(0.045)
        let prodMidProg = Double(hMot.uiState.motion.progress(for: "agent:antigravity"))
        let prodMidOk = prodMidProg > 0.05 && prodMidProg < 0.95
        hMot.waitForMotionSettle()
        let prodSettledOk = hMot.uiState.motion.progress(for: "agent:antigravity") <= 0.001
            && hMot.uiState.motion.currentTimeOverride == nil
        hMot.uiState.motion.currentTimeOverride = 1234.0
        hMot.uiState.motion.resetAll()
        let prodResetOk = hMot.uiState.motion.currentTimeOverride == nil
        let prodClockOk = prodInitialClean && prodAfterFirstOk && prodMidOk && prodSettledOk && prodResetOk
        let prodNote = String(
            format: "prodClockOk=%@ (init=%@ first=%@ midProg=%.3f settled=%@ reset=%@)",
            prodClockOk ? "true" : "false",
            prodInitialClean ? "true" : "false",
            prodAfterFirstOk ? "true" : "false",
            prodMidProg,
            prodSettledOk ? "true" : "false",
            prodResetOk ? "true" : "false"
        )
        if let lastIdx = motionCases.indices.last {
            let old = motionCases[lastIdx]
            let updatedNotes = old.notes + [prodNote]
            let updated = MotionCaseSummary(
                id: old.id,
                label: old.label,
                passed: old.passed && prodClockOk,
                videoFile: old.videoFile,
                filmstripFile: old.filmstripFile,
                jsonFile: old.jsonFile,
                frameCount: old.frameCount,
                distinctHeights: old.distinctHeights,
                maxBrandDriftPx: old.maxBrandDriftPx,
                maxBrandRectDriftPt: old.maxBrandRectDriftPt,
                maxPanelTopDriftPt: old.maxPanelTopDriftPt,
                maxOverlapPt: old.maxOverlapPt,
                monotonicOk: old.monotonicOk,
                notes: updatedNotes
            )
            motionCases[lastIdx] = updated
            let mot06JsonURL = outURL.appendingPathComponent("motion/MOT-06/motion.json")
            if let data = try? Data(contentsOf: mot06JsonURL),
               var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let encSummary = try? JSONEncoder().encode(updated),
               let summaryObj = try? JSONSerialization.jsonObject(with: encSummary) {
                dict["summary"] = summaryObj
                if let outData = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) {
                    try? outData.write(to: mot06JsonURL, options: .atomic)
                }
            }
        }
        covered.formUnion(hMot.clickedTargets)

        // INT-019..022: Hour / Day / Month Period Switcher + 24h & 6m Drill-Down + Unit Toggle
        let sPer = makeFixtureStore(payload: makePeriodSwitcherPayload())
        sPer.setLanguage(.en)
        let hPer = E2EPanelHarness(store: sPer, uiState: PopoverUIState(), scheme: .dark)
        let perBaseChartY = hPer.targetRects["trend.section"]?.minY ?? -1

        // INT-019: Cycle Day -> Hour -> Month -> Day, verify 0.0pt chart jump
        let cToHour = hPer.click("trend.period_toggle", settle: 0.16)
        let perHourChartY = hPer.targetRects["trend.section"]?.minY ?? -1
        let hourDriftOk = perBaseChartY > 0 && abs(perHourChartY - perBaseChartY) < 0.5
        out.append(hPer.capture(
            caseId: "INT-019", label: "hour_view_dark",
            file: "INT-019_hour_view_dark.png", outURL: outURL,
            assertionsPassed: cToHour.ok && sPer.settings.trendPeriod == .hour && hourDriftOk,
            notes: [String(format: "period=%@ chartY=%.2f->%.2f", sPer.settings.trendPeriod.rawValue, perBaseChartY, perHourChartY)]
        ))

        // INT-020: Hover ALL 24 hour bars + yesterday readout + click current hour (23) drill-down
        var hourHoverHits = 0
        for idx in 0..<24 {
            if hPer.moveTo("trend.hour.bar.\(idx)") && hPer.uiState.hoveredDayIdx == idx {
                hourHoverHits += 1
            }
        }
        let hYestHover = hPer.moveTo("trend.hour.bar.4") && hPer.uiState.hoveredDayIdx == 4
        hPer.setScheme(.light)
        out.append(hPer.capture(
            caseId: "INT-020", label: "hour_hover_yesterday",
            file: "INT-020_hour_hover_yesterday.png", outURL: outURL,
            assertionsPassed: hourHoverHits == 24 && hYestHover,
            notes: ["hourHoverHits=\(hourHoverHits)/24"]
        ))

        // Sweep click across all 24 hour bars (ends with bar 23 current hour selected!)
        var hourClickOk = true
        for idx in 0..<23 {
            if !hPer.click("trend.hour.bar.\(idx)", settle: 0.03).ok { hourClickOk = false }
        }
        let cHourNow = hPer.click("trend.hour.bar.23", settle: 0.16)
        let hourNowKey = sPer.payload.stats.hours.last?.dateKey
        out.append(hPer.capture(
            caseId: "INT-020", label: "hour_click_now",
            file: "INT-020_hour_click_now.png", outURL: outURL,
            assertionsPassed: hourClickOk && cHourNow.ok && hPer.uiState.selectedDayKey == hourNowKey && hourNowKey != nil,
            notes: ["all24Click=\(hourClickOk && cHourNow.ok) selected=\(hPer.uiState.selectedDayKey ?? "nil")"]
        ))

        // Switch Hour -> Month: clears selection, keeps 0.0pt chart Y, hover period_toggle to verify 2B hover pill + ↕
        let cToMonth = hPer.click("trend.period_toggle", settle: 0.16)
        _ = hPer.moveTo("trend.period_toggle")
        let perMonthChartY = hPer.targetRects["trend.section"]?.minY ?? -1
        let monthDriftOk = perBaseChartY > 0 && abs(perMonthChartY - perBaseChartY) < 0.5
        out.append(hPer.capture(
            caseId: "INT-019", label: "month_view_light",
            file: "INT-019_month_view_light.png", outURL: outURL,
            assertionsPassed: cToMonth.ok && sPer.settings.trendPeriod == .month && hPer.uiState.selectedDayKey == nil && monthDriftOk,
            notes: [String(format: "period=%@ chartY=%.2f->%.2f", sPer.settings.trendPeriod.rawValue, perBaseChartY, perMonthChartY)]
        ))

        // INT-021: Hover & click ALL 6 month bars (pre-history empty, partial Nov clean readout 1A, prior-year Dec 2026, current Jan)
        var monthHoverHits = 0
        for idx in 0..<6 {
            if hPer.moveTo("trend.month.bar.\(idx)") && hPer.uiState.hoveredDayIdx == idx {
                monthHoverHits += 1
            }
        }
        let cM0 = hPer.click("trend.month.bar.0", settle: 0.08).ok
        let cM1 = hPer.click("trend.month.bar.1", settle: 0.08).ok
        let cM2 = hPer.click("trend.month.bar.2", settle: 0.08).ok
        let cM3 = hPer.click("trend.month.bar.3", settle: 0.32).ok
        _ = hPer.moveToPoint(CGPoint(x: 20, y: 20))
        hPer.pump(0.18)
        out.append(hPer.capture(
            caseId: "INT-021", label: "month_click_nov_clean",
            file: "INT-021_month_click_nov_clean.png", outURL: outURL,
            assertionsPassed: cM3 && hPer.uiState.selectedDayKey == "2026-11",
            notes: ["selected=2026-11 clean readout (no 11-15+ or 854s)"]
        ))
        let cM4 = hPer.click("trend.month.bar.4", settle: 0.32).ok
        _ = hPer.moveToPoint(CGPoint(x: 20, y: 20))
        hPer.pump(0.18)
        let decSelOk = hPer.uiState.selectedDayKey == "2026-12"
        out.append(hPer.capture(
            caseId: "INT-021", label: "month_click_dec",
            file: "INT-021_month_click_dec.png", outURL: outURL,
            assertionsPassed: monthHoverHits == 6 && cM0 && cM1 && cM2 && cM3 && cM4 && decSelOk,
            notes: ["monthHover=\(monthHoverHits)/6 selected=\(hPer.uiState.selectedDayKey ?? "nil")"]
        ))

        // Switch to ZH + click current month bar 5 (Jan 2027) + toggle B unit (INT-022)
        sPer.setLanguage(.zh)
        let cM5 = hPer.click("trend.month.bar.5", settle: 0.16).ok
        let cMonthB = hPer.click("trend.unit_toggle", settle: 0.18).ok
        out.append(hPer.capture(
            caseId: "INT-022", label: "month_jan_zh_unit_B",
            file: "INT-022_month_jan_zh_unit_B.png", outURL: outURL,
            assertionsPassed: cM5 && hPer.uiState.selectedDayKey == "2027-01" && cMonthB && sPer.settings.trendTokenUnit == .b,
            notes: ["selected=\(hPer.uiState.selectedDayKey ?? "nil") unit=\(sPer.settings.trendTokenUnit.rawValue)"]
        ))

        // Cycle Month -> Day (back to English & M unit)
        sPer.setLanguage(.en)
        let cBackDay = hPer.click("trend.period_toggle", settle: 0.16)
        _ = hPer.click("trend.unit_toggle", settle: 0.12)
        let perBackDayY = hPer.targetRects["trend.section"]?.minY ?? -1
        let backDayDriftOk = perBaseChartY > 0 && abs(perBackDayY - perBaseChartY) < 0.5
        out.append(hPer.capture(
            caseId: "INT-019", label: "back_day_light",
            file: "INT-019_back_day_light.png", outURL: outURL,
            assertionsPassed: cBackDay.ok && sPer.settings.trendPeriod == .day && hPer.uiState.selectedDayKey == nil && backDayDriftOk,
            notes: [String(format: "period=%@ chartY=%.2f->%.2f", sPer.settings.trendPeriod.rawValue, perBaseChartY, perBackDayY)]
        ))

        // MOT-07: 60fps recording of Day -> Hour -> Month -> Day title-click cycle
        let sMot7 = makeFixtureStore(payload: makePeriodSwitcherPayload())
        sMot7.setLanguage(.en)
        let hMot7 = E2EPanelHarness(store: sMot7, uiState: PopoverUIState(), scheme: .dark)
        motionCases.append(hMot7.recordMotion(
            id: "MOT-07",
            label: "period_cycle_day_hour_month_dark",
            dirURL: outURL.appendingPathComponent("motion/MOT-07", isDirectory: true),
            relDir: "motion/MOT-07",
            durationSec: 0.34,
            expectMonotonic: .any,
            expectIntermediateFrames: false,
            midAction: { _ in
                _ = hMot7.click("trend.period_toggle", settle: 0.0)
            }
        ) {
            _ = hMot7.click("trend.period_toggle", settle: 0.0)
        })

        covered.formUnion(hPer.clickedTargets)
        covered.formUnion(hMot7.clickedTargets)

        return (out, covered, motionCases)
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

    private static func makeAllAuthRequiredPayload() -> AppPayload {
        var p = makeStandardPayload(displayMode: "auto")
        p.quotas = p.quotas.map { q in
            QuotaEntry(
                id: q.id, shortTag: q.shortTag, name: q.name, plan: q.plan,
                status: "auth_required", message: "登录已失效",
                windows: [], primaryPercent: nil, maxPercent: nil, reloginSupported: true
            )
        }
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

    private static func makeUserImage1FiveModelPayload() -> AppPayload {
        var p = makeStandardPayload(displayMode: "icon_only")
        p.quotas[0] = QuotaEntry(
            id: "agy_gemini", shortTag: "AGY", name: "Antigravity · Gemini", plan: "Ultra",
            status: "ok", message: nil,
            windows: [
                QuotaWindow(key: "5h", label: "5h", usedPercent: 11.0, pacePercent: 22.0, resetAt: isoOffsetHours(4.0), detail: nil),
                QuotaWindow(key: "weekly", label: "周", usedPercent: 91.0, pacePercent: 86.0, resetAt: isoOffsetHours(24), detail: nil),
            ],
            primaryPercent: 11.0, maxPercent: 91.0, reloginSupported: true
        )
        p.stats = LocalStats(
            todayTotalTokens: 224_000_000,
            todayCacheHitPercent: 94.0,
            todaySessions: 55,
            todayAgents: [
                AgentUsageRow(
                    id: "antigravity", name: "Antigravity",
                    totalTokens: 205_000_000, inputTokens: 13_300_000, cacheTokens: 190_600_000, outputTokens: 1_100_000,
                    cacheHitPercent: 94.0, sessions: 23, paceMultiplier: 1.5,
                    models: [
                        ModelUsageRow(model: "gemini-helium-high", totalTokens: 79_700_000, inputTokens: 5_100_000, cacheTokens: 74_100_000, outputTokens: 500_000, sharePercent: 38.9),
                        ModelUsageRow(model: "Gemini Helium XHigh", totalTokens: 52_700_000, inputTokens: 3_400_000, cacheTokens: 49_000_000, outputTokens: 300_000, sharePercent: 25.7),
                        ModelUsageRow(model: "Gemini Hydrogen", totalTokens: 48_400_000, inputTokens: 3_200_000, cacheTokens: 45_000_000, outputTokens: 200_000, sharePercent: 23.6),
                        ModelUsageRow(model: "Gemini Neon High", totalTokens: 22_600_000, inputTokens: 1_500_000, cacheTokens: 21_000_000, outputTokens: 100_000, sharePercent: 11.0),
                        ModelUsageRow(model: "gemini-helium-medium", totalTokens: 1_600_000, inputTokens: 100_000, cacheTokens: 1_500_000, outputTokens: 0, sharePercent: 0.8),
                    ]
                ),
                AgentUsageRow(id: "ark", name: "火山方舟", totalTokens: 1_700_000, inputTokens: 251_000, cacheTokens: 1_440_000, outputTokens: 9_000, cacheHitPercent: 85.0, sessions: 27, paceMultiplier: 0.6, models: [
                    ModelUsageRow(model: "deepseek-v4.1-flash-1214", totalTokens: 1_700_000, inputTokens: 251_000, cacheTokens: 1_440_000, outputTokens: 9_000, sharePercent: 100.0),
                ]),
                AgentUsageRow(id: "codex", name: "Codex", totalTokens: 5_300_000, inputTokens: 268_000, cacheTokens: 5_011_000, outputTokens: 21_000, cacheHitPercent: 95.0, sessions: 3, paceMultiplier: 0.8, models: [
                    ModelUsageRow(model: "gpt-6.3-astra", totalTokens: 5_300_000, inputTokens: 268_000, cacheTokens: 5_011_000, outputTokens: 21_000, sharePercent: 100.0),
                ]),
                AgentUsageRow(id: "bailian", name: "阿里云百炼", totalTokens: 12_000_000, inputTokens: 512_000, cacheTokens: 11_240_000, outputTokens: 248_000, cacheHitPercent: 96.0, sessions: 2, paceMultiplier: 2.8, models: [
                    ModelUsageRow(model: "qwen4-max", totalTokens: 12_000_000, inputTokens: 512_000, cacheTokens: 11_240_000, outputTokens: 248_000, sharePercent: 100.0),
                ]),
                AgentUsageRow(id: "opencode", name: "OpenCode", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, paceMultiplier: nil, models: []),
                AgentUsageRow(id: "local", name: "本地模型", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, paceMultiplier: nil, models: []),
            ],
            days: makeStandard7Days()
        )
        return p
    }

    private static func makeMixedZeroUsagePayload() -> AppPayload {
        var p = makeStandardPayload(displayMode: "icon_only")
        var days = makeStandard7Days()
        days[6] = DailyUsageBar(dateKey: "2026-12-31", label: "12-31", totalTokens: 153_747_000, inputTokens: 10_926_000, cacheTokens: 142_048_000, outputTokens: 773_000, cacheHitPercent: 93.0, sessions: 34, agents: [
            DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 153_000_000, inputTokens: 10_800_000, cacheTokens: 141_431_000, outputTokens: 769_000, cacheHitPercent: 93.0, sessions: 22),
            DailyAgentBreakdown(id: "ark", name: "火山方舟", totalTokens: 747_000, inputTokens: 126_000, cacheTokens: 617_000, outputTokens: 4_000, cacheHitPercent: 83.0, sessions: 12),
        ])
        p.stats = LocalStats(
            todayTotalTokens: 153_747_000,
            todayCacheHitPercent: 93.0,
            todaySessions: 34,
            todayAgents: [
                AgentUsageRow(id: "antigravity", name: "Antigravity", totalTokens: 153_000_000, inputTokens: 10_800_000, cacheTokens: 141_431_000, outputTokens: 769_000, cacheHitPercent: 93.0, sessions: 22, paceMultiplier: 1.4, models: [
                    ModelUsageRow(model: "Gemini Helium High", totalTokens: 153_000_000, inputTokens: 10_800_000, cacheTokens: 141_431_000, outputTokens: 769_000, sharePercent: 100.0)
                ]),
                AgentUsageRow(id: "ark", name: "火山方舟", totalTokens: 747_000, inputTokens: 126_000, cacheTokens: 617_000, outputTokens: 4_000, cacheHitPercent: 83.0, sessions: 12, paceMultiplier: 0.2, models: [
                    ModelUsageRow(model: "deepseek-v4.1-flash-1214", totalTokens: 747_000, inputTokens: 126_000, cacheTokens: 617_000, outputTokens: 4_000, sharePercent: 100.0)
                ]),
                AgentUsageRow(id: "opencode", name: "OpenCode", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, paceMultiplier: nil, models: []),
                AgentUsageRow(id: "codex", name: "Codex", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, paceMultiplier: nil, models: []),
                AgentUsageRow(id: "local", name: "本地模型", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, paceMultiplier: nil, models: []),
            ],
            days: days
        )
        return p
    }

    private static func makeAllEmptyWeekPayload() -> AppPayload {
        var p = makeStandardPayload(displayMode: "auto")
        let emptyDays = (25...31).map { d in
            DailyUsageBar(dateKey: String(format: "2026-12-%02d", d), label: String(format: "12-%02d", d), totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, agents: [])
        }
        p.stats = LocalStats(
            todayTotalTokens: 0,
            todayCacheHitPercent: 0,
            todaySessions: 0,
            todayAgents: [
                AgentUsageRow(id: "antigravity", name: "Antigravity", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, paceMultiplier: nil, models: []),
                AgentUsageRow(id: "opencode", name: "OpenCode", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, paceMultiplier: nil, models: []),
                AgentUsageRow(id: "codex", name: "Codex", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, paceMultiplier: nil, models: []),
            ],
            days: emptyDays
        )
        return p
    }

    private static func makeImage2OverlapRegressionPayload() -> AppPayload {
        var p = makeStandardPayload(displayMode: "icon_only")
        p.stats = LocalStats(
            todayTotalTokens: 154_000_000,
            todayCacheHitPercent: 93.0,
            todaySessions: 34,
            todayAgents: [
                AgentUsageRow(id: "antigravity", name: "Antigravity", totalTokens: 153_000_000, inputTokens: 10_800_000, cacheTokens: 141_431_000, outputTokens: 769_000, cacheHitPercent: 93.0, sessions: 22, paceMultiplier: 1.4, models: [
                    ModelUsageRow(model: "Gemini Helium High", totalTokens: 153_000_000, inputTokens: 10_800_000, cacheTokens: 141_431_000, outputTokens: 769_000, sharePercent: 100.0)
                ]),
                AgentUsageRow(id: "ark", name: "火山方舟", totalTokens: 747_000, inputTokens: 126_000, cacheTokens: 617_000, outputTokens: 4_000, cacheHitPercent: 83.0, sessions: 12, paceMultiplier: 0.2, models: [
                    ModelUsageRow(model: "deepseek-v4.1-flash-1214", totalTokens: 747_000, inputTokens: 126_000, cacheTokens: 617_000, outputTokens: 4_000, sharePercent: 100.0)
                ]),
                AgentUsageRow(id: "opencode", name: "OpenCode", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, paceMultiplier: nil, models: []),
                AgentUsageRow(id: "codex", name: "Codex", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, paceMultiplier: nil, models: []),
                AgentUsageRow(id: "local", name: "本地模型", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, paceMultiplier: nil, models: []),
            ],
            days: [
                DailyUsageBar(dateKey: "2026-12-25", label: "12-25", totalTokens: 400_000_000, inputTokens: 20_000_000, cacheTokens: 375_000_000, outputTokens: 5_000_000, cacheHitPercent: 95.0, sessions: 40, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 400_000_000, inputTokens: 20_000_000, cacheTokens: 375_000_000, outputTokens: 5_000_000, cacheHitPercent: 95.0, sessions: 40),
                ]),
                DailyUsageBar(dateKey: "2026-12-26", label: "12-26", totalTokens: 968_078_000, inputTokens: 47_280_000, cacheTokens: 911_191_000, outputTokens: 9_607_000, cacheHitPercent: 95.0, sessions: 106, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 821_000_000, inputTokens: 40_000_000, cacheTokens: 774_100_000, outputTokens: 6_900_000, cacheHitPercent: 95.0, sessions: 55, models: [
                        ModelUsageRow(model: "Gemini Carbon High", totalTokens: 821_000_000, inputTokens: 40_000_000, cacheTokens: 774_100_000, outputTokens: 6_900_000, sharePercent: 100.0)
                    ]),
                    DailyAgentBreakdown(id: "ark", name: "火山方舟", totalTokens: 41_700_000, inputTokens: 1_800_000, cacheTokens: 39_273_000, outputTokens: 627_000, cacheHitPercent: 96.0, sessions: 13, models: [
                        ModelUsageRow(model: "deepseek-v4.1-flash-1214", totalTokens: 41_700_000, inputTokens: 1_800_000, cacheTokens: 39_273_000, outputTokens: 627_000, sharePercent: 100.0)
                    ]),
                    DailyAgentBreakdown(id: "opencode", name: "OpenCode", totalTokens: 68_400_000, inputTokens: 3_300_000, cacheTokens: 63_900_000, outputTokens: 1_200_000, cacheHitPercent: 95.0, sessions: 18, models: [
                        ModelUsageRow(model: "iceman-free", totalTokens: 39_600_000, inputTokens: 1_900_000, cacheTokens: 37_000_000, outputTokens: 700_000, sharePercent: 57.9),
                        ModelUsageRow(model: "deepseek-v4.1-flash-free", totalTokens: 23_300_000, inputTokens: 1_100_000, cacheTokens: 21_800_000, outputTokens: 400_000, sharePercent: 34.1),
                        ModelUsageRow(model: "kimi-k3.1-pro", totalTokens: 5_500_000, inputTokens: 300_000, cacheTokens: 5_100_000, outputTokens: 100_000, sharePercent: 8.0),
                    ]),
                    DailyAgentBreakdown(id: "codex", name: "Codex", totalTokens: 36_800_000, inputTokens: 2_100_000, cacheTokens: 33_825_000, outputTokens: 875_000, cacheHitPercent: 94.0, sessions: 19, models: [
                        ModelUsageRow(model: "gpt-6.3-astra", totalTokens: 36_800_000, inputTokens: 2_100_000, cacheTokens: 33_825_000, outputTokens: 875_000, sharePercent: 100.0)
                    ]),
                    DailyAgentBreakdown(id: "local", name: "本地模型", totalTokens: 178_000, inputTokens: 80_000, cacheTokens: 93_000, outputTokens: 5_000, cacheHitPercent: 54.0, sessions: 1, models: [
                        ModelUsageRow(model: "model-alpha-32b", totalTokens: 60_000, inputTokens: 26_000, cacheTokens: 32_000, outputTokens: 2_000, sharePercent: 33.7),
                        ModelUsageRow(model: "model-beta-14b", totalTokens: 40_000, inputTokens: 18_000, cacheTokens: 21_000, outputTokens: 1_000, sharePercent: 22.5),
                        ModelUsageRow(model: "model-gamma-8b", totalTokens: 28_000, inputTokens: 13_000, cacheTokens: 14_000, outputTokens: 1_000, sharePercent: 15.7),
                        ModelUsageRow(model: "model-delta-7b", totalTokens: 22_000, inputTokens: 10_000, cacheTokens: 11_500, outputTokens: 500, sharePercent: 12.4),
                        ModelUsageRow(model: "model-epsilon-3b", totalTokens: 16_000, inputTokens: 7_500, cacheTokens: 8_200, outputTokens: 300, sharePercent: 9.0),
                        ModelUsageRow(model: "model-zeta-1b", totalTokens: 12_000, inputTokens: 5_500, cacheTokens: 6_300, outputTokens: 200, sharePercent: 6.7),
                    ]),
                ]),
                DailyUsageBar(dateKey: "2026-12-27", label: "12-27", totalTokens: 300_000_000, inputTokens: 15_000_000, cacheTokens: 280_000_000, outputTokens: 5_000_000, cacheHitPercent: 95.0, sessions: 30, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 300_000_000, inputTokens: 15_000_000, cacheTokens: 280_000_000, outputTokens: 5_000_000, cacheHitPercent: 95.0, sessions: 30),
                ]),
                DailyUsageBar(dateKey: "2026-12-28", label: "12-28", totalTokens: 250_000_000, inputTokens: 12_000_000, cacheTokens: 234_000_000, outputTokens: 4_000_000, cacheHitPercent: 95.0, sessions: 25, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 250_000_000, inputTokens: 12_000_000, cacheTokens: 234_000_000, outputTokens: 4_000_000, cacheHitPercent: 95.0, sessions: 25),
                ]),
                DailyUsageBar(dateKey: "2026-12-29", label: "12-29", totalTokens: 420_000_000, inputTokens: 20_000_000, cacheTokens: 394_000_000, outputTokens: 6_000_000, cacheHitPercent: 95.0, sessions: 42, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 420_000_000, inputTokens: 20_000_000, cacheTokens: 394_000_000, outputTokens: 6_000_000, cacheHitPercent: 95.0, sessions: 42),
                ]),
                DailyUsageBar(dateKey: "2026-12-30", label: "12-30", totalTokens: 510_000_000, inputTokens: 24_000_000, cacheTokens: 478_000_000, outputTokens: 8_000_000, cacheHitPercent: 95.0, sessions: 51, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 510_000_000, inputTokens: 24_000_000, cacheTokens: 478_000_000, outputTokens: 8_000_000, cacheHitPercent: 95.0, sessions: 51),
                ]),
                DailyUsageBar(dateKey: "2027-01-01", label: "01-01", totalTokens: 154_000_000, inputTokens: 10_926_000, cacheTokens: 142_048_000, outputTokens: 773_000, cacheHitPercent: 93.0, sessions: 34, agents: [
                    DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 153_000_000, inputTokens: 10_800_000, cacheTokens: 141_431_000, outputTokens: 769_000, cacheHitPercent: 93.0, sessions: 22),
                    DailyAgentBreakdown(id: "ark", name: "火山方舟", totalTokens: 747_000, inputTokens: 126_000, cacheTokens: 617_000, outputTokens: 4_000, cacheHitPercent: 83.0, sessions: 12),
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

    private static func makePeriodSwitcherPayload() -> AppPayload {
        var p = makeProviderSplitPayload()
        // Build 24 rolling local hourly bars ending at 2027-01-01 13:00
        let hours: [DailyUsageBar] = (0..<24).map { idx in
            let isYesterday = idx < 10
            let hr = isYesterday ? (14 + idx) : (idx - 10)
            let dayStr = isYesterday ? "2026-12-31" : "2027-01-01"
            let hhStr = String(format: "%02d", hr)
            let key = "\(dayStr)T\(hhStr):00:00+08:00"
            if idx == 12 || idx == 13 || idx == 14 {
                return DailyUsageBar(dateKey: key, label: hhStr, totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, agents: [])
            }
            let agyTok = UInt64(18_000_000 + ((idx * 17) % 45) * 1_000_000)
            let arkTok = UInt64(idx % 3 == 0 ? 6_500_000 : 1_800_000)
            let blnTok = UInt64(idx >= 18 ? 4_200_000 : 0)
            let total = agyTok + arkTok + blnTok
            var segs: [DailyAgentBreakdown] = [
                DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: agyTok, inputTokens: agyTok / 20, cacheTokens: agyTok * 9 / 10, outputTokens: agyTok / 20, cacheHitPercent: 94.7, sessions: 3 + (idx % 4)),
                DailyAgentBreakdown(id: "ark", name: "火山方舟", totalTokens: arkTok, inputTokens: arkTok / 10, cacheTokens: arkTok * 85 / 100, outputTokens: arkTok / 20, cacheHitPercent: 89.5, sessions: 1 + (idx % 2)),
            ]
            if blnTok > 0 {
                segs.append(DailyAgentBreakdown(id: "bailian", name: "阿里云百炼", totalTokens: blnTok, inputTokens: blnTok / 10, cacheTokens: blnTok * 85 / 100, outputTokens: blnTok / 20, cacheHitPercent: 89.5, sessions: 1))
            }
            return DailyUsageBar(
                dateKey: key, label: hhStr,
                totalTokens: total, inputTokens: total / 18, cacheTokens: total * 89 / 100, outputTokens: total / 20,
                cacheHitPercent: 94.1, sessions: 4 + (idx % 5), agents: segs
            )
        }
        // Build 6 calendar months: 3 pre-history empty months + partial Nov + Dec 2026 + Jan 2027
        let months: [DailyUsageBar] = [
            DailyUsageBar(dateKey: "2026-08", label: "2026-08", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, agents: []),
            DailyUsageBar(dateKey: "2026-09", label: "2026-09", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, agents: []),
            DailyUsageBar(dateKey: "2026-10", label: "2026-10", totalTokens: 0, inputTokens: 0, cacheTokens: 0, outputTokens: 0, cacheHitPercent: 0, sessions: 0, agents: []),
            DailyUsageBar(dateKey: "2026-11", label: "2026-11", totalTokens: 2_442_000_000, inputTokens: 120_000_000, cacheTokens: 2_280_000_000, outputTokens: 42_000_000, cacheHitPercent: 95.0, sessions: 854, agents: [
                DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 2_380_000_000, inputTokens: 117_000_000, cacheTokens: 2_223_000_000, outputTokens: 40_000_000, cacheHitPercent: 95.0, sessions: 840),
                DailyAgentBreakdown(id: "local", name: "本地模型", totalTokens: 62_000_000, inputTokens: 3_000_000, cacheTokens: 57_000_000, outputTokens: 2_000_000, cacheHitPercent: 95.0, sessions: 14),
            ]),
            DailyUsageBar(dateKey: "2026-12", label: "2026-12", totalTokens: 12_666_000_000, inputTokens: 630_000_000, cacheTokens: 11_850_000_000, outputTokens: 186_000_000, cacheHitPercent: 94.9, sessions: 1613, agents: [
                DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 11_100_000_000, inputTokens: 550_000_000, cacheTokens: 10_390_000_000, outputTokens: 160_000_000, cacheHitPercent: 95.0, sessions: 1420),
                DailyAgentBreakdown(id: "opencode", name: "OpenCode", totalTokens: 680_000_000, inputTokens: 34_000_000, cacheTokens: 636_000_000, outputTokens: 10_000_000, cacheHitPercent: 94.9, sessions: 92),
                DailyAgentBreakdown(id: "ark", name: "火山方舟", totalTokens: 460_000_000, inputTokens: 23_000_000, cacheTokens: 428_000_000, outputTokens: 9_000_000, cacheHitPercent: 94.9, sessions: 56),
                DailyAgentBreakdown(id: "bailian", name: "阿里云百炼", totalTokens: 246_000_000, inputTokens: 12_000_000, cacheTokens: 229_000_000, outputTokens: 5_000_000, cacheHitPercent: 95.0, sessions: 28),
                DailyAgentBreakdown(id: "codex", name: "Codex", totalTokens: 180_000_000, inputTokens: 11_000_000, cacheTokens: 167_000_000, outputTokens: 2_000_000, cacheHitPercent: 93.8, sessions: 17),
            ]),
            DailyUsageBar(dateKey: "2027-01", label: "2027-01", totalTokens: 1_042_800_000, inputTokens: 53_300_000, cacheTokens: 974_200_000, outputTokens: 15_300_000, cacheHitPercent: 94.8, sessions: 128, agents: [
                DailyAgentBreakdown(id: "antigravity", name: "Antigravity", totalTokens: 861_400_000, inputTokens: 43_200_000, cacheTokens: 807_600_000, outputTokens: 10_600_000, cacheHitPercent: 94.9, sessions: 76),
                DailyAgentBreakdown(id: "opencode", name: "OpenCode", totalTokens: 58_400_000, inputTokens: 2_900_000, cacheTokens: 54_200_000, outputTokens: 1_300_000, cacheHitPercent: 94.9, sessions: 16),
                DailyAgentBreakdown(id: "ark", name: "火山方舟", totalTokens: 46_200_000, inputTokens: 2_100_000, cacheTokens: 43_000_000, outputTokens: 1_100_000, cacheHitPercent: 95.3, sessions: 14),
                DailyAgentBreakdown(id: "bailian", name: "阿里云百炼", totalTokens: 34_800_000, inputTokens: 1_900_000, cacheTokens: 32_100_000, outputTokens: 800_000, cacheHitPercent: 94.4, sessions: 9),
                DailyAgentBreakdown(id: "local", name: "本地模型", totalTokens: 28_600_000, inputTokens: 2_400_000, cacheTokens: 25_100_000, outputTokens: 1_100_000, cacheHitPercent: 91.3, sessions: 11),
                DailyAgentBreakdown(id: "codex", name: "Codex", totalTokens: 13_400_000, inputTokens: 800_000, cacheTokens: 12_200_000, outputTokens: 400_000, cacheHitPercent: 93.8, sessions: 2),
            ]),
        ]
        // Include a 2027-01-01 day entry so hourHeaderLabel differentiates 2026-12-31 vs 2027-01-01 cleanly.
        var days = p.stats.days
        if days.count == 7 {
            days[6] = DailyUsageBar(
                dateKey: "2027-01-01", label: "01-01",
                totalTokens: days[6].totalTokens, inputTokens: days[6].inputTokens,
                cacheTokens: days[6].cacheTokens, outputTokens: days[6].outputTokens,
                cacheHitPercent: days[6].cacheHitPercent, sessions: days[6].sessions, agents: days[6].agents
            )
        }
        p.stats = LocalStats(
            todayTotalTokens: p.stats.todayTotalTokens,
            todayCacheHitPercent: p.stats.todayCacheHitPercent,
            todaySessions: p.stats.todaySessions,
            todayAgents: p.stats.todayAgents,
            days: days,
            hours: hours,
            months: months,
            asOf: "2027-01-01T13:30:00+08:00",
            firstSeenByAgent: [
                "antigravity": "2026-11-17",
                "local": "2026-11-27",
                "codex": "2026-12-24",
                "opencode": "2026-12-24",
                "ark": "2026-12-26",
                "bailian": "2026-12-28",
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
