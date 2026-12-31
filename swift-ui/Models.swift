import Foundation

struct QuotaWindow: Codable, Equatable, Identifiable {
    let key: String
    let label: String
    let usedPercent: Double
    let pacePercent: Double?
    let resetAt: String?
    let detail: String?

    var id: String { key }
}

struct QuotaEntry: Codable, Equatable, Identifiable {
    let id: String
    let shortTag: String
    let name: String
    let plan: String?
    let status: String
    let message: String?
    let windows: [QuotaWindow]
    let primaryPercent: Double?
    let maxPercent: Double?
    let reloginSupported: Bool
}

struct ModelUsageRow: Codable, Equatable, Identifiable {
    let model: String
    let totalTokens: UInt64
    let inputTokens: UInt64
    let cacheTokens: UInt64
    let outputTokens: UInt64
    let sharePercent: Double

    var id: String { model }
}

struct AgentUsageRow: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    let totalTokens: UInt64
    let inputTokens: UInt64
    let cacheTokens: UInt64
    let outputTokens: UInt64
    let cacheHitPercent: Double
    let sessions: Int
    let paceMultiplier: Double?
    let models: [ModelUsageRow]
}

struct DailyAgentBreakdown: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    let totalTokens: UInt64
    let inputTokens: UInt64?
    let cacheTokens: UInt64?
    let outputTokens: UInt64?
    let cacheHitPercent: Double?
    let sessions: Int?
    let models: [ModelUsageRow]?

    init(
        id: String,
        name: String,
        totalTokens: UInt64,
        inputTokens: UInt64? = nil,
        cacheTokens: UInt64? = nil,
        outputTokens: UInt64? = nil,
        cacheHitPercent: Double? = nil,
        sessions: Int? = nil,
        models: [ModelUsageRow]? = nil
    ) {
        self.id = id
        self.name = name
        self.totalTokens = totalTokens
        self.inputTokens = inputTokens
        self.cacheTokens = cacheTokens
        self.outputTokens = outputTokens
        self.cacheHitPercent = cacheHitPercent
        self.sessions = sessions
        self.models = models
    }

    var hasDetailedMetrics: Bool {
        inputTokens != nil && sessions != nil
    }
}

struct DailyUsageBar: Codable, Equatable, Identifiable {
    let dateKey: String
    let label: String
    let totalTokens: UInt64
    let inputTokens: UInt64
    let cacheTokens: UInt64
    let outputTokens: UInt64
    let cacheHitPercent: Double
    let sessions: Int
    let agents: [DailyAgentBreakdown]

    var id: String { dateKey }
}

struct LocalStats: Codable, Equatable {
    let todayTotalTokens: UInt64
    let todayCacheHitPercent: Double
    let todaySessions: Int
    let todayAgents: [AgentUsageRow]
    let days: [DailyUsageBar]

    static let empty = LocalStats(
        todayTotalTokens: 0,
        todayCacheHitPercent: 0,
        todaySessions: 0,
        todayAgents: [],
        days: []
    )
}

enum QuotaViewMode: String, Codable, Equatable {
    case used = "used"
    case remaining = "remaining"
}

struct AppSettings: Codable, Equatable {
    static let defaultQuotaOrder: [String] = [
        "agy_gemini", "agy_claude", "codex", "opencode", "ark", "bailian"
    ]
    static let defaultAgentOrder: [String] = [
        "antigravity", "opencode", "ark", "bailian", "local", "codex"
    ]
    static let legacyAgentOrder: [String] = [
        "antigravity", "opencode", "codex"
    ]
    static let allowedAlertThresholds: [Int] = [80, 85, 90, 0]
    static let allowedRefreshIntervals: [Int] = [300, 600, 1800]

    var displayMode: String
    var quotaViewMode: QuotaViewMode
    var quotaOrder: [String]
    var hiddenQuotas: [String]
    var showLocalStats: Bool
    var agentOrder: [String]
    var hiddenAgents: [String]
    var alertThreshold: Int
    var refreshIntervalSec: Int
    var language: AppLanguage

