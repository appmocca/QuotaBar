# QuotaBar

轻量、克制的 macOS 原生菜单栏 AI 配额与本机 Token 统计工具。

采用 **Swift 原生 UI（`AppKit` + `SwiftUI`，零 WebView）+ Rust 按需采集引擎（`quotabar-core`，用完即退）**：
- 应用体积仅 **~6 MB**
- 常驻物理内存（`Physical footprint`）仅 **~35 MB**，空闲 CPU **0.0%**
- `quotabar-core` 每次采集完立即退出，后台零常驻内存占用
- **零二次登录维护**：直接复用本机已有 CLI / SQLite / Keychain 活跃态

<p align="center">
  <img src="docs/preview-light.png" width="420" alt="QuotaBar Light Mode" />
  <img src="docs/preview-dark.png" width="420" alt="QuotaBar Dark Mode" />
</p>

## 一键安装 / 一键升级并刷新数据

支持 macOS 14+（Apple Silicon `arm64`）。首次安装与后续升级均执行同一条命令（自动校验 SHA-256、覆盖安装、立即刷新一次最新数据并后台静默启动）：

```bash
curl -fsSL https://raw.githubusercontent.com/appmocca/QuotaBar/main/install.sh | bash
```

## 核心特性

- **多平台订阅额度一览**：自动探测本机已安装的 **Antigravity**（`Gemini` / `Claude` 主账号）、**OpenAI Codex**、**OpenCode Go**、**火山方舟 Ark**、**阿里云百炼 Bailian**（未安装的平台自动隐藏，不报红错）。
- **时间进度刻度线 `|`**：直观对比窗口消耗百分比与时间流逝进度，点击任意行展开精确重置倒计时与明细。
- **本机 Agent 用量与近 7 日趋势**：本地聚合 `Antigravity`、`OpenCode`、`Codex` 日志（零网络请求、已修正 Codex 缓存 Token 不重复计入总量），支持展开分模型占比与 7 日悬停跟手柱状图。
- **菜单栏自由切换**：支持 **`自动 · 最紧迫`**、**`仅图标`**（异常或 `≥ 85%` 带提醒角标）或 **常驻指定 Agent**（实时显示百分比）。
- **活跃触发式静默自动升级**：
  - 应用运行后每 **1 小时**检查一次 GitHub 最新 Release——**仅在过去 1 小时内有点击查看状态栏时才会请求网络**；
  - 若 1 小时内没有任何点击，自动进入休眠不再 fetch，直到你下次点击状态栏后再重新开始 1 小时计时；
  - 发现新版本后后台静默下载、SHA-256 与签名校验，并在浮窗关闭状态下完成原子替换并静默重启（右键菜单也支持随时手动 `检查更新`）。

## 系统要求

- macOS 14.0+（Apple Silicon）
- 你需要监控哪个平台，本机保持对应 CLI 已安装并登录即可：
  - Antigravity：`agy login`
  - OpenAI Codex：`codex login`
  - OpenCode Go：`opencode auth login`
  - 火山方舟：`arkcli auth login`
  - 阿里云百炼：`bl auth login`

## 从源码构建

需要 Rust stable 与 Xcode Command Line Tools：

```bash
./scripts/bundle_app.sh
open -a /Applications/QuotaBar.app
```

打包 Release 压缩包（含 `.sha256`）：

```bash
./scripts/package_release.sh
```

推送形如 `v0.2.1` 的 tag 后，GitHub Actions 会自动编译、打包并发布新的 Release。

## E2E 自动化测试与截图验收

内置进程内零抢鼠标的 12 组交互 E2E 测试（`INT-001`..`INT-012`）与三分片并发蜂群脚本：

```bash
python3 ./scripts/run_e2e_swarm.py --out-dir /tmp/quotabar-e2e
```

## License

[MIT](LICENSE)
