# QuotaBar — AGENTS.md

Lightweight native macOS menu bar AI quota & local token usage monitor built with **SwiftUI/AppKit (zero WebView)** and **Rust (`quotabar-core`, short-lived on-demand collector)**.

## Hard Rules (All Agents Must Follow)
1. **Zero physical mouse / focus hijacking**: Automated tests must NEVER call `CGEventPost`, `CGWarpMouseCursorPosition`, `cliclick`, or `NSApp.activate(ignoringOtherApps: true)`. All macOS UI E2E runs run in-process under `.prohibited` / `.accessory` mode via `QuotaBar --run-e2e`.
2. **Less is More & Zero Unicode Emoji**: Keep UI crisp, quiet, and Yosemite-inspired; use custom vector `Shape`s or monochrome SF Symbols instead of emojis.
3. **Never commit secrets or local user paths**: No absolute home paths, OAuth tokens, API keys, or `.cargo/` config in git history.
4. **Release builds stay outside synced cloud folders**: Keep `CARGO_TARGET_DIR` and `/tmp/quotabar-release` outside cloud drives.

## Solidified E2E & Design Review Gate
Whenever modifying `swift-ui/*.swift` or `src/*.rs`:
1. Build & run the **3-shard Volcengine `ds-1214` E2E swarm** (details in `.agents/skills/quotabar-e2e-swarm/SKILL.md`):
   ```bash
   ./scripts/bundle_app.sh
   python3 ./scripts/run_e2e_swarm.py --out-dir /tmp/quotabar-e2e
   ```
2. Visually inspect the generated `@2x` Retina frames under `/tmp/quotabar-e2e/shard{1,2,3}/` until every case (`INT-001`..`INT-012`) passes assertions and visual inspection.
3. For major UI, motion, or user-flow updates, run a read-only multimodal critique with `gpt-6.3-astra` against the verified screenshots and apply fixes, then re-run step 1 before releasing.
