---
name: quotabar-e2e-swarm
description: >-
  QuotaBar macOS 菜单栏应用固化 E2E 测试与 UI 终审闭环 SOP（火山 ds-1214 三分片并发蜂群执行真实 AppKit NSEvent 命中点击覆盖全部按钮 INT-001..INT-012 与 @2x 截图 → 主控逐图视觉核验 → gpt-6.3-astra 多模态 UI/动效/动线评审 → 修复回归）。
---

# QuotaBar 固化深度交互 E2E 蜂群规范（`ds-1214` × `gpt-6.3-astra`）

## 1. 红线原则
- **零物理鼠标抢占 + 零 ViewModel 作弊**：
  - 严禁调用 `CGEventPost`、`CGWarpMouseCursorPosition`、`cliclick` 或 `NSApp.activate(ignoringOtherApps: true)`。
  - **严禁**仅靠直接调用 `PopoverUIState` 方法冒充按钮点击！所有按钮必须绑定 `.e2eTarget(...)`，并由 `E2EPanelHarness` 在离屏 `NonActivatingPanel` + `FirstMouseHostingView` 内通过真实 `panel.hitTest` + `NSEvent`（`mouseMoved` / `leftMouseDown` / `leftMouseUp`）派发点击，验证真实命中链路与遮挡层级（z-index / overlay clipping）。
- **所见即所点截图**：主帧直接从离屏 `FirstMouseHostingView.bitmapImageRepForCachingDisplay` 栅格化并与顶部仿真 macOS 菜单栏条合成 `@2x` Retina PNG，附带 `fittingSize` 高度断言与 14×14 像素网格对比度检测。

## 2. 三分片全按钮用例矩阵（`INT-001` ~ `INT-012`）
- **Shard 1**：默认 `auto` 亮/暗 + 圆角 mask alpha 断言（`INT-001`）、真实点击顶栏切换胶囊 + 下拉菜单 **全部 8 个选项**（`仅图标` / `自动 · 最紧迫` / 6 个 `常驻指定 Agent`）+ 外部遮罩点击关闭（`INT-002`）、**全部 6 个行图钉按钮**钉选/取消钉选（`INT-003`）、预警状态 + 真实点击掉登录 `重登` CTA（`INT-004`）。
- **Shard 2**：真实点击右上角刷新按钮验证 `idle -> loading -> done` 三态（`INT-005`）、真实点击 **全部 6 个配额行展开按钮**互斥切换与收起（`INT-006`）、1/2/3 窗口混合排版 + 竖线基准三态悬停气泡（少用/超速/均衡）与边缘夹紧及点击穿透展开验证（`INT-007`）、`AutoUpdater` 活跃触发 1 小时休眠状态机 + 更新就绪提示（`INT-008`）、英文切换与跟随系统语言联动验证（`INT-014`）。
- **Shard 3**：真实点击 **全部 3 个活跃 Agent 分模型展开按钮**（`INT-009` / `INT-010`）、近 7 日全部 7 根柱体 `.e2eTarget` 几何与悬停滑块（`INT-011`）、真实 `quotabar-core` 端到端实时快照帧（`INT-012`）、原位偏好设置全按钮真实点击（亮/暗、已用量/未用量视图切换、预警阈值/刷新频率、订阅额度与本地统计 Agent 排序与隐藏、开机自启、检查更新、剩余视图气泡与恢复默认，`INT-013`）。

## 3. 标准执行命令
```bash
# 1. 打包并运行火山 ds-1214 三分片并发 E2E 蜂群
./scripts/package_release.sh
python3 ./scripts/run_e2e_swarm.py --out-dir /tmp/quotabar-e2e

# 2. 主控逐图核验 shard{1,2,3}/*.png 及 summary.json

# 3. 重大 UI/动效改动后执行 gpt-6.3-astra 多模态只读审阅
codex exec --ignore-user-config -m gpt-6.3-astra -c 'model_reasoning_effort="xhigh"' \
  -s read-only --ephemeral -i <frame1.png> -i <frame2.png> ... -
```
