import SwiftUI

@MainActor
final class PopoverUIState: ObservableObject {
    let motion = DrawerMotionController()
    var latestCardsHeight: CGFloat = 520
    var latestUpdateNoteHeight: CGFloat = 18

    @Published var expandedQuotaId: String? = nil
    @Published var expandedAgentId: String? = nil
    @Published var hoveredDayIdx: Int? = nil
    @Published var selectedDayKey: String? = nil
    @Published var hoveredQuotaId: String? = nil
    @Published var hoveredAgentId: String? = nil
    @Published var hoveredPaceId: String? = nil
    @Published var isPinMenuOpen = false
    @Published var isSettingsOpen = false

    func resetTransient() {
        isPinMenuOpen = false
        isSettingsOpen = false
        hoveredDayIdx = nil
        selectedDayKey = nil
        hoveredQuotaId = nil
        hoveredAgentId = nil
        hoveredPaceId = nil
        expandedQuotaId = nil
        expandedAgentId = nil
        motion.resetAll()
    }

    func selectDay(dateKey: String, isToday: Bool) {
        if isToday || selectedDayKey == dateKey {
            selectedDayKey = nil
        } else {
            selectedDayKey = dateKey
        }
        expandedAgentId = nil
        motion.setTarget(group: "agent", activeId: nil, instant: true)
    }

    func clearSelectedDay() {
        selectedDayKey = nil
        expandedAgentId = nil
        motion.setTarget(group: "agent", activeId: nil, instant: true)
    }

    func onTrendPeriodSwitched() {
        hoveredDayIdx = nil
        selectedDayKey = nil
        expandedAgentId = nil
        motion.setTarget(group: "agent", activeId: nil, instant: true)
    }

    func openSettings() {
        isPinMenuOpen = false
        hoveredPaceId = nil
        isSettingsOpen = true
    }

    func closeSettings() {
        isSettingsOpen = false
    }

    func togglePinMenu() {
        isPinMenuOpen.toggle()
    }

    func selectDisplayMode(_ mode: String, store: QuotaStore) {
        store.setDisplayMode(mode)
        isPinMenuOpen = false
    }

    func toggleRowPin(_ quotaId: String, store: QuotaStore) {
        let next = store.payload.displayMode == "pin:\(quotaId)" ? "auto" : "pin:\(quotaId)"
        store.setDisplayMode(next)
    }

    func toggleQuotaExpand(_ quotaId: String) {
        expandedQuotaId = expandedQuotaId == quotaId ? nil : quotaId
        motion.setTarget(group: "quota", activeId: expandedQuotaId)
    }

    func toggleAgentExpand(_ agentId: String, hasModels: Bool) {
        guard hasModels else { return }
        expandedAgentId = expandedAgentId == agentId ? nil : agentId
        motion.setTarget(group: "agent", activeId: expandedAgentId)
    }

    func hoverDay(_ idx: Int?) {
        hoveredDayIdx = idx
    }

    func hoverQuota(_ id: String?) {
        hoveredQuotaId = id
    }

    func hoverPace(_ id: String?) {
        hoveredPaceId = id
    }
}

struct PaceEvaluation {
    enum Tone {
        case ahead
        case aheadCritical
        case under
        case balanced
    }

    let statusText: String
    let benchmarkText: String
    let tone: Tone
    let diffInt: Int
    let usedInt: Int
    let paceInt: Int

    static func evaluate(window w: QuotaWindow, mode: QuotaViewMode = .used, lang: ResolvedLang = .zh) -> PaceEvaluation? {
        guard let pace = w.pacePercent else { return nil }
        let clampedUsed = max(0.0, min(100.0, w.usedPercent))
        let clampedPace = max(0.0, min(100.0, pace))
        let usedInt = Int(clampedUsed.rounded())
        let paceInt = Int(clampedPace.rounded())
        let diff = usedInt - paceInt
        let wFull = L10n.windowFullLabel(key: w.key, fallback: w.label, lang: lang)

        if mode == .remaining {
            let remPaceInt = 100 - paceInt
            let remText = Formatters.quotaPercentInt(w.usedPercent, mode: .remaining)
            let remInt: Int = {
                if clampedUsed >= 100 { return 0 }
                if clampedUsed > 99 { return 1 }
                if clampedUsed > 0 && clampedUsed < 0.5 { return 99 }
                return 100 - usedInt
            }()
            let remDiff = remInt - remPaceInt // positive => more remaining than benchmark
            let benchmarkText = lang == .en
                ? "\(wFull) · Target \(remPaceInt)% left · \(remText) left"
                : "\(wFull) · 此时应剩 \(remPaceInt)% · 剩余 \(remText)"
            if remDiff < -2 {
                let behind = -remDiff
                let tone: Tone = (behind >= 20 || clampedUsed >= 90) ? .aheadCritical : .ahead
                return PaceEvaluation(
                    statusText: L10n.tr(lang, zh: "消耗偏快 · 低于基准 \(behind) 个百分点", en: "Burning fast · \(behind) pts below target"),
                    benchmarkText: benchmarkText,
                    tone: tone,
                    diffInt: behind,
                    usedInt: usedInt,
                    paceInt: paceInt
                )
            } else if remDiff > 2 {
                return PaceEvaluation(
                    statusText: L10n.tr(lang, zh: "余量充裕 · 高于基准 \(remDiff) 个百分点", en: "Plenty left · +\(remDiff) pts above target"),
                    benchmarkText: benchmarkText,
                    tone: .under,
                    diffInt: -remDiff,
                    usedInt: usedInt,
                    paceInt: paceInt
                )
            } else {
                return PaceEvaluation(
                    statusText: L10n.tr(lang, zh: "节奏均衡 · 基本持平", en: "On pace · Right on target"),
                    benchmarkText: benchmarkText,
                    tone: .balanced,
                    diffInt: -remDiff,
                    usedInt: usedInt,
                    paceInt: paceInt
                )
            }
        }

        let usedText = Formatters.quotaPercentInt(w.usedPercent, mode: .used)
        let benchmarkText = lang == .en
            ? "\(wFull) · Target \(paceInt)% · Used \(usedText)"
            : "\(wFull) · 此时基准 \(paceInt)% · 已用 \(usedText)"
        if diff > 2 {
            let tone: Tone = (diff >= 20 || clampedUsed >= 90) ? .aheadCritical : .ahead
            return PaceEvaluation(
                statusText: L10n.tr(lang, zh: "用量超速 · 高于基准 \(diff) 个百分点", en: "Over target · +\(diff) pts"),
                benchmarkText: benchmarkText,
                tone: tone,
                diffInt: diff,
                usedInt: usedInt,
                paceInt: paceInt
            )
        } else if diff < -2 {
            return PaceEvaluation(
                statusText: L10n.tr(lang, zh: "余量充裕 · 低于基准 \(-diff) 个百分点", en: "Plenty left · \(-diff) pts under target"),
                benchmarkText: benchmarkText,
                tone: .under,
                diffInt: diff,
                usedInt: usedInt,
                paceInt: paceInt
            )
        } else {
            return PaceEvaluation(
                statusText: L10n.tr(lang, zh: "节奏均衡 · 基本持平", en: "On pace · Right on target"),
                benchmarkText: benchmarkText,
                tone: .balanced,
                diffInt: diff,
                usedInt: usedInt,
                paceInt: paceInt
            )
        }
    }
}

struct PopoverView: View {
    @ObservedObject var store: QuotaStore
    @ObservedObject var uiState: PopoverUIState
    @ObservedObject private var motion: DrawerMotionController
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var maxContentHeight: CGFloat = 720
    var onHeightChange: ((CGFloat) -> Void)? = nil
    var onRequestHide: ((PopoverDismissReason) -> Void)? = nil
    var onTargetRectsChange: (([String: CGRect]) -> Void)? = nil

    @State private var checkProgress: CGFloat = 1
    @State private var cardsNaturalHeight: CGFloat = 520
    @State private var updateNoteHeight: CGFloat = 16
    @State private var pillFrame: CGRect = CGRect(x: 96, y: 13, width: 120, height: 24)
    @State private var paceTickRects: [String: CGRect] = [:]
    @State private var paceBubbleSize: CGSize = CGSize(width: 158, height: 42)
    @State private var isHoveringTrendUnit = false
    @State private var isHoveringPeriod = false
    @Namespace private var chartNS

    init(
        store: QuotaStore,
        uiState: PopoverUIState? = nil,
        maxContentHeight: CGFloat = 720,
        onHeightChange: ((CGFloat) -> Void)? = nil,
        onRequestHide: ((PopoverDismissReason) -> Void)? = nil,
        onTargetRectsChange: (([String: CGRect]) -> Void)? = nil
    ) {
        let resolvedUI = uiState ?? PopoverUIState()
        self.store = store
        self._uiState = ObservedObject(wrappedValue: resolvedUI)
        self._motion = ObservedObject(wrappedValue: resolvedUI.motion)
        self.maxContentHeight = maxContentHeight
        self.onHeightChange = onHeightChange
        self.onRequestHide = onRequestHide
        self.onTargetRectsChange = onTargetRectsChange
    }

