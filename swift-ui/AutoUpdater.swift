import AppKit
import CryptoKit
import Foundation

struct GitHubRelease: Decodable {
    let tagName: String
    let htmlUrl: String
    let assets: [GitHubAsset]

    struct GitHubAsset: Decodable {
        let name: String
        let browserDownloadUrl: String
    }
}

struct SemVer: Comparable {
    let major: Int
    let minor: Int
    let patch: Int

    init?(_ raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        // Strip prerelease/build suffixes if any
        if let cut = s.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            s = String(s[..<cut])
        }
        let parts = s.split(separator: ".").compactMap { Int($0) }
        guard !parts.isEmpty else { return nil }
        self.major = parts[0]
        self.minor = parts.count > 1 ? parts[1] : 0
        self.patch = parts.count > 2 ? parts[2] : 0
    }

    static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

@MainActor
final class AutoUpdater {
    nonisolated static let repoSlug = "appmocca/QuotaBar"
    nonisolated static let latestReleaseURL = URL(string: "https://api.github.com/repos/\(repoSlug)/releases/latest")!
    nonisolated static let zipAssetName = "QuotaBar-macos-arm64.zip"
    nonisolated static let shaAssetName = "QuotaBar-macos-arm64.zip.sha256"
    static let checkInterval: TimeInterval = 3600 // 1 hour

    var isPopoverVisible: () -> Bool = { false }
    var onStatusNote: ((String?) -> Void)?

    private var hasActiveClickInWindow = true
    private var isDormant = false
    private var isChecking = false
    private var hourlyTimer: Timer?

    private var stagedDirURL: URL?
    private var stagedAppURL: URL?
    private var noteClearTask: Task<Void, Never>?

    private func showTransientNote(_ text: String, autoClearSec: Double = 3.5) {
        noteClearTask?.cancel()
        onStatusNote?(text)
        noteClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(autoClearSec * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if self?.stagedAppURL == nil {
                self?.onStatusNote?(nil)
            }
        }
    }

