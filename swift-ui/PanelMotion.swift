import AppKit
import SwiftUI

/// Single-clock 60fps controller driving drawer reveal/collapse progress in exact lockstep
/// with `PanelResizeCoordinator`. Shared identically between production and offscreen E2E.
@MainActor
final class DrawerMotionController: ObservableObject {
    static let defaultDuration: TimeInterval = 0.21

    @Published private(set) var progressByKey: [String: CGFloat] = [:]

    /// Used solely by offscreen deterministic motion E2E recording so software `cacheDisplay`
    /// latency cannot skip intermediate animation frames. Production always uses live 60fps `Timer`.
    var manualClockMode: Bool = false
    var currentTimeOverride: TimeInterval? = nil

    private struct ActiveAnim {
        let startValue: CGFloat
        let targetValue: CGFloat
        let startTime: TimeInterval
        let duration: TimeInterval
    }

    private var activeAnims: [String: ActiveAnim] = [:]
    private var tickTimer: Timer?
    private var groupActiveKey: [String: String] = [:]

    deinit {
        tickTimer?.invalidate()
    }

    func progress(for key: String) -> CGFloat {
        progressByKey[key] ?? 0.0
    }

    func isAnimating(group: String? = nil) -> Bool {
        if let g = group {
            let prefix = "\(g):"
            return activeAnims.keys.contains { $0.hasPrefix(prefix) }
        }
        return !activeAnims.isEmpty
    }

    func resetAll() {
        tickTimer?.invalidate()
        tickTimer = nil
        activeAnims.removeAll()
        groupActiveKey.removeAll()
        currentTimeOverride = nil
        if !progressByKey.isEmpty {
            progressByKey.removeAll()
        }
    }

    func setTarget(group: String, activeId: String?, instant: Bool = false) {
        let nextKey = activeId.map { "\(group):\($0)" }
        let prefix = "\(group):"
        let reduce = instant || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        // Collect every key currently visible or animating inside this group.
        var affectedKeys = Set<String>()
        if let prev = groupActiveKey[group] { affectedKeys.insert(prev) }
        for k in progressByKey.keys where k.hasPrefix(prefix) { affectedKeys.insert(k) }
        for k in activeAnims.keys where k.hasPrefix(prefix) { affectedKeys.insert(k) }
        if let nk = nextKey {
            affectedKeys.insert(nk)
            groupActiveKey[group] = nk
        } else {
            groupActiveKey.removeValue(forKey: group)
        }

        if reduce {
            for k in affectedKeys {
                activeAnims.removeValue(forKey: k)
                if k == nextKey {
                    progressByKey[k] = 1.0
                } else {
                    progressByKey.removeValue(forKey: k)
                }
            }
            if activeAnims.isEmpty {
                stopTimer()
            }
            return
        }

        let now = manualClockMode ? (currentTimeOverride ?? ProcessInfo.processInfo.systemUptime) : ProcessInfo.processInfo.systemUptime
        var changed = false
        for k in affectedKeys {
            let target: CGFloat = (k == nextKey) ? 1.0 : 0.0
            let current = progressByKey[k] ?? 0.0
            if abs(target - current) < 0.001 {
                activeAnims.removeValue(forKey: k)
                if target <= 0.0 {
                    progressByKey.removeValue(forKey: k)
                } else {
                    progressByKey[k] = 1.0
                }
                continue
            }
            // Scale remaining duration proportionally when reversing mid-flight for crisp feel.
            let fracRemaining = abs(target - current)
            let dur = max(0.08, Self.defaultDuration * Double(fracRemaining))
            activeAnims[k] = ActiveAnim(
                startValue: current,
                targetValue: target,
                startTime: now,
                duration: dur
            )
            // Seed key immediately so ExpandableDrawer mounts at height 0 on the very first frame.
            if progressByKey[k] == nil {
                progressByKey[k] = current
            }
            changed = true
        }

        if !manualClockMode && (changed || !activeAnims.isEmpty) {
            startTimerIfNeeded()
        }
    }

