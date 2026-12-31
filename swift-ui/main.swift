import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: QuotaStore?
    private var updater: AutoUpdater?
    private var controller: StatusBarController?

    @MainActor
    func applicationDidFinishLaunching(_ notification: Notification) {
        let store = QuotaStore(startPolling: true)
        let updater = AutoUpdater()
        let controller = StatusBarController(store: store, updater: updater)
        self.store = store
        self.updater = updater
        self.controller = controller
    }
}

@MainActor
private func renderPreviewPNGs(lightPath: String, darkPath: String, loadingPath: String?) {
    if QuotaStore.loadSnapshot() == nil {
        let core = QuotaStore.resolveCoreBinaryURL()
        _ = QuotaStore.runCoreProcess(binaryURL: core, args: [])
    }

    let store = QuotaStore(startPolling: false)
    store.payload.displayMode = "pin:agy_gemini"

    func save(scheme: ColorScheme, state: RefreshVisualState, to path: String) {
        store.refreshState = state
        let bg = scheme == .dark
            ? LinearGradient(
                colors: [Color(red: 0.14, green: 0.15, blue: 0.22), Color(red: 0.08, green: 0.08, blue: 0.11)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            : LinearGradient(
                colors: [Color(red: 0.87, green: 0.90, blue: 0.96), Color(red: 0.94, green: 0.92, blue: 0.95)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

        let view = PopoverView(store: store)
            .padding(20)
            .background(bg)
            .environment(\.colorScheme, scheme)

        let renderer = ImageRenderer(content: view)
        renderer.scale = 2.0
        guard let nsImage = renderer.nsImage,
              let tiff = nsImage.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            fputs("ERROR: failed to render \(path)\n", stderr)
            exit(1)
        }
        try? png.write(to: URL(fileURLWithPath: path))
    }

    save(scheme: .light, state: .idle, to: lightPath)
    save(scheme: .dark, state: .idle, to: darkPath)
    if let loadingPath = loadingPath {
        save(scheme: .light, state: .loading, to: loadingPath)
    }
}

@main
enum QuotaBarEntry {
    @MainActor
    static func main() {
        let args = CommandLine.arguments

        if args.contains("--check-update-dry-run") {
            var overrideVer: String? = nil
            if let idx = args.firstIndex(of: "--current-version"), args.count > idx + 1 {
                overrideVer = args[idx + 1]
            }
            let sem = DispatchSemaphore(value: 0)
            var exitCode: Int32 = 1
            Task.detached {
                exitCode = await AutoUpdater.dryRunCheck(currentVersionOverride: overrideVer)
                sem.signal()
            }
            sem.wait()
            exit(exitCode)
        }

        if args.contains("--run-e2e") {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            var shard = "all"
            if let idx = args.firstIndex(of: "--shard"), args.count > idx + 1 {
                shard = args[idx + 1]
            }
            var outDir = "/tmp/quotabar-e2e"
            if let idx = args.firstIndex(of: "--out-dir"), args.count > idx + 1 {
                outDir = args[idx + 1]
            }
            let code = E2EHarness.run(shard: shard, outDir: outDir)
            exit(code)
        }

        if let idx = args.firstIndex(of: "--render-preview"), args.count > idx + 2 {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let loadingPath = args.count > idx + 3 ? args[idx + 3] : nil
            renderPreviewPNGs(lightPath: args[idx + 1], darkPath: args[idx + 2], loadingPath: loadingPath)
            return
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