    init(
        displayMode: String = "auto",
        quotaViewMode: QuotaViewMode = .used,
        quotaOrder: [String] = Self.defaultQuotaOrder,
        hiddenQuotas: [String] = [],
        showLocalStats: Bool = true,
        agentOrder: [String] = Self.defaultAgentOrder,
        hiddenAgents: [String] = [],
        alertThreshold: Int = 85,
        refreshIntervalSec: Int = 1800,
        language: AppLanguage = .system
    ) {
        self.displayMode = displayMode
        self.quotaViewMode = quotaViewMode
        self.quotaOrder = quotaOrder
        self.hiddenQuotas = hiddenQuotas
        self.showLocalStats = showLocalStats
        self.agentOrder = agentOrder
        self.hiddenAgents = hiddenAgents
        self.alertThreshold = alertThreshold
        self.refreshIntervalSec = refreshIntervalSec
        self.language = language
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.displayMode = try c.decodeIfPresent(String.self, forKey: .displayMode) ?? "auto"
        let rawViewMode = try c.decodeIfPresent(String.self, forKey: .quotaViewMode) ?? QuotaViewMode.used.rawValue
        self.quotaViewMode = QuotaViewMode(rawValue: rawViewMode) ?? .used
        self.quotaOrder = try c.decodeIfPresent([String].self, forKey: .quotaOrder) ?? Self.defaultQuotaOrder
        self.hiddenQuotas = try c.decodeIfPresent([String].self, forKey: .hiddenQuotas) ?? []
        self.showLocalStats = try c.decodeIfPresent(Bool.self, forKey: .showLocalStats) ?? true
        self.agentOrder = try c.decodeIfPresent([String].self, forKey: .agentOrder) ?? Self.defaultAgentOrder
        self.hiddenAgents = try c.decodeIfPresent([String].self, forKey: .hiddenAgents) ?? []
        let alert = try c.decodeIfPresent(Int.self, forKey: .alertThreshold) ?? 85
        self.alertThreshold = Self.allowedAlertThresholds.contains(alert) ? alert : 85
        let interval = try c.decodeIfPresent(Int.self, forKey: .refreshIntervalSec) ?? 1800
        self.refreshIntervalSec = Self.allowedRefreshIntervals.contains(interval) ? interval : 1800
        let rawLang = try c.decodeIfPresent(String.self, forKey: .language) ?? AppLanguage.system.rawValue
        self.language = AppLanguage(rawValue: rawLang) ?? .system
    }

    var isCustomizedBeyondDisplayMode: Bool {
        quotaViewMode != .used
            || quotaOrder != Self.defaultQuotaOrder
            || !hiddenQuotas.isEmpty
            || !showLocalStats
            || (agentOrder != Self.defaultAgentOrder && agentOrder != Self.legacyAgentOrder)
            || !hiddenAgents.isEmpty
            || alertThreshold != 85
            || refreshIntervalSec != 1800
            || language != .system
    }
}

struct AppPayload: Codable, Equatable {
    var updatedAt: String
    var updatedHhmm: String
    var displayMode: String
    var autostart: Bool
    var proxyDetected: String?
    var refreshing: Bool
    var quotas: [QuotaEntry]
    var stats: LocalStats

    static func empty(displayMode: String = "auto") -> AppPayload {
        AppPayload(
            updatedAt: "",
            updatedHhmm: "--:--",
            displayMode: displayMode,
            autostart: false,
            proxyDetected: nil,
            refreshing: false,
            quotas: [],
            stats: .empty
        )
    }
}

enum RefreshVisualState: Equatable {
    case idle
    case loading
    case done
}

