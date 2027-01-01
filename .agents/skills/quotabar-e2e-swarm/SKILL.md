---
name: quotabar-e2e-swarm
description: >-
  QuotaBar macOS 菜单栏应用固化 E2E 测试与 UI 终审闭环 SOP（火山 ds1214-flash 三分片并发蜂群执行真实 AppKit NSEvent 命中点击与几何不变量校验，覆盖全部按钮与交互路径 INT-001..INT-017 与 @2x 截图 → 主控逐图视觉核验 → gpt-6.3-astra 多模态 UI/动效/动线评审 → 修复回归）。
---

# QuotaBar 固化深度交互 E2E 蜂群规范（`ds1214-flash` × `gpt-6.3-astra`）

## 1. 红线原则
- **全部 E2E 固定使用火山 `ds1214-flash`（`agent-plan/deepseek-v4.1-flash-1214`）三分片并发蜂群执行**。
- **零物理鼠标抢占 + 零 ViewModel 作弊 + 零 `fittingSize` 作弊**：
  - 严禁调用 `CGEventPost`、`CGWarpMouseCursorPosition`、`cliclick` 或 `NSApp.activate(ignoringOtherApps: true)`。
  - 所有按钮必须绑定 `.e2eTarget(...)`，由 `E2EPanelHarness` 在离屏 `NonActivatingPanel` + `FirstMouseHostingView` 内通过真实 `panel.hitTest` + `NSEvent`（`mouseMoved` / `leftMouseDown` / `leftMouseUp`）派发点击与悬停，验证真实命中链路、遮挡层级与几何不变量。
  - **禁止**在 `E2EPanelHarness` 中轮询 `hostingView.fittingSize.height` 代为调整窗口高度；面板高度必须完全由 `PopoverView` 的 `onHeightChange` 回调驱动，与生产 `StatusBarController.updatePanelHeight` 一致。
  - **禁止**在 `capture()` 中回退渲染全新 `PopoverView`。
- **增量 E2E 规则**：基线已完成全量按钮/交互/路径覆盖与截图；后续每次新需求或缺陷修复必须同步补充对应 E2E 断言与 `@2x` 截图。
- **Codex 审阅持久化**：调用 `codex exec` 时禁止加 `--ephemeral`，确保 `~/.codex/sessions/` 正常落盘并被 QuotaBar 统计。

## 2. 三分片全量用例矩阵（`INT-001` ~ `INT-017`）
- **Shard 1**：默认 `auto` 亮/暗 + 圆角 mask alpha + `header.brand` `(14,14)` 锚定（`INT-001`）、真实点击顶栏胶囊 + 下拉菜单 **全部 8 个选项** + 剩余视图/掉登录文案 + 外部遮罩关闭（`INT-002`）、**全部 6 个行图钉**钉选/取消钉选（`INT-003`）、预警状态 + **全部 6 个 `quota.relogin.<id>`** 真实点击与 `reloginSupported: false` 隐藏验证（`INT-004`）、原生右键菜单项 + 4 级 `Escape` 优先级链 + `computeMenuBarSummary` 状态矩阵（`INT-016`）。
- **Shard 2**：刷新按钮 `idle -> loading -> done`、并发锁、2s 防抖、90s 冷却、静默失败恢复与 `30m` 默认迁移（`INT-005`）、**全部 6 个配额行**展开/收起 + 异常/空窗口展开 + 重置倒计时边界（`INT-006`）、1/2/3 窗口与竖线四态气泡（`used`/`remaining`、`±2/±3`、`0/98/100%` 夹紧、翻转、点击穿透，`INT-007`）、`AutoUpdater` 1 小时活跃状态机 + `SemVer` + 更新横幅（`INT-008`）、**100% 偏好设置按钮**真实点击与设置切换全过程 `header.brand` `0.0pt` 跳变检测（`INT-013`）、中英文切换与跟随系统语言联动（`INT-014`）、**离屏 60fps 动画录像 `MOT-03`（Ark 三窗口展开）、`MOT-04`（打开设置）、`MOT-05`（关闭设置）**（`INT-018`）。
- **Shard 3**：**全部 3 个活跃 Agent** 逐个展开截图与收起（`INT-009` / `INT-010`）、近 7 日 **全部 7 根柱体**点击/悬停/取消/锁选/`今日` 返回/空日/图表 `0.0pt` 静止校验（`INT-011`）、真实调用打包版 `quotabar-core` 端到端实时快照帧（`INT-012`）、多供应商拆分（`ark`/`bailian`/`local`/合并 `antigravity`/自定义 `oc_*`）中英暗色与设置联动（`INT-015`）、零用量静默提示（混合/单数/全空/空周）+ 5 行展开 3/6 模型零重叠回归 + 同时展开配额与模型 + `520pt` 矮屏真实滚动回归（`INT-017`）、**离屏 60fps 动画录像 `MOT-01`（Antigravity 5 模型展开）、`MOT-02`（收起）、`MOT-06`（80ms 途中反向切换）**，产出 `motion.mp4`、`filmstrip@2x.png` 与 `motion.json`（`INT-018`）。

## 3. 标准执行命令
```bash
# 1. 运行 Rust 单元测试
CARGO_TARGET_DIR="$HOME/.cache/quotabar-target" cargo test

# 2. 打包并运行火山 ds1214-flash 三分片并发 E2E 蜂群
./scripts/package_release.sh
python3 ./scripts/run_e2e_swarm.py --out-dir /tmp/quotabar-e2e

# 3. 主控逐图核验 shard{1,2,3}/*.png、manifest.json (missingTargets == []) 及 summary.json

# 4. 重大 UI/动效改动后执行 gpt-6.3-astra 多模态只读审阅（不加 --ephemeral）
codex exec --ignore-user-config -m gpt-6.3-astra -c 'model_reasoning_effort="xhigh"' \
  -s read-only -i <frame1.png> -i <frame2.png> ... -
```