    private var p: YosemitePalette { YosemitePalette.forScheme(colorScheme) }
    private var lang: ResolvedLang { store.resolvedLang }

    private var chromeHeight: CGFloat {
        // top(12) + header(26) + gap(10) + bottom(12) + optional note(gap 10 + measured height)
        let noteReserve: CGFloat = store.updateNote != nil ? (updateNoteHeight + 10) : 0
        return 60 + noteReserve
    }

    private var availableCardsHeight: CGFloat {
        max(180, maxContentHeight - chromeHeight)
    }

    private var isScrollable: Bool {
        cardsNaturalHeight > availableCardsHeight + 1
    }

    private func reportPanelHeight() {
        let noteReserve: CGFloat = store.updateNote != nil ? (uiState.latestUpdateNoteHeight + 10) : 0
        let total = 60 + noteReserve + uiState.latestCardsHeight
        onHeightChange?(max(300, min(maxContentHeight, ceil(total))))
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 10) {
                headerBar

                // Single persistent ScrollView constrained strictly by live hostingView space so
                // expanding drawers can NEVER push the header upward during resize.
                ZStack(alignment: .top) {
                    ScrollView(.vertical, showsIndicators: isScrollable) {
                        cardsStack
                            .fixedSize(horizontal: false, vertical: true)
                            .background(
                                GeometryReader { geo in
                                    Color.clear.preference(key: CardsHeightKey.self, value: geo.size.height)
                                }
                            )
                            .onPreferenceChange(CardsHeightKey.self) { h in
                                let rounded = ceil(h)
                                if rounded > 100 {
                                    uiState.latestCardsHeight = rounded
                                    reportPanelHeight()
                                    DispatchQueue.main.async {
                                        let latest = uiState.latestCardsHeight
                                        if latest > 100 && abs(cardsNaturalHeight - latest) >= 0.5 {
                                            cardsNaturalHeight = latest
                                        }
                                    }
                                }
                            }
                    }
                    .scrollDisabled(!isScrollable)
                }
                .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
                .clipped()
                .e2eTarget("cards.viewport")

                if let note = store.updateNote {
                    Text(note)
                        .font(.system(size: 10.5))
                        .foregroundStyle(p.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 1)
                        .padding(.bottom, 1)
                        .background(
                            GeometryReader { geo in
                                Color.clear.preference(key: UpdateNoteHeightKey.self, value: geo.size.height)
                            }
                        )
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 12)
            .frame(width: 404)
            .frame(maxHeight: .infinity, alignment: .top)
            .zIndex(0)

            // Floating pace tick callout bubble (non-interactive so clicks pass straight through)
            if !uiState.isPinMenuOpen && !uiState.isSettingsOpen, let paceCallout = activePaceCallout {
                paceCalloutOverlay(paceCallout)
                    .allowsHitTesting(false)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
                    .zIndex(35)
            }

            // Full-panel transparent click interceptor above base content, strictly below dropdown.
            if uiState.isPinMenuOpen && !uiState.isSettingsOpen {
                Color.black.opacity(0.001)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(reduceMotion ? .easeOut(duration: 0.01) : .easeOut(duration: 0.11)) {
                            uiState.isPinMenuOpen = false
                        }
                    }
                    .e2eTarget("dropdown.backdrop")
                    .zIndex(40)

                pinMenuDropdown
                    .padding(.leading, max(12, min(404 - 244 - 12, pillFrame.minX)))
                    .padding(.top, max(38, pillFrame.maxY + 5))
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .asymmetric(
                                insertion: .scale(scale: 0.98, anchor: .topLeading).combined(with: .opacity),
                                removal: .opacity
                            )
                    )
                    .zIndex(80)
            }
        }
        .coordinateSpace(name: "popoverRoot")
        .onPreferenceChange(PillFramePreferenceKey.self) { rect in
            if rect.width > 10 {
                pillFrame = rect
            }
        }
        .onPreferenceChange(E2ETargetRectsKey.self) { rects in
            onTargetRectsChange?(rects)
        }
        .onPreferenceChange(PaceTickRectsKey.self) { rects in
            paceTickRects = rects
        }
        .onPreferenceChange(UpdateNoteHeightKey.self) { h in
            let rounded = ceil(h)
            if rounded > 8 {
                uiState.latestUpdateNoteHeight = rounded
                reportPanelHeight()
                DispatchQueue.main.async {
                    let latest = uiState.latestUpdateNoteHeight
                    if latest > 8 && abs(updateNoteHeight - latest) >= 0.5 {
                        updateNoteHeight = latest
                    }
                }
            }
        }
        .frame(width: 404)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(p.paper)
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(p.outerBorder, lineWidth: 0.75)
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [p.outerRimTop, .clear],
                            startPoint: .top,
                            endPoint: .center
                        ),
                        lineWidth: 0.75
                    )
                    .padding(0.75)
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onAppear {
            reportPanelHeight()
        }
        .onChange(of: store.updateNote) { _, _ in
            reportPanelHeight()
        }
        .onChange(of: store.refreshState) { _, next in
            if next == .done {
                if reduceMotion {
                    checkProgress = 1
                } else {
                    checkProgress = 0
                    withAnimation(.easeOut(duration: 0.20).delay(0.03)) {
                        checkProgress = 1
                    }
                }
            } else {
                checkProgress = 1
            }
        }
    }

    private var cardsStack: some View {
        let hasEnabledAgents = store.orderedAgentCatalog.contains { !$0.isHidden }
        return VStack(spacing: 10) {
            if uiState.isSettingsOpen {
                SettingsView(store: store, uiState: uiState, p: p)
            } else {
                quotaCard
                if store.settings.showLocalStats && hasEnabledAgents {
                    usageCard
                }
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 7) {
            // Permanently mounted brand mark outside branch swap so Settings transitions never nudge it.
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(p.ink)
                    .frame(width: 22, height: 22)
                BrandBarsShape()
                    .fill(colorScheme == .dark ? Color(red: 0.09, green: 0.09, blue: 0.10) : Color.white)
                    .frame(width: 14, height: 14)
            }
            .frame(width: 22, height: 22)
            .transaction { $0.animation = nil }
            .e2eTarget("header.brand")

            if uiState.isSettingsOpen {
                Text(L10n.tr(lang, zh: "偏好设置", en: "Preferences"))
                    .font(.system(size: 13.5, weight: .semibold))
                    .tracking(-0.25)
                    .foregroundStyle(p.ink)

                Spacer(minLength: 4)

                if store.settings.isCustomizedBeyondDisplayMode {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            store.resetPreferences()
                        }
                    } label: {
                        Text(L10n.tr(lang, zh: "恢复默认", en: "Reset"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(p.muted)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(p.card)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(p.line, lineWidth: 0.75)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleStyle(scale: 0.96, reduceMotion: reduceMotion))
                    .e2eTarget("settings.reset")
                }

                Button {
                    uiState.closeSettings()
                } label: {
                    Text(L10n.tr(lang, zh: "完成", en: "Done"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(colorScheme == .dark ? Color(red: 0.09, green: 0.09, blue: 0.10) : Color.white)
                        .padding(.horizontal, 11)
                        .frame(height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(p.ink)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle(scale: 0.96, reduceMotion: reduceMotion))
                .e2eTarget("settings.done")
            } else {
                Text("AI Usage")
                    .font(.system(size: 13.5, weight: .semibold))
                    .tracking(-0.25)
                    .foregroundStyle(p.ink)

                // Display mode switcher pill; its dropdown is rendered as a top-level ZStack sibling so hit-testing is never clipped or covered.
                Button {
                    withAnimation(
                        reduceMotion
                            ? .easeOut(duration: 0.01)
                            : .easeOut(duration: uiState.isPinMenuOpen ? 0.11 : 0.16)
                    ) {
                        uiState.togglePinMenu()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(pinPillLabel)
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .rotationEffect(.degrees(uiState.isPinMenuOpen ? 180 : 0))
                            .opacity(0.68)
                    }
                    .foregroundStyle(uiState.isPinMenuOpen ? p.ink : p.muted)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(uiState.isPinMenuOpen ? p.cardHover : p.card)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(uiState.isPinMenuOpen ? p.lineStrong : p.line, lineWidth: 0.75)
                    )
                }
                .buttonStyle(.plain)
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: PillFramePreferenceKey.self,
                            value: geo.frame(in: .named("popoverRoot"))
                        )
                    }
                )
                .e2eTarget("header.mode_pill")

                Spacer(minLength: 4)

                Text(store.payload.updatedHhmm)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(p.subtle)

                refreshMorphButton
                settingsButton
            }
        }
        .frame(height: 26, alignment: .center)
        .padding(.horizontal, 2)
    }

    private var settingsButton: some View {
        Button {
            uiState.openSettings()
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(p.card)
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(p.line, lineWidth: 0.75)
                Image(systemName: "gearshape")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(p.ink)
            }
            .frame(width: 26, height: 26)
        }
        .buttonStyle(PressScaleStyle(scale: 0.96, reduceMotion: reduceMotion))
        .e2eTarget("header.settings")
        .help(L10n.tr(lang, zh: "偏好设置", en: "Preferences"))
    }

    private var pinPillLabel: String {
        let mode = store.payload.displayMode
        let viewMode = store.settings.quotaViewMode
        if mode == "icon_only" { return L10n.tr(lang, zh: "顶栏 · 仅图标", en: "Bar · Icon Only") }
        if mode == "auto" { return L10n.tr(lang, zh: "顶栏 · 自动", en: "Bar · Auto") }
        if mode.hasPrefix("pin:") {
            let id = String(mode.dropFirst(4))
            if let q = store.payload.quotas.first(where: { $0.id == id }) {
                if q.status == "ok",
                   let w = q.windows.first(where: { $0.key == "5h" }) ?? q.windows.first {
                    let wShort = L10n.windowShortLabel(key: w.key, fallback: w.label, lang: lang)
                    let pctText = Formatters.quotaPercentInt(w.usedPercent, mode: viewMode)
                    if viewMode == .remaining {
                        return lang == .en ? "Bar · \(q.shortTag) \(pctText) left" : "顶栏 · \(q.shortTag) 剩 \(pctText)"
                    }
                    return lang == .en ? "Bar · \(q.shortTag) \(wShort) \(pctText)" : "顶栏 · \(q.shortTag) \(wShort) \(pctText)"
                }
                return lang == .en ? "Bar · \(q.shortTag)" : "顶栏 · \(q.shortTag)"
            }
        }
        return L10n.tr(lang, zh: "顶栏 · 自动", en: "Bar · Auto")
    }

    private var refreshMorphButton: some View {
        Button {
            store.refreshAll(manual: true)
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(store.refreshState == .done ? p.okSoft : p.card)
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(p.line, lineWidth: 0.75)

                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(p.ink)
                    .opacity(store.refreshState == .idle ? 1 : 0)
                    .scaleEffect(store.refreshState == .idle ? 1 : 0.85)

                LoadingSpinnerArc(color: p.ink, isLoading: store.refreshState == .loading)
                    .frame(width: 26, height: 26)
                    .opacity(store.refreshState == .loading ? 1 : 0)
                    .scaleEffect(store.refreshState == .loading ? 1 : 0.85)

                CheckmarkShape()
                    .trim(from: 0, to: store.refreshState == .done ? max(checkProgress, 0.001) : 0)
                    .stroke(p.ok, style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
                    .frame(width: 12, height: 12)
                    .opacity(store.refreshState == .done ? 1 : 0)
            }
            .frame(width: 26, height: 26)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: store.refreshState)
        }
        .buttonStyle(PressScaleStyle(scale: 0.96, reduceMotion: reduceMotion))
        .disabled(store.refreshState == .loading)
        .e2eTarget("header.refresh")
        .help(L10n.tr(lang, zh: "立即刷新", en: "Refresh Now"))
    }

    private var pinMenuDropdown: some View {
        let items = store.orderedCatalogQuotas.filter { !$0.isHidden }
        let viewMode = store.settings.quotaViewMode

        return VStack(alignment: .leading, spacing: 1) {
            Text(L10n.tr(lang, zh: "菜单栏显示", en: "Menu Bar Display"))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(p.subtle)
                .padding(.horizontal, 8)
                .padding(.top, 4)
                .padding(.bottom, 2)

            pinOptionRow(title: L10n.tr(lang, zh: "自动 · 最紧迫", en: "Auto · Most Urgent"), trailing: nil, mode: "auto")
            pinOptionRow(title: L10n.tr(lang, zh: "仅图标", en: "Icon Only"), trailing: nil, mode: "icon_only")

            if !items.isEmpty {
                Rectangle()
                    .fill(p.line)
                    .frame(height: 0.75)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)

                Text(L10n.tr(lang, zh: "常驻指定 Agent", en: "Pin Provider"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(p.subtle)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 2)

                ForEach(items, id: \.id) { item in
                    let q = store.payload.quotas.first(where: { $0.id == item.id })
                    let trailing: String? = {
                        guard let q = q else { return nil }
                        if q.status == "ok",
                           let w = q.windows.first(where: { $0.key == "5h" }) ?? q.windows.first {
                            let wShort = L10n.windowShortLabel(key: w.key, fallback: w.label, lang: lang)
                            let pctText = Formatters.quotaPercentInt(w.usedPercent, mode: viewMode)
                            if viewMode == .remaining {
                                return lang == .en ? "\(wShort) \(pctText) left" : "\(wShort) 剩 \(pctText)"
                            }
                            return "\(wShort) \(pctText)"
                        }
                        if q.status == "auth_required" { return L10n.tr(lang, zh: "未登录", en: "Signed out") }
                        return "—"
                    }()
                    pinOptionRow(title: item.label, trailing: trailing, mode: "pin:\(item.id)")
                }
            }
        }
        .padding(5)
        .frame(width: 244)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(p.popoverBg)
                .shadow(color: p.popoverShadow, radius: 13, x: 0, y: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(p.lineStrong, lineWidth: 0.75)
        )
    }

    private func pinOptionRow(title: String, trailing: String?, mode: String) -> some View {
        let selected = store.payload.displayMode == mode
        let targetId: String = {
            if mode == "auto" { return "dropdown.auto" }
            if mode == "icon_only" { return "dropdown.icon_only" }
            if mode.hasPrefix("pin:") { return "dropdown.pin.\(mode.dropFirst(4))" }
            return "dropdown.\(mode)"
        }()
        return Button {
            withAnimation(reduceMotion ? .easeOut(duration: 0.01) : .easeOut(duration: 0.11)) {
                uiState.selectDisplayMode(mode, store: store)
            }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 11.5, weight: selected ? .medium : .regular))
                    .foregroundStyle(p.ink)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let trailing = trailing {
                    Text(trailing)
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(p.subtle)
                }
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(p.lavender)
                    .opacity(selected ? 1 : 0)
                    .frame(width: 12)
            }
            .padding(.horizontal, 8)
            .frame(height: 27)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? p.surface : Color.clear)
            )
        }
        .buttonStyle(HoverRowButtonStyle(hoverColor: p.glide, cornerRadius: 8))
        .e2eTarget(targetId)
    }

    // MARK: - Card 1: Subscription Quotas

    private var quotaCard: some View {
        let items = store.visibleQuotas
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L10n.tr(lang, zh: "订阅额度", en: "Subscriptions"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(p.ink)
                Spacer()
                Text(
                    store.settings.quotaViewMode == .used
                        ? L10n.tr(lang, zh: "竖线表示已过时间", en: "Ticks show elapsed time")
                        : L10n.tr(lang, zh: "剩余视图 · 竖线为剩余时间", en: "Remaining · Tick marks time left")
                )
                .font(.system(size: 10))
                .foregroundStyle(p.subtle)
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            .padding(.bottom, 5)

            if items.isEmpty {
                VStack(spacing: 6) {
                    ForEach(0..<3, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(p.surface)
                            .frame(height: 28)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            } else {
                VStack(spacing: 1) {
                    ForEach(items) { q in
                        quotaRow(q)
                    }
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 6)
            }
        }
        .background(cardBackground)
    }

    private func normalizedPlanText(name: String, plan: String?) -> String? {
        guard let raw = plan?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if name.lowercased().hasSuffix(" \(raw.lowercased())") || name.lowercased() == raw.lowercased() {
            return nil
        }
        return raw
    }

    private func quotaRow(_ q: QuotaEntry) -> some View {
        let isPinned = store.payload.displayMode == "pin:\(q.id)"
        let isHovered = uiState.hoveredQuotaId == q.id
        let displayPlan = normalizedPlanText(name: q.name, plan: q.plan)

        return VStack(spacing: 0) {
            HStack(alignment: q.windows.count > 2 ? .top : .center, spacing: 2) {
                // Dedicated sibling pin button with generous 22x24pt hit target
                Button {
                    uiState.toggleRowPin(q.id, store: store)
                } label: {
                    ZStack {
                        if isPinned {
                            PinIconShape()
                                .fill(p.lavender)
                            PinStemShape()
                                .stroke(p.lavender, style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
                        } else {
                            PinIconShape()
                                .stroke(p.subtle, style: StrokeStyle(lineWidth: 1.15, lineJoin: .round))
                            PinStemShape()
                                .stroke(p.subtle, style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
                        }
                    }
                    .frame(width: 11, height: 11)
                    .frame(width: 22, height: 24)
                    .opacity(isPinned ? 1.0 : (isHovered ? 0.90 : 0.62))
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle(scale: 0.90, reduceMotion: reduceMotion))
                .e2eTarget("quota.pin.\(q.id)")
                .help(isPinned
                    ? L10n.tr(lang, zh: "取消常驻菜单栏", en: "Unpin from Menu Bar")
                    : L10n.tr(lang, zh: "常驻到菜单栏", en: "Pin to Menu Bar"))

                // Separate sibling expand area (name + bars)
                Button {
                    uiState.toggleQuotaExpand(q.id)
                } label: {
                    HStack(alignment: q.windows.count > 2 ? .top : .center, spacing: 6) {
                        VStack(alignment: .leading, spacing: 0.5) {
                            Text(L10n.providerName(id: q.id, fallback: q.name, lang: lang))
                                .font(.system(size: 11.5, weight: .medium))
                                .tracking(-0.15)
                                .foregroundStyle(p.ink)
                                .lineLimit(1)
                            if let plan = displayPlan {
                                Text(plan)
                                    .font(.system(size: 10))
                                    .foregroundStyle(p.subtle)
                                    .lineLimit(1)
                            }
                        }
                        .frame(width: 118, alignment: .leading)
                        .padding(.top, q.windows.count > 2 ? 1 : 0)

                        if q.status == "ok" && !q.windows.isEmpty {
                            if q.windows.count <= 2 {
                                HStack(spacing: 8) {
                                    ForEach(q.windows) { w in
                                        windowGauge(w, quotaId: q.id)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                VStack(spacing: 5) {
                                    HStack(spacing: 8) {
                                        ForEach(Array(q.windows.prefix(2))) { w in
                                            windowGauge(w, quotaId: q.id)
                                        }
                                    }
                                    HStack(spacing: 8) {
                                        ForEach(Array(q.windows.dropFirst(2))) { w in
                                            windowGauge(w, quotaId: q.id)
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 1)
                            }
                        } else {
                            Spacer(minLength: 0)
                            Text(L10n.quotaMessage(q.message, status: q.status, lang: lang))
                                .font(.system(size: 10.5))
                                .foregroundStyle(q.status == "auth_required" ? p.muted : p.subtle)
                                .lineLimit(1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .e2eTarget("quota.expand.\(q.id)")

                // Separate sibling relogin button (never nested inside row expand tap)
                if q.status == "auth_required" && q.reloginSupported {
                    Button {
                        onRequestHide?(.relogin)
                        store.triggerRelogin(id: q.id)
                    } label: {
                        Text(L10n.tr(lang, zh: "重登", en: "Sign In"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(p.danger)
                            .padding(.horizontal, 7)
                            .frame(height: 20)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(p.dangerSoft)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(p.dangerBorder, lineWidth: 0.75)
                            )
                    }
                    .buttonStyle(PressScaleStyle(scale: 0.96, reduceMotion: reduceMotion))
                    .e2eTarget("quota.relogin.\(q.id)")
                    .padding(.leading, 6)
                }
            }
            .padding(.leading, 3)
            .padding(.trailing, 7)
            .padding(.vertical, 5)

            ExpandableDrawer(progress: motion.progress(for: "quota:\(q.id)"), targetId: "quota.drawer.\(q.id)") {
                TimelineView(.periodic(from: Date(), by: 60.0)) { tl in
                    VStack(alignment: .leading, spacing: 3) {
                        if q.status == "ok" && !q.windows.isEmpty {
                            ForEach(q.windows) { w in
                                HStack(spacing: 6) {
                                    Text(L10n.windowShortLabel(key: w.key, fallback: w.label, lang: lang))
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(p.ink)
                                        .frame(width: lang == .en ? 22 : 18, alignment: .leading)
                                    Text(
                                        store.settings.quotaViewMode == .used
                                            ? (lang == .en ? String(format: "Used %.1f%%", w.usedPercent) : String(format: "已用 %.1f%%", w.usedPercent))
                                            : (lang == .en ? String(format: "%.1f%% left", max(0, 100.0 - w.usedPercent)) : String(format: "剩余 %.1f%%", max(0, 100.0 - w.usedPercent)))
                                    )
                                        .font(.system(size: 10.5))
                                        .monospacedDigit()
                                        .foregroundStyle(p.muted)
                                    if let detail = w.detail, !detail.isEmpty {
                                        Text(store.settings.quotaViewMode == .remaining
                                            ? L10n.tr(lang, zh: "· 已用 \(detail)", en: "· Used \(detail)")
                                            : "· \(detail)")
                                            .font(.system(size: 10))
                                            .monospacedDigit()
                                            .foregroundStyle(p.subtle)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 4)
                                    Text(Formatters.countdown(iso: w.resetAt, now: tl.date, lang: lang))
                                        .font(.system(size: 10))
                                        .monospacedDigit()
                                        .foregroundStyle(p.muted)
                                }
                            }
                        } else {
                            Text(L10n.quotaMessage(q.message, status: q.status, lang: lang))
                                .font(.system(size: 10.5))
                                .foregroundStyle(p.muted)
                        }
                    }
                    .padding(.leading, 27)
                    .padding(.trailing, 8)
                    .padding(.bottom, 7)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isHovered ? p.glide : Color.clear)
        )
        .onHover { hovering in
            uiState.hoverQuota(hovering ? q.id : (uiState.hoveredQuotaId == q.id ? nil : uiState.hoveredQuotaId))
        }
    }

    private var activePaceCallout: (eval: PaceEvaluation, anchor: CGRect)? {
        guard let paceId = uiState.hoveredPaceId,
              let anchor = paceTickRects[paceId] else {
            return nil
        }
        let parts = paceId.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2,
              let q = store.payload.quotas.first(where: { $0.id == parts[0] }),
              let w = q.windows.first(where: { $0.key == parts[1] }),
              let eval = PaceEvaluation.evaluate(window: w, mode: store.settings.quotaViewMode, lang: lang) else {
            return nil
        }
        return (eval, anchor)
    }

    private func paceStatusColor(_ tone: PaceEvaluation.Tone) -> Color {
        switch tone {
        case .aheadCritical: return p.danger
        case .ahead: return p.amber
        case .under: return p.ok
        case .balanced: return p.lavender
        }
    }

    private func paceCalloutOverlay(_ callout: (eval: PaceEvaluation, anchor: CGRect)) -> some View {
        let bubbleW = max(120, paceBubbleSize.width)
        let bubbleH = max(36, paceBubbleSize.height)
        let minBubbleX: CGFloat = 12
        let maxBubbleX: CGFloat = 404 - bubbleW - 12
        let desiredBubbleX = callout.anchor.midX - bubbleW / 2
        let bubbleX = max(minBubbleX, min(maxBubbleX, desiredBubbleX))
        let flipBelow = (callout.anchor.minY - bubbleH - 6) < 8
        let bubbleY = flipBelow ? (callout.anchor.maxY + 6) : (callout.anchor.minY - bubbleH - 6)
        let pointerX = max(bubbleX + 10, min(bubbleX + bubbleW - 10, callout.anchor.midX))
        let pointerLocalX = pointerX - bubbleX

        let bubbleCard = VStack(alignment: .leading, spacing: 2) {
            Text(callout.eval.statusText)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(paceStatusColor(callout.eval.tone))
                .lineLimit(1)
            Text(callout.eval.benchmarkText)
                .font(.system(size: 10))
                .monospacedDigit()
                .foregroundStyle(p.muted)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .fixedSize()
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(p.popoverBg)
                .shadow(color: p.popoverShadow.opacity(0.85), radius: 8, x: 0, y: 3)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(p.lineStrong, lineWidth: 0.75)
        )
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: PaceBubbleSizeKey.self, value: geo.size)
            }
        )

        return VStack(alignment: .leading, spacing: 0) {
            if flipBelow {
                PacePointerTriangleShape()
                    .fill(p.popoverBg)
                    .rotationEffect(.degrees(180))
                    .frame(width: 7, height: 4)
                    .overlay(
                        PacePointerBorderShape()
                            .stroke(p.lineStrong, lineWidth: 0.75)
                            .rotationEffect(.degrees(180))
                    )
                    .offset(x: pointerLocalX - 3.5, y: 0.5)
                bubbleCard
            } else {
                bubbleCard
                PacePointerTriangleShape()
                    .fill(p.popoverBg)
                    .frame(width: 7, height: 4)
                    .overlay(
                        PacePointerBorderShape()
                            .stroke(p.lineStrong, lineWidth: 0.75)
                    )
                    .offset(x: pointerLocalX - 3.5, y: -0.5)
            }
        }
        .onPreferenceChange(PaceBubbleSizeKey.self) { sz in
            if sz.width > 20 && sz.height > 20 {
                paceBubbleSize = sz
            }
        }
        .offset(x: bubbleX, y: bubbleY)
    }

    private func windowGauge(_ w: QuotaWindow, quotaId: String) -> some View {
        let viewMode = store.settings.quotaViewMode
        let clampedUsed = max(0.0, min(100.0, w.usedPercent))
        let displayVal = viewMode == .used ? clampedUsed : (100.0 - clampedUsed)
        let frac = CGFloat(displayVal / 100.0)
        let paceId = "\(quotaId):\(w.key)"
        let isPaceHovered = uiState.hoveredPaceId == paceId
        return HStack(spacing: 4) {
            Text(L10n.windowShortLabel(key: w.key, fallback: w.label, lang: lang))
                .font(.system(size: 10))
                .foregroundStyle(p.subtle)
                .lineLimit(1)
                .frame(width: lang == .en ? 17 : 14, alignment: .leading)

            GeometryReader { geo in
                let width = geo.size.width
                let trackFrame = geo.frame(in: .named("popoverRoot"))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(p.track)
                        .frame(height: 6)

                    Capsule()
                        .fill(p.quotaBarColor(w.usedPercent))
                        .frame(width: frac > 0 ? max(1, width * frac) : 0, height: 6)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: frac)

                    if let pace = w.pacePercent {
                        let clampedPace = max(0.0, min(100.0, pace))
                        let paceDisplay = viewMode == .used ? clampedPace : (100.0 - clampedPace)
                        let pf = CGFloat(paceDisplay / 100.0)
                        let rawX = width * pf
                        let clampedX = max(1, min(width - 1, rawX))
                        let hitW = min(24, max(8, width))
                        let hitX = max(0, min(max(0, width - hitW), clampedX - hitW / 2))
                        let tickRect = CGRect(
                            x: trackFrame.minX + clampedX - 1,
                            y: trackFrame.midY - 6,
                            width: 2,
                            height: 12
                        )
                        let hoverRect = CGRect(
                            x: trackFrame.minX + hitX,
                            y: trackFrame.midY - 7.5,
                            width: hitW,
                            height: 15
                        )

                        // Subtle card-colored halo keeps tick legible even across lavender fill
                        ZStack {
                            RoundedRectangle(cornerRadius: 1, style: .continuous)
                                .fill(p.card)
                                .frame(width: isPaceHovered ? 3.2 : 2.5, height: isPaceHovered ? 12 : 10)
                            RoundedRectangle(cornerRadius: 0.6, style: .continuous)
                                .fill(isPaceHovered ? p.lavender : p.paceTick)
                                .frame(width: isPaceHovered ? 1.6 : 1.0, height: isPaceHovered ? 12 : 10)
                        }
                        .offset(x: clampedX - (isPaceHovered ? 1.6 : 1.25))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isPaceHovered)

                        // Generous non-overlapping passive hover target centered on the vertical pace tick
                        Color.black.opacity(0.001)
                            .frame(width: hitW, height: 15)
                            .offset(x: hitX)
                            .onHover { hovering in
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                                    if hovering {
                                        uiState.hoverPace(paceId)
                                    } else if uiState.hoveredPaceId == paceId {
                                        uiState.hoverPace(nil)
                                    }
                                }
                            }
                            .preference(key: PaceTickRectsKey.self, value: [paceId: tickRect])
                            .preference(key: E2ETargetRectsKey.self, value: ["quota.pace.\(quotaId).\(w.key)": hoverRect])
                    }
                }
                .frame(height: 15)
                .frame(maxHeight: .infinity)
            }
            .frame(height: 15)

            Text(Formatters.quotaPercentInt(w.usedPercent, mode: viewMode))
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(p.quotaTextColor(w.usedPercent))
                .frame(width: 33, alignment: .trailing)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Card 2: Local Agent Stats + 7-Day Trend

    private var usageCard: some View {
        let stats = store.projectedStats
        let period = store.settings.trendPeriod
        let enabledCount = store.orderedAgentCatalog.filter { !$0.isHidden }.count
        let todayActiveRows = stats.todayAgents.filter { $0.totalTokens > 0 }

        let todayDateKey = stats.days.last?.dateKey
        let currentYear: Int = {
            if let dk = todayDateKey, dk.count >= 4, let y = Int(dk.prefix(4)) {
                return y
            }
            return Calendar.current.component(.year, from: Date())
        }()

        let activeSeries: [DailyUsageBar] = {
            switch period {
            case .day: return stats.days
            case .hour: return stats.hours
            case .month: return stats.months
            }
        }()

        let selectedBucket: DailyUsageBar? = uiState.selectedDayKey.flatMap { key in
            if period == .day && key == todayDateKey {
                return nil
            }
            return activeSeries.first(where: { $0.dateKey == key })
        }
        let isHistorical = selectedBucket != nil

        let selectedBucketHeaderLabel: String = {
            guard let b = selectedBucket else { return "" }
            switch period {
            case .day:
                return b.label
            case .hour:
                return Formatters.hourHeaderLabel(dateKey: b.dateKey, todayDateKey: todayDateKey, lang: lang)
            case .month:
                return Formatters.monthHeaderLabel(monthKey: b.dateKey, currentYear: currentYear, lang: lang)
            }
        }()

        let histPairs: [(row: AgentUsageRow, hasDetail: Bool)] = selectedBucket.map { day in
            day.agents.filter { $0.totalTokens > 0 }.map { seg in
                let r = AgentUsageRow(
                    id: seg.id,
                    name: seg.name,
                    totalTokens: seg.totalTokens,
                    inputTokens: seg.inputTokens ?? 0,
                    cacheTokens: seg.cacheTokens ?? 0,
                    outputTokens: seg.outputTokens ?? 0,
                    cacheHitPercent: seg.cacheHitPercent ?? 0,
                    sessions: seg.sessions ?? 0,
                    paceMultiplier: nil,
                    models: seg.models ?? []
                )
                return (r, seg.hasDetailedMetrics)
            }
        } ?? []

        let histShares: [Int] = selectedBucket.map { day in
            let tot = Double(max(1, day.totalTokens))
            return Formatters.roundedPercentages(histPairs.map { Double($0.row.totalTokens) / tot * 100.0 })
        } ?? []

        let activeCount = isHistorical ? histPairs.count : todayActiveRows.count
        let inactiveCount = max(0, enabledCount - activeCount)

        // Reserve exact collapsed height across Today + ALL 3 periods (24h, 7d, 6m)
        // so switching days or switching Day/Hour/Month produces 0.0pt chart shift.
        let allPeriodBuckets = stats.days + stats.hours + stats.months
        let maxHistRows: Int = allPeriodBuckets.reduce(0) { acc, day in
            Swift.max(acc, day.agents.filter { $0.totalTokens > 0 }.count)
        }
        let maxActiveRows = Swift.max(todayActiveRows.count, maxHistRows)
        let isCompact = maxActiveRows >= 5
        let rowUnitHeight: CGFloat = isCompact ? 22.0 : 25.0
        let rowSpacing: CGFloat = isCompact ? 0.5 : 1.0
        let columnHeaderHeight: CGFloat = 15.0
        let inactiveLineHeight: CGFloat = 18.0
        let bottomPad: CGFloat = isCompact ? 4.0 : 6.0

        func collapsedTableHeight(forActive count: Int) -> CGFloat {
            if count == 0 {
                return 34.0
            }
            let rowsH = CGFloat(count) * rowUnitHeight + CGFloat(max(0, count - 1)) * rowSpacing
            let quietH: CGFloat = enabledCount > count ? inactiveLineHeight : 0.0
            return columnHeaderHeight + rowsH + quietH + bottomPad
        }

        let stableTableMinHeight: CGFloat = {
            var best = collapsedTableHeight(forActive: todayActiveRows.count)
            for day in allPeriodBuckets {
                let c = day.agents.filter { $0.totalTokens > 0 }.count
                best = Swift.max(best, collapsedTableHeight(forActive: c))
            }
            return Swift.max(34.0, best)
        }()

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                if selectedBucket != nil {
                    HStack(spacing: 2) {
                        Text(selectedBucketHeaderLabel)
                            .foregroundStyle(p.lavender)
                            .monospacedDigit()
                        Text(L10n.tr(lang, zh: "用量", en: "Usage"))
                            .foregroundStyle(p.ink)
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)

                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.13)) {
                            uiState.clearSelectedDay()
                        }
                    } label: {
                        HStack(spacing: 2.5) {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 8, weight: .semibold))
                            Text(L10n.tr(lang, zh: "今日", en: "Today"))
                                .font(.system(size: 9.5, weight: .medium))
                        }
                        .foregroundStyle(p.muted)
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(p.surface)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(p.line, lineWidth: 0.6)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleStyle(scale: 0.95, reduceMotion: reduceMotion))
                    .e2eTarget("usage.back_today")
                    .help(L10n.tr(lang, zh: "返回今日用量", en: "Back to Today"))
                } else {
                    Text(L10n.tr(lang, zh: "今日用量", en: "Today's Usage"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(p.ink)
                }

                Spacer(minLength: 4)

                let summaryText = usageHeaderSummary(stats: stats, selectedDay: selectedBucket)
                if !summaryText.isEmpty {
                    Text(summaryText)
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(p.subtle)
                        .lineLimit(1)
                }
            }
            .frame(height: 20)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 4)

            VStack(alignment: .leading, spacing: 0) {
                if activeCount == 0 {
                    let emptyLabel: String = {
                        guard isHistorical else {
                            return L10n.tr(lang, zh: "今日暂无本地用量", en: "No local usage today")
                        }
                        switch period {
                        case .hour:
                            return L10n.tr(lang, zh: "该小时暂无本地用量", en: "No local usage this hour")
                        case .month:
                            return L10n.tr(lang, zh: "该月暂无本地用量", en: "No local usage this month")
                        case .day:
                            return L10n.tr(lang, zh: "当日暂无本地用量", en: "No local usage this day")
                        }
                    }()
                    Text(emptyLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(p.subtle)
                        .frame(maxWidth: .infinity, minHeight: stableTableMinHeight, alignment: .center)
                        .e2eTarget("usage.empty_state")
                } else {
                    HStack(spacing: 4) {
                        Text("Agent").frame(width: 114, alignment: .leading)
                        Text(L10n.tr(lang, zh: "总量", en: "Total")).frame(width: 42, alignment: .trailing)
                        Text(L10n.tr(lang, zh: "会话", en: "Sess.")).frame(width: 34, alignment: .trailing)
                        Text(isHistorical
                            ? L10n.tr(lang, zh: "占比", en: "Share")
                            : L10n.tr(lang, zh: "速率", en: "Pace")
                        ).frame(width: 32, alignment: .trailing)
                        Text(L10n.tr(lang, zh: "缓存", en: "Cache")).frame(width: 32, alignment: .trailing)
                        Text("In / Out").frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .font(.system(size: 9.5))
                    .foregroundStyle(p.subtle)
                    .frame(height: columnHeaderHeight, alignment: .top)
                    .padding(.horizontal, 12)

                    VStack(alignment: .leading, spacing: rowSpacing) {
                        if isHistorical {
                            ForEach(Array(histPairs.enumerated()), id: \.element.row.id) { idx, item in
                                let pct = idx < histShares.count ? "\(histShares[idx])%" : "—"
                                agentRow(
                                    item.row,
                                    compact: isCompact,
                                    rowHeight: rowUnitHeight,
                                    shareText: pct,
                                    hasDetail: item.hasDetail
                                )
                            }
                        } else {
                            ForEach(todayActiveRows) { a in
                                agentRow(
                                    a,
                                    compact: isCompact,
                                    rowHeight: rowUnitHeight
                                )
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)

                    if inactiveCount > 0 {
                        let inactiveText = isHistorical
                            ? L10n.tr(
                                lang,
                                zh: "当日另有 \(inactiveCount) 个 Agent 未使用",
                                en: "\(inactiveCount) \(inactiveCount == 1 ? "agent" : "agents") inactive"
                            )
                            : L10n.tr(
                                lang,
                                zh: "今日另有 \(inactiveCount) 个 Agent 未使用",
                                en: "\(inactiveCount) \(inactiveCount == 1 ? "agent" : "agents") inactive today"
                            )
                        Text(inactiveText)
                            .font(.system(size: 10))
                            .foregroundStyle(p.subtle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .frame(height: inactiveLineHeight, alignment: .center)
                            .padding(.horizontal, 12)
                            .e2eTarget("usage.inactive_summary")
                    }
                }
            }
            .padding(.bottom, activeCount == 0 ? 0 : bottomPad)
            .frame(minHeight: stableTableMinHeight, alignment: .top)
            .fixedSize(horizontal: false, vertical: true)
            .e2eTarget("usage.rows")
            .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: uiState.selectedDayKey)

            Rectangle()
                .fill(p.line)
                .frame(height: 0.75)
                .padding(.horizontal, 12)
                .e2eTarget("usage.divider")

            trendSection(stats: stats, period: period, todayDateKey: todayDateKey, currentYear: currentYear)
                .e2eTarget("trend.section")
        }
        .background(cardBackground)
    }

    private func usageHeaderSummary(stats: LocalStats, selectedDay: DailyUsageBar?) -> String {
        if let day = selectedDay {
            if day.totalTokens > 0 {
                if day.sessions >= 0 {
                    return lang == .en
                        ? "\(day.sessions) sessions · \(Int(day.cacheHitPercent.rounded()))% cache"
                        : "共 \(day.sessions) 会话 · 缓存 \(Int(day.cacheHitPercent.rounded()))%"
                }
                return Formatters.tokens(day.totalTokens)
            }
            return ""
        }
        return stats.todayTotalTokens > 0
            ? (lang == .en
                ? "\(stats.todaySessions) sessions · \(Int(stats.todayCacheHitPercent.rounded()))% cache"
                : "共 \(stats.todaySessions) 会话 · 缓存 \(Int(stats.todayCacheHitPercent.rounded()))%")
            : ""
    }

    private func agentRow(
        _ a: AgentUsageRow,
        compact: Bool = false,
        rowHeight: CGFloat = 25.0,
        shareText: String? = nil,
        hasDetail: Bool = true
    ) -> some View {
        let hasData = a.totalTokens > 0
        let canExpand = hasData && !a.models.isEmpty
        let agentProgress = motion.progress(for: "agent:\(a.id)")
        let isHovered = uiState.hoveredAgentId == a.id
        let fourthText = shareText ?? (a.paceMultiplier.map { String(format: "%.1fx", $0) } ?? "—")
        let paceHigh = shareText == nil && (a.paceMultiplier ?? 0) >= 1.5
        let modelPcts = Formatters.roundedPercentages(a.models.map { $0.sharePercent })

        let rowLabel = HStack(spacing: 4) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(p.agentColor(a.id))
                            .frame(width: 6, height: 6)
                            .opacity(hasData ? 1 : 0.40)
                        Text(L10n.agentName(id: a.id, fallback: a.name, lang: lang))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(hasData ? p.ink : p.subtle)
                            .lineLimit(1)
                        if canExpand {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(p.subtle)
                                .rotationEffect(.degrees(Double(agentProgress) * 180.0))
                        }
                    }
                    .frame(width: 114, alignment: .leading)

                    Text(hasData ? Formatters.tokens(a.totalTokens) : "—")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(hasData ? p.ink : p.subtle.opacity(0.65))
                        .frame(width: 42, alignment: .trailing)

                    Text(verbatim: hasData && hasDetail ? "\(a.sessions)" : "—")
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .foregroundStyle(hasData && hasDetail ? p.muted : p.subtle.opacity(0.65))
                        .frame(width: 34, alignment: .trailing)

                    Text(hasData ? fourthText : "—")
                        .font(.system(size: 11, weight: paceHigh ? .semibold : .regular))
                        .foregroundStyle(paceHigh ? p.amber : (hasData ? p.muted : p.subtle.opacity(0.65)))
                        .frame(width: 32, alignment: .trailing)

                    Text(hasData && hasDetail ? "\(Int(a.cacheHitPercent.rounded()))%" : "—")
                        .font(.system(size: 11))
                        .foregroundStyle(hasData && hasDetail ? p.muted : p.subtle.opacity(0.65))
                        .frame(width: 32, alignment: .trailing)

                    Text(hasData && hasDetail ? Formatters.shortIO(input: a.inputTokens, output: a.outputTokens) : "—")
                        .font(.system(size: 10))
                        .foregroundStyle(hasData && hasDetail ? p.subtle : p.subtle.opacity(0.65))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .lineLimit(1)
                }
                .monospacedDigit()
                .padding(.horizontal, 8)
                .frame(height: rowHeight)
                .contentShape(Rectangle())

        return VStack(spacing: 0) {
            if canExpand {
                Button {
                    uiState.toggleAgentExpand(a.id, hasModels: true)
                } label: {
                    rowLabel
                }
                .buttonStyle(.plain)
                .e2eTarget("agent.expand.\(a.id)")
            } else {
                rowLabel
            }

            ExpandableDrawer(progress: agentProgress, targetId: "usage.models.\(a.id)") {
                VStack(spacing: compact ? 2.5 : 4) {
                    ForEach(Array(a.models.enumerated()), id: \.element.id) { idx, m in
                        let pctDisplay = idx < modelPcts.count ? modelPcts[idx] : Int(m.sharePercent.rounded())
                        HStack(spacing: 6) {
                            Text(m.model)
                                .font(.system(size: 10))
                                .foregroundStyle(p.muted)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            GeometryReader { geo in
                                let f = CGFloat(max(0, min(1.0, m.sharePercent / 100.0)))
                                ZStack(alignment: .leading) {
                                    Capsule().fill(p.track)
                                    Capsule()
                                        .fill(p.agentColor(a.id))
                                        .frame(width: f > 0 ? max(1, geo.size.width * f) : 0)
                                }
                            }
                            .frame(width: 52, height: 4)

                            Text(Formatters.tokens(m.totalTokens))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(p.ink)
                                .frame(width: 42, alignment: .trailing)

                            Text("\(pctDisplay)%")
                                .font(.system(size: 10))
                                .foregroundStyle(p.subtle)
                                .frame(width: 30, alignment: .trailing)
                        }
                        .monospacedDigit()
                    }
                }
                .padding(.leading, 19)
                .padding(.trailing, 8)
                .padding(.bottom, compact ? 4 : 6)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .e2eTarget("usage.row.\(a.id)")
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(canExpand && isHovered ? p.glide : Color.clear)
        )
        .onHover { hovering in
            uiState.hoveredAgentId = hovering ? a.id : (uiState.hoveredAgentId == a.id ? nil : uiState.hoveredAgentId)
        }
    }

    private func trendSection(
        stats: LocalStats,
        period: TrendPeriod,
        todayDateKey: String?,
        currentYear: Int
    ) -> some View {
        let days: [DailyUsageBar] = {
            switch period {
            case .day: return stats.days
            case .hour: return stats.hours
            case .month: return stats.months
            }
        }()
        let maxTok = max(1.0, days.map { Double($0.totalTokens) }.max() ?? 1.0)
        let isHovering = uiState.hoveredDayIdx != nil
        let selectedIdx: Int? = uiState.selectedDayKey.flatMap { key in
            guard let i = days.firstIndex(where: { $0.dateKey == key }) else { return nil }
            if period == .day && i == days.count - 1 { return nil }
            return i
        }
        let activeIdx = uiState.hoveredDayIdx ?? selectedIdx ?? (days.isEmpty ? nil : days.count - 1)
        let activeDay = activeIdx.flatMap { days.indices.contains($0) ? days[$0] : nil }
        let isTodayActive = period == .day && activeIdx != nil && activeIdx == days.count - 1
        let weekTotal: UInt64 = days.reduce(0) { $0 + $1.totalTokens }
        let unit = store.settings.trendTokenUnit

        let earliestDate: String? = stats.firstSeenByAgent.values.min()
        let earliestMonth: String? = earliestDate.flatMap { $0.count >= 7 ? String($0.prefix(7)) : nil }
        let earliestMD: String? = earliestDate.flatMap { $0.count >= 10 ? String($0.suffix(5)) : nil }

        let periodTitle: String = {
            switch period {
            case .day: return L10n.tr(lang, zh: "近 7 日", en: "Last 7 Days")
            case .hour: return L10n.tr(lang, zh: "近 24 小时", en: "Last 24 Hours")
            case .month: return L10n.tr(lang, zh: "近 6 个月", en: "Last 6 Months")
            }
        }()
        let nextPeriodHelp: String = {
            switch period {
            case .day: return L10n.tr(lang, zh: "点击切换至近 24 小时", en: "Click to switch to Last 24 Hours")
            case .hour: return L10n.tr(lang, zh: "点击切换至近 6 个月", en: "Click to switch to Last 6 Months")
            case .month: return L10n.tr(lang, zh: "点击切换至近 7 日", en: "Click to switch to Last 7 Days")
            }
        }()
        let activeReadoutLabel: String = {
            guard let d = activeDay else { return "" }
            switch period {
            case .day:
                return isTodayActive ? L10n.tr(lang, zh: "今日", en: "Today") : d.label
            case .hour:
                return Formatters.hourHeaderLabel(dateKey: d.dateKey, todayDateKey: todayDateKey, lang: lang)
            case .month:
                return Formatters.monthHeaderLabel(monthKey: d.dateKey, currentYear: currentYear, lang: lang)
            }
        }()
        let hoverDur = period == .hour ? 0.08 : 0.11

        return VStack(spacing: 4) {
            HStack(spacing: 4) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                        uiState.onTrendPeriodSwitched()
                        store.cycleTrendPeriod()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(periodTitle)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(p.ink)
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(p.muted)
                            .opacity(isHoveringPeriod ? 1 : 0)
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1.5)
                    .frame(minWidth: 100, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(isHoveringPeriod ? p.glide : Color.clear)
                    )
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHoveringPeriod)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(height: 18, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
                .onHover { isHoveringPeriod = $0 }
                .e2eTarget("trend.period_toggle")
                .help(nextPeriodHelp)

                Spacer(minLength: 2)

                if let d = activeDay {
                    HStack(spacing: 3) {
                        Text(activeReadoutLabel)
                            .foregroundStyle(selectedIdx != nil && !isHovering && activeIdx == selectedIdx ? p.lavender : p.muted)
                            .lineLimit(1)
                        if weekTotal > 0 {
                            let pair = Formatters.tokenPair(day: d.totalTokens, total: weekTotal, unit: unit)
                            Button {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                                    store.toggleTrendTokenUnit()
                                }
                            } label: {
                                HStack(spacing: 1.5) {
                                    Text(pair.day)
                                        .fontWeight(.semibold)
                                        .foregroundStyle(d.totalTokens > 0 ? p.lavender : p.subtle)
                                        .contentTransition(reduceMotion ? .identity : .numericText())
                                        .lineLimit(1)
                                    Text("/")
                                        .foregroundStyle(p.subtle)
                                        .lineLimit(1)
                                    Text(pair.total)
                                        .fontWeight(.medium)
                                        .foregroundStyle(p.muted)
                                        .contentTransition(reduceMotion ? .identity : .numericText())
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 3)
                                .padding(.vertical, 1)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(isHoveringTrendUnit ? p.glide : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .fixedSize(horizontal: true, vertical: false)
                            .onHover { isHoveringTrendUnit = $0 }
                            .e2eTarget("trend.unit_toggle")
                            .help(unit == .m
                                ? L10n.tr(lang, zh: "点击切换为 B 计量", en: "Click to switch to B unit")
                                : L10n.tr(lang, zh: "点击切换为 M 计量", en: "Click to switch to M unit"))

                            if isHovering {
                                if period == .month, let em = earliestMonth, d.dateKey < em, d.totalTokens == 0 {
                                    Text(L10n.tr(lang, zh: "· 暂无本地记录", en: "· No logs"))
                                        .foregroundStyle(p.subtle)
                                        .lineLimit(1)
                                } else if d.totalTokens > 0 && d.sessions >= 0 {
                                    if activeReadoutLabel.count >= 10 {
                                        Text(lang == .en
                                            ? "· \(d.sessions) sess"
                                            : "· \(d.sessions) 会话")
                                            .foregroundStyle(p.muted)
                                            .lineLimit(1)
                                    } else {
                                        Text(lang == .en
                                            ? "· \(d.sessions) sess · \(Int(d.cacheHitPercent.rounded()))%"
                                            : "· \(d.sessions) 会话 · \(Int(d.cacheHitPercent.rounded()))%")
                                            .foregroundStyle(p.muted)
                                            .lineLimit(1)
                                    }
                                }
                            }
                        } else {
                            Text(L10n.tr(lang, zh: "无记录", en: "No activity"))
                                .foregroundStyle(p.subtle)
                                .lineLimit(1)
                        }
                    }
                    .font(.system(size: 10.2))
                    .monospacedDigit()
                    .lineLimit(1)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 12)
            .padding(.top, 8)

            // Chart-level continuous hover eliminates cross-column nil flicker
            GeometryReader { geo in
                let colSpacing: CGFloat = period == .hour ? 0 : 2
                let barWidth: CGFloat = {
                    switch period {
                    case .hour: return 9
                    case .day: return 24
                    case .month: return 28
                    }
                }()
                let barRadius: CGFloat = period == .hour ? 3 : 6

                HStack(spacing: colSpacing) {
                    ForEach(Array(days.enumerated()), id: \.element.id) { idx, d in
                        let isSelected = selectedIdx == idx
                        let isHighlighted = activeIdx == idx
                        let isTodayBar = period == .day && idx == days.count - 1
                        let isPreHistoryMonth = period == .month && earliestMonth.map { d.dateKey < $0 } == true && d.totalTokens == 0
                        let barH: CGFloat = d.totalTokens > 0
                            ? max(4, CGFloat(Double(d.totalTokens) / maxTok) * 48.0)
                            : (isPreHistoryMonth ? 2 : 3)
                        let hourNum = period == .hour ? Int(d.label) : nil
                        let showHourTick = hourNum.map { $0 % 3 == 0 } ?? false
                        let isMidnight = hourNum == 0
                        let xLabel: String = {
                            switch period {
                            case .day: return d.label
                            case .hour: return showHourTick ? d.label : ""
                            case .month: return Formatters.monthAxisLabel(monthKey: d.dateKey, lang: lang)
                            }
                        }()
                        let targetId: String = {
                            switch period {
                            case .day: return "trend.bar.\(idx)"
                            case .hour: return "trend.hour.bar.\(idx)"
                            case .month: return "trend.month.bar.\(idx)"
                            }
                        }()

                        Button {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.13)) {
                                uiState.selectDay(dateKey: d.dateKey, isToday: isTodayBar)
                            }
                        } label: {
                            VStack(spacing: 4) {
                                ZStack(alignment: .bottom) {
                                    Color.clear.frame(height: 50)
                                    if d.totalTokens > 0 {
                                        VStack(spacing: 0) {
                                            ForEach(d.agents.reversed()) { seg in
                                                let ratio = Double(seg.totalTokens) / Double(max(1, d.totalTokens))
                                                Rectangle()
                                                    .fill(p.agentColor(seg.id))
                                                    .frame(height: max(1, barH * CGFloat(ratio)))
                                            }
                                        }
                                        .frame(width: barWidth, height: barH)
                                        .clipShape(RoundedRectangle(cornerRadius: barRadius, style: .continuous))
                                    } else {
                                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                                            .fill(isPreHistoryMonth ? p.track.opacity(0.45) : p.track)
                                            .frame(width: barWidth, height: barH)
                                    }
                                }
                                Text(xLabel.isEmpty ? " " : xLabel)
                                    .font(.system(size: period == .hour ? 9.0 : 9.5, weight: (isSelected || isHighlighted || isMidnight) ? .semibold : .regular))
                                    .monospacedDigit()
                                    .foregroundStyle(
                                        isSelected ? p.lavender
                                            : (isHighlighted || isMidnight ? p.ink : (isPreHistoryMonth ? p.subtle.opacity(0.55) : p.subtle))
                                    )
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .frame(height: 12)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .background(
                                ZStack {
                                    if uiState.hoveredDayIdx == idx {
                                        RoundedRectangle(cornerRadius: period == .hour ? 5 : 9, style: .continuous)
                                            .fill(p.glide)
                                            .matchedGeometryEffect(id: "dayGlide", in: chartNS)
                                    }
                                    if isSelected {
                                        RoundedRectangle(cornerRadius: period == .hour ? 5 : 9, style: .continuous)
                                            .fill(p.lavenderSoft)
                                        RoundedRectangle(cornerRadius: period == .hour ? 5 : 9, style: .continuous)
                                            .strokeBorder(p.lavender.opacity(0.55), lineWidth: 0.85)
                                    }
                                }
                                .allowsHitTesting(false)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .e2eTarget(targetId)
                        .help({
                            if isTodayBar {
                                return L10n.tr(lang, zh: "返回今日用量", en: "Show Today's usage")
                            }
                            if period == .hour {
                                return L10n.tr(lang, zh: "点击查看该小时明细", en: "Click to view hourly breakdown")
                            }
                            if period == .month {
                                if let em = earliestMonth, d.dateKey == em, let md = earliestMD, !md.hasSuffix("-01") {
                                    return L10n.tr(
                                        lang,
                                        zh: "点击查看该月明细（本机记录自 \(md) 起）",
                                        en: "Click to view monthly breakdown (local logs since \(md))"
                                    )
                                }
                                return L10n.tr(lang, zh: "点击查看该月明细", en: "Click to view monthly breakdown")
                            }
                            return L10n.tr(lang, zh: "点击查看当日明细", en: "Click to view daily breakdown")
                        }())
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    guard !days.isEmpty else { return }
                    switch phase {
                    case .active(let loc):
                        let colW = max(1, geo.size.width / CGFloat(days.count))
                        let idx = max(0, min(days.count - 1, Int(loc.x / colW)))
                        if uiState.hoveredDayIdx != idx {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: hoverDur)) {
                                uiState.hoverDay(idx)
                            }
                        }
                    case .ended:
                        withAnimation(reduceMotion ? nil : .easeOut(duration: hoverDur)) {
                            uiState.hoverDay(nil)
                        }
                    }
                }
            }
            .frame(height: 74)
            .padding(.horizontal, 8)
            .padding(.bottom, 2)

            // Reserve max wrapped legend height across Day/Hour/Month for 0.0pt jump on period switch.
            ZStack(alignment: .topTrailing) {
                TrailingFlowLayout(horizontalSpacing: 10, verticalSpacing: 4) {
                    ForEach(store.maxPeriodAgentLegend, id: \.id) { ag in
                        legendDot(ag.name, color: p.agentColor(ag.id))
                    }
                }
                .opacity(0)
                .allowsHitTesting(false)

                TrailingFlowLayout(horizontalSpacing: 10, verticalSpacing: 4) {
                    ForEach(store.visibleAgentLegend(for: period), id: \.id) { ag in
                        legendDot(ag.name, color: p.agentColor(ag.id))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }

    private func legendDot(_ title: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 5.5, height: 5.5)
            Text(title)
                .font(.system(size: 9.5))
                .foregroundStyle(p.subtle)
        }
    }

    private var cardBackground: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(p.card)
                .shadow(color: p.cardShadow, radius: 2, x: 0, y: 1)
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(p.line, lineWidth: 0.75)
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [p.cardRimTop, .clear],
                        startPoint: .top,
                        endPoint: .center
                    ),
                    lineWidth: 0.75
                )
                .padding(0.75)
        }
    }
}

private struct LoadingSpinnerArc: View {
    let color: Color
    let isLoading: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isLoading)) { timeline in
            Canvas { ctx, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius: CGFloat = 5.5
                let period: Double = 0.72
                let t = timeline.date.timeIntervalSinceReferenceDate
                let startDeg = (t.truncatingRemainder(dividingBy: period) / period) * 360.0
                var path = Path()
                path.addArc(
                    center: center,
                    radius: radius,
                    startAngle: .degrees(startDeg),
                    endAngle: .degrees(startDeg + 250.0),
                    clockwise: false
                )
                ctx.stroke(
                    path,
                    with: .color(color),
                    style: StrokeStyle(lineWidth: 1.7, lineCap: .round)
                )
            }
        }
        .allowsHitTesting(false)
    }
}

