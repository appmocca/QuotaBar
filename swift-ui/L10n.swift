import Foundation

enum AppLanguage: String, Codable, Equatable, CaseIterable {
    case system = "system"
    case zh = "zh"
    case en = "en"
}

enum ResolvedLang: Equatable {
    case zh
    case en
}

enum L10n {
    @MainActor static var systemLangOverrideForTest: ResolvedLang? = nil

    nonisolated static func detectSystemLang(preferred: [String] = Locale.preferredLanguages) -> ResolvedLang {
        if let first = preferred.first?.lowercased(), first.hasPrefix("zh") {
            return .zh
        }
        return .en
    }

    @MainActor static func resolve(_ setting: AppLanguage) -> ResolvedLang {
        switch setting {
        case .zh: return .zh
        case .en: return .en
        case .system: return systemLangOverrideForTest ?? detectSystemLang()
        }
    }

    static func tr(_ lang: ResolvedLang, zh: String, en: String) -> String {
        lang == .zh ? zh : en
    }

    static func providerName(id: String, fallback: String, lang: ResolvedLang) -> String {
        switch id {
        case "ark":
            return lang == .zh ? "火山方舟" : "Volcengine Ark"
        case "bailian":
            return lang == .zh ? "阿里云百炼" : "Alibaba Bailian"
        case "none":
            return lang == .zh ? "未检测到本机 AI 工具" : "No local AI CLI detected"
        default:
            return fallback
        }
    }

    static func agentName(id: String, fallback: String, lang: ResolvedLang) -> String {
        switch id {
        case "antigravity":
            return "Antigravity"
        case "opencode":
            return "OpenCode"
        case "codex":
            return "Codex"
        case "ark":
            return lang == .zh ? "火山方舟" : "Volcengine Ark"
        case "bailian":
            return lang == .zh ? "阿里云百炼" : "Alibaba Bailian"
        case "local":
            return lang == .zh ? "本地模型" : "Local Models"
        case "anthropic":
            return "Anthropic"
        case "openai":
            return "OpenAI"
        case "deepseek":
            return "DeepSeek"
        case "openrouter":
            return "OpenRouter"
        default:
            return fallback
        }
    }

    static func windowShortLabel(key: String, fallback: String, lang: ResolvedLang) -> String {
        switch key {
        case "5h": return "5h"
        case "weekly": return lang == .zh ? "周" : "Wk"
        case "monthly": return lang == .zh ? "月" : "Mo"
        default: return fallback
        }
    }

    static func windowFullLabel(key: String, fallback: String, lang: ResolvedLang) -> String {
        switch key {
        case "5h": return "5h"
        case "weekly": return lang == .zh ? "周" : "Weekly"
        case "monthly": return lang == .zh ? "月" : "Monthly"
        default: return fallback
        }
    }

    static func quotaMessage(_ raw: String?, status: String, lang: ResolvedLang) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if lang == .zh {
            if !trimmed.isEmpty {
                // Keep exact specific reasons (e.g. pending sign-in / expired subscription) instead of overwriting.
                return trimmed == "登录已失效，请重新授权" ? "登录已失效" : trimmed
            }
            return status == "auth_required" ? "登录已失效" : "暂不可用"
        }

        if trimmed.isEmpty {
            return status == "auth_required" ? "Session expired" : "Unavailable"
        }
        let raw = trimmed
        let exact: [String: String] = [
            "未检测到本机 AI 工具": "No local AI CLI detected",
            "请先安装并登录 Antigravity / Codex / OpenCode / Ark / 百炼 CLI": "Install and sign in to a supported CLI first",
            "输出为空": "Empty output",
            "stdout 不是有效 JSON": "Invalid JSON output",
            "请求超时": "Request timed out",
            "等待登录授权": "Waiting for sign-in",
            "未返回配额分组": "No quota groups returned",
            "缺少 Gemini 分组": "Missing Gemini quota group",
            "缺少 Claude 分组": "Missing Claude quota group",
            "未找到 ~/.codex/auth.json": "Missing ~/.codex/auth.json",
            "Codex 凭据文件格式异常": "Malformed Codex credential file",
            "Codex 凭据缺少 access_token": "Missing Codex access token",
            "登录已失效，请重新授权": "Session expired, please sign in again",
            "响应缺少限额窗口": "Missing quota windows in response",
            "未找到 OpenCode 活跃凭据": "No active OpenCode credential",
            "OpenCode 凭据缺少 access token": "Missing OpenCode access token",
            "订阅无效或已到期": "Subscription inactive or expired",
            "响应缺少 usage 字段": "Missing usage field in response",
            "未检测到有效订阅": "No active subscription found",
            "未检测到有效百炼套餐": "No active Bailian plan found",
            "无详细信息": "No details available",
        ]
        if let mapped = exact[raw] {
            return mapped
        }
        if raw.hasPrefix("网络请求失败") { return "Network request failed" }
        if raw.hasPrefix("解析响应失败") { return "Failed to parse response" }
        if raw.hasPrefix("JSON 解析失败") { return "JSON parse error" }
        if raw.hasPrefix("无法启动命令") { return "Failed to launch CLI" }
        if raw.hasPrefix("未安装 ") {
            return "Not installed: \(raw.dropFirst(4))"
        }
        if raw.hasPrefix("Codex 续期失败") { return "Codex token refresh failed" }
        if raw.hasPrefix("OpenCode 续期失败") { return "OpenCode token refresh failed" }
        if raw.hasPrefix("解析续期响应失败") { return "Failed to parse refresh response" }
        if raw.contains("退出码") { return "CLI exited with error" }
        // Avoid leaking raw Chinese strings when UI is set to English.
        let hasCJK = raw.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        return hasCJK ? "Service unavailable" : raw
    }
}