enum Formatters {
    private static let isoWithFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func tokens(_ n: UInt64) -> String {
        if n == 0 { return "—" }
        let v = Double(n)
        if v >= 1_000_000_000 {
            let b = v / 1_000_000_000
            return b >= 10 ? String(format: "%.1fB", b) : String(format: "%.2fB", b)
        }
        if v >= 1_000_000 {
            let m = v / 1_000_000
            if m >= 100 {
                return String(format: "%.0fM", m)
            }
            let rounded = (m * 10).rounded() / 10
            if rounded == rounded.rounded() {
                return String(format: "%.0fM", rounded)
            }
            return String(format: "%.1fM", rounded)
        }
        if v >= 1_000 {
            return "\(Int((v / 1_000).rounded()))K"
        }
        return "\(n)"
    }

    static func percentInt(_ p: Double?) -> String {
        guard let p = p, p.isFinite else { return "—" }
        if p > 0 && p < 1 { return "<1%" }
        return "\(Int(p.rounded()))%"
    }

    /// Formats a quota window percentage according to Used vs Remaining view mode,
    /// keeping integer used + remaining == 100% consistent across all readouts.
    static func quotaPercentInt(_ usedPercent: Double?, mode: QuotaViewMode) -> String {
        guard let p = usedPercent, p.isFinite else { return "—" }
        let clamped = max(0.0, min(100.0, p))
        switch mode {
        case .used:
            if clamped > 0 && clamped < 1 { return "<1%" }
            return "\(Int(clamped.rounded()))%"
        case .remaining:
            let rem = 100.0 - clamped
            if rem <= 0 { return "0%" }
            if rem < 1 { return "<1%" }
            if clamped > 0 && clamped < 0.5 { return "99%" }
            return "\(100 - Int(clamped.rounded()))%"
        }
    }

    static func countdown(iso: String?, now: Date = Date(), lang: ResolvedLang = .zh) -> String {
        guard let iso = iso, !iso.isEmpty else {
            return L10n.tr(lang, zh: "重置时间未知", en: "Reset time unknown")
        }
        guard let target = isoWithFrac.date(from: iso) ?? isoBasic.date(from: iso) else {
            return L10n.tr(lang, zh: "重置时间未知", en: "Reset time unknown")
        }
        let diff = target.timeIntervalSince(now)
        if diff <= 0 {
            return L10n.tr(lang, zh: "即将重置", en: "Resetting soon")
        }
        let totalMin = Int(ceil(diff / 60.0))
        let d = totalMin / 1440
        let h = (totalMin % 1440) / 60
        let m = totalMin % 60
        if lang == .en {
            if d > 0 { return h > 0 ? "Resets in \(d)d \(h)h" : "Resets in \(d)d" }
            if h > 0 { return m > 0 ? "Resets in \(h)h \(m)m" : "Resets in \(h)h" }
            return "Resets in \(m)m"
        }
        if d > 0 {
            return h > 0 ? "\(d) 天 \(h) 小时后重置" : "\(d) 天后重置"
        }
        if h > 0 {
            return m > 0 ? "\(h) 小时 \(m) 分钟后重置" : "\(h) 小时后重置"
        }
        return "\(m) 分钟后重置"
    }

    /// Largest-remainder rounding so percentages for a complete set sum cleanly to 100.
    static func roundedPercentages(_ values: [Double]) -> [Int] {
        guard !values.isEmpty else { return [] }
        let sum = values.reduce(0, +)
        guard abs(sum - 100.0) <= 0.6 else {
            return values.map { Int($0.rounded()) }
        }
        let floors = values.map { Int(floor($0)) }
        var remainder = 100 - floors.reduce(0, +)
        let order = values.indices.sorted {
            (values[$0] - floor(values[$0])) > (values[$1] - floor(values[$1]))
        }
        var out = floors
        var i = 0
        while remainder > 0 && i < order.count {
            out[order[i]] += 1
            remainder -= 1
            i += 1
        }
        return out
    }

    static func shortIO(input: UInt64, output: UInt64) -> String {
        if input == 0 && output == 0 { return "—" }
        return "\(tokens(input)) / \(tokens(output))"
    }
}
