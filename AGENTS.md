# QuotaBar — AGENTS.md

Lightweight native macOS menu bar AI quota & local token usage monitor built with **SwiftUI/AppKit (zero WebView)** and **Rust (`quotabar-core`, short-lived on-demand collector)**.

## Hard Rules (All Agents Must Follow)
1. **Zero physical mouse / focus hijacking**: Automated tests must NEVER call `CGEventPost`, `CGWarpMouseCursorPosition`, `cliclick`, or `NSApp.activate(ignoringOtherApps: true)`. All macOS UI E2E runs execute offscreen under `.accessory` mode via `QuotaBar --run-e2e`.
2. **Real `NSEvent` hit-tested clicks & hovers — NO ViewModel-only shortcuts**: Every interactive button in `PopoverView.swift` / `SettingsView.swift` must carry `.e2eTarget(...)` and be verified in `E2EHarness.swift` via `panel.hitTest` + synthetic AppKit `NSEvent` (`mouseMoved` / `leftMouseDown` / `leftMouseUp`) dispatched to an offscreen `NonActivatingPanel` + `FirstMouseHostingView` so z-index inversions, overlay clipping, or hover regressions are caught immediately.
3. **No `fittingSize` cheat in E2E harness**: `E2EPanelHarness` must resize its panel **strictly** via `PopoverView`'s `onHeightChange` callback (matching `StatusBarController.updatePanelHeight`), never by polling `hostingView.fittingSize.height`, and must never replace a failed live bitmap capture with a fresh `PopoverView` render.
4. **All E2E tests MUST use Volcengine `ds1214-flash` (`deepseek-v4.1-flash-1214`)**: Run the 3-shard concurrent E2E swarm powered by `agent-plan/deepseek-v4.1-flash-1214` (`python3 ./scripts/run_e2e_swarm.py --out-dir /tmp/quotabar-e2e`).
5. **Full-Coverage Baseline + Incremental E2E Rule (including Motion/Video `INT-018`)**: All existing buttons, interactions, geometry invariants (`0px` pixel brand icon drift, `0.0pt` collapsed chart delta, zero row/drawer/divider/chart overlap), and 60fps offscreen MP4/filmstrip motion regressions (`MOT-01`..`MOT-06`) are covered across `INT-001`..`INT-018`. Every future feature or bugfix MUST add corresponding E2E assertions and `@2x` screenshots (plus motion recording for animated transitions) before shipping.
6. **Persistent Codex Review Sessions (NO `--ephemeral`)**: When invoking `codex exec` for `gpt-6.3-astra` reviews, do NOT pass `--ephemeral`, so Codex session rollouts persist under `~/.codex/sessions/` and are tracked accurately by QuotaBar.
7. **Less is More & Zero Unicode Emoji**: Keep UI crisp, quiet, and Yosemite-inspired; use custom vector `Shape`s or monochrome SF Symbols instead of emojis.
8. **Never commit secrets or local user paths**: No absolute home paths, OAuth tokens, API keys, or `.cargo/` config in git history.
9. **Release builds stay outside synced cloud folders**: Keep `CARGO_TARGET_DIR` and `/tmp/quotabar-release` outside cloud drives.

## Solidified E2E & Design Review Gate
Whenever modifying `swift-ui/*.swift` or `src/*.rs`:
1. Run Rust unit tests:
   ```bash
   CARGO_TARGET_DIR="$HOME/.cache/quotabar-target" cargo test
   ```
2. Package & run the **3-shard Volcengine `ds1214-flash` (`deepseek-v4.1-flash-1214`) E2E swarm** (details in `.agents/skills/quotabar-e2e-swarm/SKILL.md`):
   ```bash
   ./scripts/package_release.sh
   python3 ./scripts/run_e2e_swarm.py --out-dir /tmp/quotabar-e2e
   ```
3. Visually inspect the generated `@2x` Retina frames under `/tmp/quotabar-e2e/shard{1,2,3}/` and confirm every case (`INT-001`..`INT-017`) passes assertions, layout invariants, contrast, and `missingTargets == []`.
4. For major UI, motion, or user-flow updates, run a read-only multimodal critique with `gpt-6.3-astra` (without `--ephemeral`) against the verified screenshots and apply fixes, then re-run step 2 before releasing.
