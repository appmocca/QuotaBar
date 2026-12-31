---
name: quotabar-e2e-swarm
description: >-
  QuotaBar macOS 菜单栏应用固化 E2E 测试与 UI 终审闭环 SOP（火山 ds-1214 三分片并发蜂群执行 INT-001..INT-012 进程内交互与 @2x 截图 → 主控逐图视觉核验 → gpt-6.3-astra 多模态 UI/动效/动线评审 → 修复回归）。
---

# QuotaBar 固化深度交互 E2E 蜂群规范（`ds-1214` × `gpt-6.3-astra`）

## 1. 红线原则
- **零物理鼠标抢占**：全部 macOS UI 交互通过 `QuotaBar --run-e2e --shard <1|2|3|all> --out-dir <dir>` 在进程内驱动 `PopoverUIState`、`QuotaStore`、`AutoUpdater` 与 `StatusBarController.computeMenuBarSummary`，严禁调用 `CGEventPost`、`cliclick` 或抢夺前台焦点。
- **确定性合成截图**：每帧由顶部仿真 macOS 菜单栏条（真实 `makeTrayIcon` + 实时顶栏文字）与完整 `PopoverView` 合成 `@2x` Retina PNG，附带 `NSHostingView.fittingSize` 高度断言与 14×14 像素网格对比度检测。

## 2. 三分片用例矩阵（`INT-001` ~ `INT-012`）
- **Shard 1**：默认 `auto` 亮/暗（`INT-001`）、顶栏下拉菜单开合与 `仅图标` 切换（`INT-002`）、行图钉悬停显现与常驻钉选联动（`INT-003`）、琥珀/珊瑚红预警 + 提醒角标圆点 + 掉登录 `重登` CTA（`INT-004`）。
- **Shard 2**：刷新按钮三态形变 `idle/loading/done`（`INT-005`）、配额行互斥手风琴展开高度增长验证（`INT-006`）、1/2/3 窗口混合排版与极端刻度线（`INT-007`）、`AutoUpdater` 活跃触发 1 小时休眠状态机 + 更新就绪横幅（`INT-008`）。
- **Shard 3**：`Antigravity` 分模型展开亮/暗（`INT-009`）、三 Agent 全满载与 `1.8x` 高速率排版（`INT-010`）、近 7 日悬停滑块联动与恢复 `今日`（`INT-011`）、真实 `quotabar-core` 端到端实时快照帧（`INT-012`）。

## 3. 标准执行命令
```bash
# 1. 运行火山 ds-1214 三分片并发 E2E 蜂群
python3 ./scripts/run_e2e_swarm.py --out-dir /tmp/quotabar-e2e

# 2. 主控逐图核验 shard{1,2,3}/*.png 及 summary.json

# 3. 重大 UI/动效改动后执行 gpt-6.3-astra 多模态只读审阅
codex exec --ignore-user-config -m gpt-6.3-astra -c 'model_reasoning_effort="xhigh"' \
  -s read-only --ephemeral -i <frame1.png> -i <frame2.png> ... "<review prompt>"
```
