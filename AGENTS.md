# QuotaBar — AGENTS.md

Lightweight native macOS menu bar AI quota & local token usage monitor built with **SwiftUI/AppKit (zero WebView)** and **Rust (`quotabar-core`, short-lived on-demand collector)**.

## Hard Rules (All Agents Must Follow)
1. **Zero physical mouse / focus hijacking**: Automated tests must NEVER call `CGEventPost`, `CGWarpMouseCursorPosition`, `cliclick`, or `NSApp.activate(ignoringOtherApps: true)`. All macOS UI E2E runs execute offscreen under `.accessory` mode via `QuotaBar --run-e2e`.
2. **Real `NSEvent` hit-tested clicks — NO ViewModel-only shortcuts**: Every interactive button in `PopoverView.swift` must carry `.e2eTarget(...)` and be verified in `E2EHarness.swift` via `panel.hitTest` + synthetic AppKit `NSEvent` (`mouseMoved` / `leftMouseDown` / `leftMouseUp`) dispatched to an offscreen `NonActivatingPanel` + `FirstMouseHostingView` so z-index inversions or overlay clipping are caught immediately.
3. **Less is More & Zero Unicode Emoji**: Keep UI crisp, quiet, and Yosemite-inspired; use custom vector `Shape`s or monochrome SF Symbols instead of emojis.
4. **Never commit secrets or local user paths**: No absolute home paths, OAuth tokens, API keys, or `.cargo/` config in git history.
5. **Release builds stay outside synced cloud folders**: Keep `CARGO_TARGET_DIR` and `/tmp/quotabar-release` outside cloud drives.

## Solidified E2E & Design Review Gate
Whenever modifying `swift-ui/*.swift` or `src/*.rs`:
1. Package & run the **3-shard Volcengine `ds-1214` E2E swarm** (details in `.agents/skills/quotabar-e2e-swarm/SKILL.md`):
   ```bash
   ./scripts/package_release.sh
   python3 ./scripts/run_e2e_swarm.py --out-dir /tmp/quotabar-e2e
   ```
2. Visually inspect the generated `@2x` Retina frames under `/tmp/quotabar-e2e/shard{1,2,3}/` until every case (`INT-001`..`INT-012`) passes real-click assertions and visual inspection.
3. For major UI, motion, or user-flow updates, run a read-only multimodal critique with `gpt-6.3-astra` against the verified screenshots and apply fixes, then re-run step 1 before releasing.
