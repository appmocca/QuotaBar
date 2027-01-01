import AppKit
import Foundation
import Combine

@MainActor
final class QuotaStore: ObservableObject {
    @Published var payload: AppPayload
    @Published var settings: AppSettings
    @Published var refreshState: RefreshVisualState = .idle
    @Published var isAutostartEnabled: Bool
    @Published var updateNote: String? = nil

    var onUpdate: (() -> Void)?
    var onManualActivity: (() -> Void)?
    var onReloginIntercept: ((String) -> Void)? = nil
    var onCheckUpdateRequested: (() -> Void)? = nil
    var onQuitRequested: (() -> Void)? = nil
    var coreRunnerOverride: (([String]) -> Data?)? = nil
    var placeboDurationSec: TimeInterval = 0.36

    private let persistSettings: Bool
    private let pollingEnabled: Bool
    private var isCollecting = false
    private var isPlaceboRefreshing = false
    private var pendingFeedbackForInFlight = false
    private var lastRefreshStartedAt: Date?
    private var pollTimer: Timer?
    private var doneResetTask: Task<Void, Never>?
    private var placeboTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var wakeRefreshTask: Task<Void, Never>?

    static let manualRefreshCooldown: TimeInterval = 90

    static let appSupportDir: URL = {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/QuotaBar", isDirectory: true)
        return base
    }()