    private func startTimerIfNeeded() {
        guard tickTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.step()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    private func stopTimer() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    /// Ease-out cubic: fast crisp response, silky settle, zero overshoot.
    private static func easeOutCubic(_ t: Double) -> CGFloat {
        let clamped = max(0.0, min(1.0, t))
        let inv = 1.0 - clamped
        return CGFloat(1.0 - inv * inv * inv)
    }

    /// Advances all active drawer animations by current uptime. Callable from timer ticks.
    func step(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if manualClockMode {
            currentTimeOverride = now
        } else {
            currentTimeOverride = nil
        }
        guard !activeAnims.isEmpty else {
            stopTimer()
            return
        }

        var nextMap = progressByKey
        var finished: [String] = []

        for (key, anim) in activeAnims {
            let rawT = (now - anim.startTime) / anim.duration
            if rawT >= 1.0 {
                if anim.targetValue <= 0.001 {
                    nextMap.removeValue(forKey: key)
                } else {
                    nextMap[key] = 1.0
                }
                finished.append(key)
            } else {
                let eased = Self.easeOutCubic(rawT)
                let val = anim.startValue + (anim.targetValue - anim.startValue) * eased
                nextMap[key] = max(0.0, min(1.0, val))
            }
        }

        for k in finished {
            activeAnims.removeValue(forKey: k)
        }

        progressByKey = nextMap

        if activeAnims.isEmpty {
            stopTimer()
        }
    }
}

/// Height-clipped drawer container that prevents text bleed over sibling rows at every frame.
struct ExpandableDrawer<Content: View>: View {
    let progress: CGFloat
    let targetId: String?
    @ViewBuilder let content: () -> Content

    @State private var measuredHeight: CGFloat = 0

    init(
        progress: CGFloat,
        targetId: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.progress = progress
        self.targetId = targetId
        self.content = content
    }

    var body: some View {
        let p = max(0.0, min(1.0, progress))
        let revealH: CGFloat = measuredHeight > 0 ? ceil(measuredHeight * p) : 0

        if p > 0.001 {
            let inner = content()
                .fixedSize(horizontal: false, vertical: true)
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(key: DrawerNaturalHeightKey.self, value: geo.size.height)
                    }
                )
                .onPreferenceChange(DrawerNaturalHeightKey.self) { h in
                    let rounded = ceil(h)
                    if rounded > 1 && abs(measuredHeight - rounded) >= 0.5 {
                        measuredHeight = rounded
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .frame(height: revealH, alignment: .top)
                .clipped()
                .opacity(Double(min(1.0, p * 1.45)))
                .allowsHitTesting(p >= 0.99)

            if let tid = targetId, revealH > 1 {
                inner.e2eTarget(tid)
            } else {
                inner
            }
        }
    }
}

struct DrawerNaturalHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

/// Top-anchored synchronous panel resizer shared by `StatusBarController` and `E2EPanelHarness`.
/// Because `DrawerMotionController` already interpolates height at 60fps, applying each height
/// synchronously with `panel.setFrame(..., display: true)` guarantees zero competing animations
/// and zero upward bounce.
@MainActor
final class PanelResizeCoordinator {
    weak var panel: NSPanel?
    weak var hostingView: NSView?
    var anchorTopY: CGFloat = 0
    var maxContentHeight: CGFloat = 720
    var onSettled: (() -> Void)? = nil

    private(set) var currentHeight: CGFloat = 560

    func attach(
        panel: NSPanel,
        hostingView: NSView,
        anchorTopY: CGFloat,
        maxContentHeight: CGFloat
    ) {
        self.panel = panel
        self.hostingView = hostingView
        self.anchorTopY = anchorTopY
        self.maxContentHeight = maxContentHeight
        self.currentHeight = panel.frame.height
    }

    func applyHeight(_ desiredHeight: CGFloat) {
        guard let panel = panel else { return }
        let clamped = max(300, min(maxContentHeight, ceil(desiredHeight)))
        guard abs(clamped - panel.frame.height) >= 1.0 else {
            currentHeight = panel.frame.height
            return
        }
        currentHeight = clamped

        var frame = panel.frame
        frame.size.height = clamped
        frame.origin.y = anchorTopY - clamped
        panel.setFrame(frame, display: true)
        if let hv = hostingView {
            hv.frame = NSRect(x: 0, y: 0, width: frame.width, height: clamped)
            hv.needsLayout = true
            hv.layoutSubtreeIfNeeded()
        }
        panel.invalidateShadow()
        onSettled?()
    }
}
