import Foundation
import Combine

@MainActor
final class QuotaStore: ObservableObject {
    @Published var payload: AppPayload
    @Published var refreshState: RefreshVisualState = .idle
    @Published var isAutostartEnabled: Bool
    @Published var updateNote: String? = nil

    var onUpdate: (() -> Void)?
    var onManualActivity: (() -> Void)?
    var onReloginIntercept: ((String) -> Void)? = nil
    var coreRunnerOverride: (([String]) -> Data?)? = nil

    private let persistSettings: Bool
    private var isCollecting = false
    private var lastFullRefresh: Date?
    private var lastManualRefresh: Date?
    private var pollTimer: Timer?
    private var doneResetTask: Task<Void, Never>?

    private static let pollInterval: TimeInterval = 180
    private static let staleThreshold: TimeInterval = 45
    private static let manualDebounce: TimeInterval = 2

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

    init(startPolling: Bool = true, persistSettings: Bool = true) {
        self.persistSettings = persistSettings
        let settings = persistSettings ? Self.loadSettings() : AppSettings()
        let autostart = Self.checkAutostart()
        self.isAutostartEnabled = autostart

        if persistSettings, let snap = Self.loadSnapshot() {
            var p = snap
            p.displayMode = settings.displayMode
            p.autostart = autostart
            p.refreshing = false
            self.payload = p
        } else {
            var p = AppPayload.empty(displayMode: settings.displayMode)
            p.autostart = autostart
            self.payload = p
        }

        if startPolling {
            startBackgroundTimer()
            refreshAll(manual: false)
        }
    }

    deinit {
        pollTimer?.invalidate()
        doneResetTask?.cancel()
    }

    private func startBackgroundTimer() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAll(manual: false)
            }
        }
        if let t = pollTimer {
            RunLoop.main.add(t, forMode: .common)
        }
    }

    func onPopoverOpened() {
        if let last = lastFullRefresh, Date().timeIntervalSince(last) < Self.staleThreshold {
            refreshLocalStatsFast()
        } else {
            refreshAll(manual: false)
        }
    }

    func refreshAll(manual: Bool) {
        // Check in-flight lock BEFORE debounce so rapid clicks never fake early success.
        guard !isCollecting else { return }
        if manual {
            onManualActivity?()
            if let last = lastManualRefresh, Date().timeIntervalSince(last) < Self.manualDebounce {
                return
            }
            lastManualRefresh = Date()
        }
        isCollecting = true
        doneResetTask?.cancel()
        refreshState = .loading

        let coreURL = Self.resolveCoreBinaryURL()
        let runner = self.coreRunnerOverride

        Task.detached(priority: .utility) { [weak self] in
            let data = runner != nil ? runner!([]) : Self.runCoreProcess(binaryURL: coreURL, args: [])
            await MainActor.run { [weak self] in
                guard let self = self else { return }
                self.isCollecting = false
                guard let data = data else {
                    self.refreshState = .idle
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
                    self.lastFullRefresh = Date()
                    self.onUpdate?()
                    self.showDoneFeedback()
                } else {
                    self.refreshState = .idle
                }
            }
        }
    }

    func refreshLocalStatsFast() {
        guard !isCollecting else { return }
        let coreURL = Self.resolveCoreBinaryURL()
        let runner = self.coreRunnerOverride
        Task.detached(priority: .utility) { [weak self] in
            let args = ["--stats-only"]
            guard let data = (runner != nil ? runner!(args) : Self.runCoreProcess(binaryURL: coreURL, args: args)) else {
                return
            }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            guard let newStats = try? decoder.decode(LocalStats.self, from: data) else {
                return
            }
            await MainActor.run { [weak self] in
                guard let self = self else { return }
                self.payload.stats = newStats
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

    func setDisplayMode(_ mode: String) {
        guard payload.displayMode != mode else { return }
        payload.displayMode = mode
        if persistSettings {
            Self.saveSettings(AppSettings(displayMode: mode))
        }
        onUpdate?()
    }

    func toggleAutostart() {
        let target = !Self.checkAutostart()
        Self.applyAutostart(enabled: target)
        isAutostartEnabled = Self.checkAutostart()
        payload.autostart = isAutostartEnabled
        onUpdate?()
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