private struct CardsHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

private struct UpdateNoteHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

private struct PillFramePreferenceKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 0 { value = next }
    }
}

private struct E2ETargetRectsKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        for (k, v) in nextValue() {
            value[k] = v
        }
    }
}

private struct PaceTickRectsKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        for (k, v) in nextValue() {
            value[k] = v
        }
    }
}

private struct PaceBubbleSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 { value = next }
    }
}

private struct PacePointerTriangleShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addLine(to: CGPoint(x: rect.width, y: 0))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.height))
        p.closeSubpath()
        return p
    }
}

private struct PacePointerBorderShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.height))
        p.addLine(to: CGPoint(x: rect.width, y: 0))
        return p
    }
}

extension View {
    func e2eTarget(_ id: String) -> some View {
        background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: E2ETargetRectsKey.self,
                    value: [id: geo.frame(in: .named("popoverRoot"))]
                )
            }
        )
    }
}

private struct TrailingFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 10
    var verticalSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = computeRows(maxWidth: maxWidth, subviews: subviews)
        let height = rows.reduce(CGFloat(0)) { $0 + $1.height }
            + CGFloat(max(0, rows.count - 1)) * verticalSpacing
        let width = proposal.width ?? (rows.map(\.width).max() ?? 0)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = computeRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.maxX - row.width
            for item in row.items {
                let itemY = y + (row.height - item.size.height) / 2
                item.subview.place(
                    at: CGPoint(x: x, y: itemY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private struct RowItem {
        let subview: LayoutSubview
        let size: CGSize
    }

    private struct Row {
        var items: [RowItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let needed = current.items.isEmpty ? size.width : (current.width + horizontalSpacing + size.width)
            if !current.items.isEmpty && needed > maxWidth {
                rows.append(current)
                current = Row(items: [RowItem(subview: subview, size: size)], width: size.width, height: size.height)
            } else {
                current.items.append(RowItem(subview: subview, size: size))
                current.width = needed
                current.height = max(current.height, size.height)
            }
        }
        if !current.items.isEmpty {
            rows.append(current)
        }
        return rows
    }
}

private struct PressScaleStyle: ButtonStyle {
    let scale: CGFloat
    let reduceMotion: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(!reduceMotion && configuration.isPressed ? scale : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct HoverRowButtonStyle: ButtonStyle {
    let hoverColor: Color
    let cornerRadius: CGFloat
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(configuration.isPressed ? hoverColor.opacity(1.4) : (hovering ? hoverColor : .clear))
            )
            .onHover { hovering = $0 }
    }
}