    var currentVersionString: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.2.1"
    }

    init() {
        scheduleHourlyTimer()
    }

    deinit {
        hourlyTimer?.invalidate()
    }

    /// Called whenever the user clicks the status bar icon or triggers a manual refresh.
    func recordUserActivity() {
        hasActiveClickInWindow = true
        if isDormant {
            isDormant = false
            scheduleHourlyTimer()
        }
    }

    private func scheduleHourlyTimer() {
        hourlyTimer?.invalidate()
        hourlyTimer = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onHourlyTimerFired()
            }
        }
        if let t = hourlyTimer {
            RunLoop.main.add(t, forMode: .common)
        }
    }

    var debugHasActiveClick: Bool { hasActiveClickInWindow }
    var debugIsDormant: Bool { isDormant }

    /// Deterministic test hook for verifying the activity-gated 1h timer without hitting GitHub.
    func simulateHourlyTickForTest() -> Bool {
        if hasActiveClickInWindow {
            hasActiveClickInWindow = false
            scheduleHourlyTimer()
            return true
        } else {
            hourlyTimer?.invalidate()
            hourlyTimer = nil
            isDormant = true
            return false
        }
    }

    private func onHourlyTimerFired() {
        if hasActiveClickInWindow {
            hasActiveClickInWindow = false
            scheduleHourlyTimer()
            checkForUpdates(manual: false)
        } else {
            // User was inactive during the entire past hour — go dormant until next click.
            hourlyTimer?.invalidate()
            hourlyTimer = nil
            isDormant = true
        }
    }

    /// Called when the popover closes so a staged update applies cleanly without interrupting the user.
    func installStagedUpdateIfReady() {
        guard !isPopoverVisible(),
              let stageDir = stagedDirURL,
              let stagedApp = stagedAppURL else {
            return
        }
        stagedDirURL = nil
        stagedAppURL = nil
        launchAtomicSwapAndRestart(stageDir: stageDir, stagedApp: stagedApp)
    }

    func checkForUpdates(manual: Bool) {
        if manual {
            recordUserActivity()
        }
        guard !isChecking else { return }
        guard stagedAppURL == nil else {
            if !isPopoverVisible() {
                installStagedUpdateIfReady()
            } else if manual {
                onStatusNote?("新版本已就绪，关闭浮窗后更新并重启")
            }
            return
        }

        isChecking = true
        let currentStr = currentVersionString

        Task.detached(priority: .utility) { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    self?.isChecking = false
                }
            }

            let release: GitHubRelease
            do {
                release = try await Self.fetchLatestRelease(userAgentVersion: currentStr)
            } catch {
                if manual {
                    await MainActor.run { [weak self] in
                        self?.showTransientNote("检查更新失败：\(error.localizedDescription)")
                    }
                }
                return
            }

            guard let currentVer = SemVer(currentStr),
                  let remoteVer = SemVer(release.tagName) else {
                if manual {
                    await MainActor.run { [weak self] in
                        self?.showTransientNote("无法解析版本号：\(release.tagName)")
                    }
                }
                return
            }

            guard remoteVer > currentVer else {
                if manual {
                    await MainActor.run { [weak self] in
                        self?.showTransientNote("已是最新版本（v\(currentStr)）")
                    }
                }
                return
            }

            guard let zipAsset = release.assets.first(where: { $0.name == Self.zipAssetName }),
                  let zipURL = URL(string: zipAsset.browserDownloadUrl) else {
                if manual {
                    await MainActor.run { [weak self] in
                        self?.showTransientNote("未在 \(release.tagName) 找到安装包")
                    }
                }
                return
            }

            let shaURL = release.assets
                .first(where: { $0.name == Self.shaAssetName })
                .flatMap { URL(string: $0.browserDownloadUrl) }

            do {
                let (stageDir, stagedApp) = try await Self.downloadVerifyAndExtract(zipURL: zipURL, shaURL: shaURL)
                await MainActor.run { [weak self] in
                    guard let self = self else {
                        try? FileManager.default.removeItem(at: stageDir)
                        return
                    }
                    self.noteClearTask?.cancel()
                    self.stagedDirURL = stageDir
                    self.stagedAppURL = stagedApp
                    if self.isPopoverVisible() {
                        self.onStatusNote?("\(release.tagName) 已就绪，关闭浮窗后更新并重启")
                    } else {
                        self.installStagedUpdateIfReady()
                    }
                }
            } catch {
                if manual {
                    await MainActor.run { [weak self] in
                        self?.showTransientNote("自动升级失败：\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    nonisolated static func fetchLatestRelease(userAgentVersion: String) async throws -> GitHubRelease {
        var req = URLRequest(url: latestReleaseURL, timeoutInterval: 15)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("QuotaBar/\(userAgentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "QuotaBarUpdater", code: code, userInfo: [
                NSLocalizedDescriptionKey: "GitHub API 返回异常状态码 HTTP \(code)"
            ])
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(GitHubRelease.self, from: data)
    }

    nonisolated private static func downloadVerifyAndExtract(zipURL: URL, shaURL: URL?) async throws -> (URL, URL) {
        let fm = FileManager.default
        let stageDir = fm.temporaryDirectory.appendingPathComponent("quotabar-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)

        var cleanupOnError = true
        defer {
            if cleanupOnError {
                try? fm.removeItem(at: stageDir)
            }
        }

        let (tmpZip, zipResp) = try await URLSession.shared.download(from: zipURL)
        guard let http = zipResp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "QuotaBarUpdater", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "下载更新包失败"
            ])
        }
        let localZip = stageDir.appendingPathComponent(zipAssetName)
        try fm.moveItem(at: tmpZip, to: localZip)

        if let shaURL = shaURL {
            let (shaData, shaResp) = try await URLSession.shared.data(from: shaURL)
            if let shttp = shaResp as? HTTPURLResponse, (200..<300).contains(shttp.statusCode),
               let shaText = String(data: shaData, encoding: .utf8) {
                let expected = shaText
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(whereSeparator: { $0.isWhitespace })
                    .first
                    .map(String.init)?
                    .lowercased()
                if let expected = expected, expected.count == 64 {
                    let zipBytes = try Data(contentsOf: localZip)
                    let digest = SHA256.hash(data: zipBytes)
                    let actual = digest.map { String(format: "%02x", $0) }.joined()
                    guard actual == expected else {
                        throw NSError(domain: "QuotaBarUpdater", code: -2, userInfo: [
                            NSLocalizedDescriptionKey: "更新包 SHA-256 校验不匹配，已中止安装"
                        ])
                    }
                }
            }
        }

        let extractDir = stageDir.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

        guard runTool("/usr/bin/ditto", ["-x", "-k", localZip.path, extractDir.path]) == 0 else {
            throw NSError(domain: "QuotaBarUpdater", code: -3, userInfo: [
                NSLocalizedDescriptionKey: "解压更新包失败"
            ])
        }

        let stagedApp = extractDir.appendingPathComponent("QuotaBar.app", isDirectory: true)
        let uiBin = stagedApp.appendingPathComponent("Contents/MacOS/QuotaBar")
        let coreBin = stagedApp.appendingPathComponent("Contents/MacOS/quotabar-core")
        guard fm.isExecutableFile(atPath: uiBin.path),
              fm.isExecutableFile(atPath: coreBin.path) else {
            throw NSError(domain: "QuotaBarUpdater", code: -4, userInfo: [
                NSLocalizedDescriptionKey: "更新包缺少可执行文件"
            ])
        }

        _ = runTool("/usr/bin/xattr", ["-cr", stagedApp.path])

        guard runTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", stagedApp.path]) == 0 else {
            throw NSError(domain: "QuotaBarUpdater", code: -5, userInfo: [
                NSLocalizedDescriptionKey: "更新包签名校验未通过"
            ])
        }

        cleanupOnError = false
        return (stageDir, stagedApp)
    }

    nonisolated private static func runTool(_ path: String, _ args: [String]) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            return -1
        }
    }

    private func launchAtomicSwapAndRestart(stageDir: URL, stagedApp: URL) {
        let targetApp = Bundle.main.bundleURL.standardizedFileURL
        guard targetApp.pathExtension == "app" else {
            try? FileManager.default.removeItem(at: stageDir)
            return
        }

        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        PID="$1"; TARGET="$2"; STAGED="$3"; STAGE_DIR="$4"
        i=0
        while kill -0 "$PID" 2>/dev/null && [ $i -lt 50 ]; do
          sleep 0.1
          i=$((i + 1))
        done
        BAK="${TARGET}.bak.$$"
        rm -rf "$BAK"
        if mv "$TARGET" "$BAK"; then
          if mv "$STAGED" "$TARGET"; then
            rm -rf "$BAK" "$STAGE_DIR"
            /usr/bin/open -g -a "$TARGET"
          else
            mv "$BAK" "$TARGET"
            rm -rf "$STAGE_DIR"
          fi
        else
          rm -rf "$STAGE_DIR"
        fi
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script, "quotabar-swap", "\(pid)", targetApp.path, stagedApp.path, stageDir.path]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            NSApp.terminate(nil)
        } catch {
            try? FileManager.default.removeItem(at: stageDir)
            onStatusNote?(nil)
        }
    }

    /// CLI self-test helper: `--check-update-dry-run [--current-version X.Y.Z]`
    nonisolated static func dryRunCheck(currentVersionOverride: String?) async -> Int32 {
        let current = currentVersionOverride
            ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
            ?? "0.2.1"
        do {
            let rel = try await fetchLatestRelease(userAgentVersion: current)
            guard let curVer = SemVer(current), let remVer = SemVer(rel.tagName) else {
                fputs("ERROR: invalid semver current=\(current) remote=\(rel.tagName)\n", stderr)
                return 1
            }
            let hasUpdate = remVer > curVer
            let zipAsset = rel.assets.first(where: { $0.name == zipAssetName })
            let shaAsset = rel.assets.first(where: { $0.name == shaAssetName })
            print("current=\(current) latest=\(rel.tagName) update_available=\(hasUpdate)")
            print("zip_asset=\(zipAsset?.browserDownloadUrl ?? "missing")")
            print("sha_asset=\(shaAsset?.browserDownloadUrl ?? "missing")")
            return 0
        } catch {
            fputs("ERROR: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }
}