    static let settingsURL = appSupportDir.appendingPathComponent("settings.json")
    static let snapshotURL = appSupportDir.appendingPathComponent("snapshot.json")
    static let launchAgentURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/io.github.appmocca.quotabar.plist")
    }()

    static let pinItems: [(id: String, label: String)] = [
        ("agy_gemini", "Antigravity · Gemini"),
        ("agy_claude", "Antigravity · Claude"),
        ("codex", "OpenAI Codex"),
        ("opencode", "OpenCode Go"),
        ("ark", "火山方舟"),
        ("bailian", "阿里云百炼"),
    ]

    static let agentItems: [(id: String, label: String)] = [
        ("antigravity", "Antigravity"),
        ("opencode", "OpenCode"),
        ("codex", "Codex"),
    ]

    init(startPolling: Bool = true, persistSettings: Bool = true) {
        self.persistSettings = persistSettings
        self.pollingEnabled = startPolling
        let loadedSettings = persistSettings ? Self.loadSettings() : AppSettings()
        self.settings = loadedSettings
        let autostart = Self.checkAutostart()
        self.isAutostartEnabled = autostart

        if persistSettings, let snap = Self.loadSnapshot() {
            var p = snap
            p.displayMode = loadedSettings.displayMode
            p.autostart = autostart
            p.refreshing = false
            self.payload = p
        } else {
            var p = AppPayload.empty(displayMode: loadedSettings.displayMode)
            p.autostart = autostart
            self.payload = p
        }

        if startPolling {
            startBackgroundTimer()
            observeSystemWake()
            refreshAll(manual: false, silent: true)
        }
    }

    deinit {
        pollTimer?.invalidate()
        doneResetTask?.cancel()
        placeboTask?.cancel()
        wakeRefreshTask?.cancel()
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    private func effectiveBackgroundInterval() -> TimeInterval {
        TimeInterval(min(3600, max(900, settings.refreshIntervalSec)))
    }

    private func startBackgroundTimer() {
        pollTimer?.invalidate()
        let base = effectiveBackgroundInterval()
        // Subtle ±8% jitter avoids robotic exact-second polling patterns against upstream APIs.
        let jittered = base * Double.random(in: 0.92...1.08)
        pollTimer = Timer.scheduledTimer(withTimeInterval: jittered, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.refreshAll(manual: false, silent: true)
                if self.pollingEnabled {
                    self.startBackgroundTimer()
                }
            }
        }
        if let t = pollTimer {
            RunLoop.main.add(t, forMode: .common)
        }
    }

    private func observeSystemWake() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.wakeRefreshTask?.cancel()
                self.wakeRefreshTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard !Task.isCancelled, let self = self else { return }
                    let elapsed = Date().timeIntervalSince(self.lastRefreshStartedAt ?? .distantPast)
                    if elapsed >= self.effectiveBackgroundInterval() {
                        self.refreshAll(manual: false, silent: true)
                    }
                }
            }
        }
    }

    func refreshAll(manual: Bool, silent: Bool = false, now: Date = Date()) {
        // If a request is already in flight, never spawn a duplicate. Promote silent run to visible feedback if user clicked.
        if isCollecting {
            if manual {
                onManualActivity?()
                pendingFeedbackForInFlight = true
                doneResetTask?.cancel()
                placeboTask?.cancel()
                isPlaceboRefreshing = false
                refreshState = .loading
            }
            return
        }

        if manual && isPlaceboRefreshing {
            return
        }

        // 90s placebo cooldown applies after BOTH automatic/silent and manual real refreshes.
        if manual,
           let last = lastRefreshStartedAt,
           now.timeIntervalSince(last) < Self.manualRefreshCooldown {
            onManualActivity?()
            isPlaceboRefreshing = true
            doneResetTask?.cancel()
            placeboTask?.cancel()
            refreshState = .loading
            let waitNs = UInt64(max(0.01, placeboDurationSec) * 1_000_000_000)
            placeboTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: waitNs)
                guard !Task.isCancelled, let self = self else { return }
                self.isPlaceboRefreshing = false
                self.showDoneFeedback()
            }
            return
        }

        if manual {
            onManualActivity?()
        }
        // Anchor the 90s cooldown at the START of the real refresh (auto or manual).
        lastRefreshStartedAt = now
        if pollingEnabled {
            startBackgroundTimer()
        }
        isCollecting = true
        pendingFeedbackForInFlight = !silent
        if !silent {
            doneResetTask?.cancel()
            placeboTask?.cancel()
            isPlaceboRefreshing = false
            refreshState = .loading
        }

        let coreURL = Self.resolveCoreBinaryURL()
        let runner = self.coreRunnerOverride

        Task.detached(priority: .utility) { [weak self] in
            let data = runner != nil ? runner!([]) : Self.runCoreProcess(binaryURL: coreURL, args: [])
            await MainActor.run { [weak self] in
                guard let self = self else { return }
                self.isCollecting = false
                let wantFeedback = self.pendingFeedbackForInFlight
                self.pendingFeedbackForInFlight = false
                guard let data = data else {
                    if wantFeedback {
                        self.refreshState = .idle
                    }
                    return
                }
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                if var decoded = try? decoder.decode(AppPayload.self, from: data) {
                    // Read the latest displayMode on MainActor so mid-flight switches are preserved.
                    decoded.displayMode = self.payload.displayMode
                    decoded.autostart = self.isAutostartEnabled
                    decoded.refreshing = false
                    self.payload = decoded
                    self.onUpdate?()
                    if wantFeedback {
                        self.showDoneFeedback()
                    }
                } else if wantFeedback {
                    self.refreshState = .idle
                }
            }
        }
    }

    private func showDoneFeedback() {
        doneResetTask?.cancel()
        refreshState = .done
        doneResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            if self?.refreshState == .done {
                self?.refreshState = .idle
            }
        }
    }

    private func persistAndNotify() {
        if persistSettings {
            Self.saveSettings(settings)
        }
        onUpdate?()
    }

    func setDisplayMode(_ mode: String) {
        guard payload.displayMode != mode || settings.displayMode != mode else { return }
        payload.displayMode = mode
        settings.displayMode = mode
        persistAndNotify()
    }

    var resolvedLang: ResolvedLang {
        L10n.resolve(settings.language)
    }

    func setLanguage(_ lang: AppLanguage) {
        guard settings.language != lang else { return }
        settings.language = lang
        persistAndNotify()
    }

    func setQuotaViewMode(_ mode: QuotaViewMode) {
        guard settings.quotaViewMode != mode else { return }
        settings.quotaViewMode = mode
        persistAndNotify()
    }

    func toggleTrendTokenUnit() {
        settings.trendTokenUnit = (settings.trendTokenUnit == .m) ? .b : .m
        persistAndNotify()
    }

    func cycleTrendPeriod() {
        settings.trendPeriod = settings.trendPeriod.next
        persistAndNotify()
    }

    func setAlertThreshold(_ threshold: Int) {
        guard AppSettings.allowedAlertThresholds.contains(threshold),
              settings.alertThreshold != threshold else { return }
        settings.alertThreshold = threshold
        persistAndNotify()
    }

    func setRefreshInterval(_ sec: Int) {
        guard AppSettings.allowedRefreshIntervals.contains(sec),
              settings.refreshIntervalSec != sec else { return }
        settings.refreshIntervalSec = sec
        if pollingEnabled {
            startBackgroundTimer()
        }
        persistAndNotify()
    }

    func toggleShowLocalStats() {
        settings.showLocalStats.toggle()
        persistAndNotify()
    }

    func moveQuota(id: String, delta: Int) {
        let validIds = orderedCatalogQuotaIds
        var order = Self.normalizedOrder(current: settings.quotaOrder, validIds: validIds, defaults: AppSettings.defaultQuotaOrder)
        guard let idx = order.firstIndex(of: id) else { return }
        let target = idx + delta
        guard target >= 0 && target < order.count else { return }
        order.swapAt(idx, target)
        settings.quotaOrder = order
        persistAndNotify()
    }

    func toggleQuotaHidden(id: String) {
        let validIds = orderedCatalogQuotaIds
        if let rmIdx = settings.hiddenQuotas.firstIndex(of: id) {
            settings.hiddenQuotas.remove(at: rmIdx)
        } else {
            let visibleCount = validIds.filter { !settings.hiddenQuotas.contains($0) }.count
            guard visibleCount > 1 else { return }
            settings.hiddenQuotas.append(id)
            if settings.displayMode == "pin:\(id)" || payload.displayMode == "pin:\(id)" {
                settings.displayMode = "auto"
                payload.displayMode = "auto"
            }
        }
        persistAndNotify()
    }

    private func dynamicAgentIdsAndFallbacks() -> (ids: [String], fallbacks: [String: String]) {
        var ids: [String] = []
        var seen = Set<String>()
        var fallbacks: [String: String] = Dictionary(uniqueKeysWithValues: Self.agentItems.map { ($0.id, $0.label) })

        for a in payload.stats.todayAgents {
            if !seen.contains(a.id) {
                ids.append(a.id)
                seen.insert(a.id)
            }
            if !a.name.isEmpty {
                fallbacks[a.id] = a.name
            }
        }
        for collection in [payload.stats.days, payload.stats.hours, payload.stats.months] {
            for d in collection {
                for seg in d.agents {
                    if !seen.contains(seg.id) {
                        ids.append(seg.id)
                        seen.insert(seg.id)
                    }
                    if !seg.name.isEmpty {
                        fallbacks[seg.id] = seg.name
                    }
                }
            }
        }
        if ids.isEmpty {
            ids = Self.agentItems.map { $0.id }
        }
        return (ids, fallbacks)
    }

    func moveAgent(id: String, delta: Int) {
        let validIds = dynamicAgentIdsAndFallbacks().ids
        var order = Self.normalizedOrder(current: settings.agentOrder, validIds: validIds, defaults: AppSettings.defaultAgentOrder)
        guard let idx = order.firstIndex(of: id) else { return }
        let target = idx + delta
        guard target >= 0 && target < order.count else { return }
        order.swapAt(idx, target)
        settings.agentOrder = order
        persistAndNotify()
    }

    func toggleAgentHidden(id: String) {
        if let rmIdx = settings.hiddenAgents.firstIndex(of: id) {
            settings.hiddenAgents.remove(at: rmIdx)
        } else {
            settings.hiddenAgents.append(id)
        }
        persistAndNotify()
    }

    func resetPreferences() {
        let keptDisplayMode = settings.displayMode
        settings = AppSettings(displayMode: keptDisplayMode)
        payload.displayMode = keptDisplayMode
        if pollingEnabled {
            startBackgroundTimer()
        }
        persistAndNotify()
    }

    func requestCheckUpdate() {
        onCheckUpdateRequested?()
    }

    func requestQuit() {
        onQuitRequested?()
    }

    func toggleAutostart() {
        if !persistSettings {
            isAutostartEnabled.toggle()
            payload.autostart = isAutostartEnabled
            onUpdate?()
            return
        }
        let target = !Self.checkAutostart()
        Self.applyAutostart(enabled: target)
        isAutostartEnabled = Self.checkAutostart()
        payload.autostart = isAutostartEnabled
        onUpdate?()
    }

    // MARK: - Ordered & Filtered Projections

    static func normalizedOrder(current: [String], validIds: [String], defaults: [String]) -> [String] {
        let validSet = Set(validIds)
        var out: [String] = []
        var seen = Set<String>()
        for id in current where validSet.contains(id) && !seen.contains(id) {
            out.append(id)
            seen.insert(id)
        }
        for id in defaults where validSet.contains(id) && !seen.contains(id) {
            out.append(id)
            seen.insert(id)
        }
        for id in validIds where !seen.contains(id) {
            out.append(id)
            seen.insert(id)
        }
        return out
    }

    static func visibleQuotas(from quotas: [QuotaEntry], settings: AppSettings) -> [QuotaEntry] {
        guard !quotas.isEmpty else { return [] }
        let byId = Dictionary(uniqueKeysWithValues: quotas.map { ($0.id, $0) })
        let order = normalizedOrder(current: settings.quotaOrder, validIds: quotas.map { $0.id }, defaults: AppSettings.defaultQuotaOrder)
        let sorted = order.compactMap { byId[$0] }
        let hiddenSet = Set(settings.hiddenQuotas)
        let filtered = sorted.filter { !hiddenSet.contains($0.id) }
        return filtered.isEmpty ? [sorted[0]] : filtered
    }

    var visibleQuotas: [QuotaEntry] {
        Self.visibleQuotas(from: payload.quotas, settings: settings)
    }

    private var orderedCatalogQuotaIds: [String] {
        let ids = payload.quotas.isEmpty ? Self.pinItems.map { $0.id } : payload.quotas.map { $0.id }
        return Self.normalizedOrder(current: settings.quotaOrder, validIds: ids, defaults: AppSettings.defaultQuotaOrder)
    }

    var orderedCatalogQuotas: [(id: String, label: String, shortTag: String, isHidden: Bool)] {
        let hiddenSet = Set(settings.hiddenQuotas)
        let lang = resolvedLang
        let byId = Dictionary(uniqueKeysWithValues: payload.quotas.map { ($0.id, $0) })
        let fallbackById = Dictionary(uniqueKeysWithValues: Self.pinItems.map { ($0.id, $0.label) })
        return orderedCatalogQuotaIds.map { id in
            let q = byId[id]
            let rawLabel = q?.name ?? fallbackById[id] ?? id
            let label = L10n.providerName(id: id, fallback: rawLabel, lang: lang)
            let tag = q?.shortTag ?? String(id.prefix(3)).uppercased()
            return (id: id, label: label, shortTag: tag, isHidden: hiddenSet.contains(id))
        }
    }

    var orderedAgentCatalog: [(id: String, label: String, isHidden: Bool)] {
        let hiddenSet = Set(settings.hiddenAgents)
        let (validIds, fallbacks) = dynamicAgentIdsAndFallbacks()
        let lang = resolvedLang
        let order = Self.normalizedOrder(current: settings.agentOrder, validIds: validIds, defaults: AppSettings.defaultAgentOrder)
        return order.map { id in
            let label = L10n.agentName(id: id, fallback: fallbacks[id] ?? id, lang: lang)
            return (id: id, label: label, isHidden: hiddenSet.contains(id))
        }
    }

    func visibleAgentLegend(for period: TrendPeriod) -> [(id: String, name: String)] {
        let buckets: [DailyUsageBar]
        switch period {
        case .day: buckets = projectedStats.days
        case .hour: buckets = projectedStats.hours
        case .month: buckets = projectedStats.months
        }
        var activeIds = Set<String>()
        for d in buckets {
            for seg in d.agents where seg.totalTokens > 0 {
                activeIds.insert(seg.id)
            }
        }
        let catalog = orderedAgentCatalog.filter { !$0.isHidden }
        if !activeIds.isEmpty {
            return catalog.filter { activeIds.contains($0.id) }.map { ($0.id, $0.label) }
        }
        return catalog.map { ($0.id, $0.label) }
    }

    var visibleAgentLegend: [(id: String, name: String)] {
        visibleAgentLegend(for: settings.trendPeriod)
    }

    var maxPeriodAgentLegend: [(id: String, name: String)] {
        let stats = projectedStats
        var activeIds = Set<String>()
        for series in [stats.days, stats.hours, stats.months] {
            for d in series {
                for seg in d.agents where seg.totalTokens > 0 {
                    activeIds.insert(seg.id)
                }
            }
        }
        let catalog = orderedAgentCatalog.filter { !$0.isHidden }
        if !activeIds.isEmpty {
            return catalog.filter { activeIds.contains($0.id) }.map { ($0.id, $0.label) }
        }
        return catalog.map { ($0.id, $0.label) }
    }

    var projectedStats: LocalStats {
        let hiddenSet = Set(settings.hiddenAgents)
        let raw = payload.stats
        let allIds = dynamicAgentIdsAndFallbacks().ids
        let order = Self.normalizedOrder(current: settings.agentOrder, validIds: allIds, defaults: AppSettings.defaultAgentOrder)
        let visibleIds = order.filter { !hiddenSet.contains($0) }
        let visibleSet = Set(visibleIds)

        let rowById = Dictionary(uniqueKeysWithValues: raw.todayAgents.map { ($0.id, $0) })
        let orderedRows = visibleIds.compactMap { rowById[$0] }

        let totalTokens = orderedRows.reduce(UInt64(0)) { $0 + $1.totalTokens }
        let totalSessions = orderedRows.reduce(0) { $0 + $1.sessions }
        let totalCache = orderedRows.reduce(UInt64(0)) { $0 + $1.cacheTokens }
        let totalInput = orderedRows.reduce(UInt64(0)) { $0 + $1.inputTokens }
        let cacheDenom = totalCache + totalInput
        let cacheHit = cacheDenom > 0 ? (Double(totalCache) / Double(cacheDenom)) * 100.0 : 0.0

        func projectBuckets(_ rawBuckets: [DailyUsageBar], isDaySeries: Bool) -> [DailyUsageBar] {
            rawBuckets.enumerated().map { idx, d in
                let segById = Dictionary(uniqueKeysWithValues: d.agents.map { ($0.id, $0) })
                let segs = visibleIds.compactMap { segById[$0] }.filter { $0.totalTokens > 0 }
                let dayTotal = segs.reduce(UInt64(0)) { $0 + $1.totalTokens }
                let allVisible = d.agents.allSatisfy { visibleSet.contains($0.id) }
                let isToday = isDaySeries && idx == rawBuckets.count - 1
                let hasFullSegDetail = segs.allSatisfy(\.hasDetailedMetrics)

                let bIn: UInt64
                let bCache: UInt64
                let bOut: UInt64
                let bSess: Int
                let bHit: Double

                if segs.isEmpty {
                    bIn = 0
                    bCache = 0
                    bOut = 0
                    bSess = 0
                    bHit = 0
                } else if hasFullSegDetail {
                    bIn = segs.reduce(UInt64(0)) { $0 + ($1.inputTokens ?? 0) }
                    bCache = segs.reduce(UInt64(0)) { $0 + ($1.cacheTokens ?? 0) }
                    bOut = segs.reduce(UInt64(0)) { $0 + ($1.outputTokens ?? 0) }
                    bSess = segs.reduce(0) { $0 + ($1.sessions ?? 0) }
                    let denom = bIn + bCache
                    bHit = denom > 0 ? (Double(bCache) / Double(denom)) * 100.0 : 0.0
                } else if allVisible {
                    bIn = d.inputTokens
                    bCache = d.cacheTokens
                    bOut = d.outputTokens
                    bSess = d.sessions
                    bHit = d.cacheHitPercent
                } else if isToday {
                    bIn = orderedRows.reduce(UInt64(0)) { $0 + $1.inputTokens }
                    bCache = totalCache
                    bOut = orderedRows.reduce(UInt64(0)) { $0 + $1.outputTokens }
                    bSess = totalSessions
                    bHit = cacheHit
                } else {
                    bIn = 0
                    bCache = 0
                    bOut = 0
                    bSess = -1
                    bHit = -1
                }

                return DailyUsageBar(
                    dateKey: d.dateKey,
                    label: d.label,
                    totalTokens: dayTotal,
                    inputTokens: bIn,
                    cacheTokens: bCache,
                    outputTokens: bOut,
                    cacheHitPercent: bHit,
                    sessions: bSess,
                    agents: segs
                )
            }
        }

        let filteredFirstSeen = raw.firstSeenByAgent.filter { visibleSet.contains($0.key) }

        return LocalStats(
            todayTotalTokens: totalTokens,
            todayCacheHitPercent: cacheHit,
            todaySessions: totalSessions,
            todayAgents: orderedRows,
            days: projectBuckets(raw.days, isDaySeries: true),
            hours: projectBuckets(raw.hours, isDaySeries: false),
            months: projectBuckets(raw.months, isDaySeries: false),
            asOf: raw.asOf,
            firstSeenByAgent: filteredFirstSeen
        )
    }

    func triggerRelogin(id: String) {
        if let intercept = onReloginIntercept {
            intercept(id)
            return
        }
        let prefix = "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; "
        let cmd: String
        switch id {
        case "agy_gemini", "agy_claude":
            cmd = prefix + "agy login"
        case "codex":
            cmd = prefix + "codex login"
        case "opencode":
            cmd = prefix + "opencode auth login"
        case "ark":
            cmd = prefix + "arkcli auth login"
        case "bailian":
            cmd = prefix + "bl auth login"
        default:
            return
        }
        let escaped = cmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        try? proc.run()
    }

    // MARK: - Helpers

    static func resolveCoreBinaryURL() -> URL {
        if let exe = Bundle.main.executableURL {
            let sibling = exe.deletingLastPathComponent().appendingPathComponent("quotabar-core")
            if FileManager.default.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/quotabar-target/release/quotabar-core")
    }

    nonisolated static func runCoreProcess(binaryURL: URL, args: [String]) -> Data? {
        guard FileManager.default.isExecutableFile(atPath: binaryURL.path) else {
            return nil
        }
        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        proc.standardInput = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return nil
        }

        // Read stdout to EOF synchronously before waiting (zero leaks, zero deadlock for small JSON).
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let _ = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        try? outPipe.fileHandleForReading.close()
        try? errPipe.fileHandleForReading.close()

        guard proc.terminationStatus == 0, !outData.isEmpty else {
            return nil
        }
        return outData
    }

    static func loadSettings() -> AppSettings {
        guard let data = try? Data(contentsOf: settingsURL) else {
            return AppSettings()
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return (try? decoder.decode(AppSettings.self, from: data)) ?? AppSettings()
    }

    static func saveSettings(_ settings: AppSettings) {
        let fm = FileManager.default
        try? fm.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        if let data = try? encoder.encode(settings) {
            try? data.write(to: settingsURL, options: .atomic)
        }
    }

    static func loadSnapshot() -> AppPayload? {
        guard let data = try? Data(contentsOf: snapshotURL) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(AppPayload.self, from: data)
    }

    static func checkAutostart() -> Bool {
        FileManager.default.fileExists(atPath: launchAgentURL.path)
    }

    static func applyAutostart(enabled: Bool) {
        let fm = FileManager.default
        if !enabled {
            try? fm.removeItem(at: launchAgentURL)
            return
        }
        let preferred = "/Applications/QuotaBar.app/Contents/MacOS/QuotaBar"
        let execPath = fm.fileExists(atPath: preferred)
            ? preferred
            : (Bundle.main.executablePath ?? preferred)

        let dir = launchAgentURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>io.github.appmocca.quotabar</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(execPath)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <false/>
            <key>ProcessType</key>
            <string>Interactive</string>
        </dict>
        </plist>
        """
        try? plist.data(using: .utf8)?.write(to: launchAgentURL, options: .atomic)
    }
}
