# QuotaBar

轻量、克制的 macOS 原生菜单栏 AI 配额与本机 Token 统计工具。

采用 **Swift 原生 UI（`AppKit` + `SwiftUI`，零 WebView）+ Rust 按需采集引擎（`quotabar-core`，用完即退）**：
- 应用体积仅 **~8 MB**
- 常驻物理内存（`Physical footprint`）约 **35–42 MB**，空闲 CPU **0.0%**
- `quotabar-core` 每次采集完立即退出，后台零常驻内存占用
- **零二次登录维护**：直接复用本机已有 CLI / SQLite / Keychain 活跃态

更新记录见 [CHANGELOG.md](CHANGELOG.md)。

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
- **时间进度刻度线 `|` 与双视图切换**：悬停竖线即可查看此时基准、实际消耗及超速 / 充裕 / 均衡差值；支持在偏好设置中切换 **已用量 / 剩余量** 视图，点击任意行展开精确重置倒计时与明细。
- **本机用量按真实底层提供商拆分**：本地聚合 `Antigravity`、`OpenCode`（自动探测默认库及 Orca 托管多账号 `opencode.db`）、`Codex`（含归档去重与计数器重置处理）日志，零网络请求、已修正 Codex 缓存 Token 不重复计入总量。OpenCode 会结合 `opencode.json` 的 `provider.<id>.options.baseURL` 自动按域名归属至**阿里云百炼**、**火山方舟**、**本地模型**等；`Google AI` 自动并入 `Antigravity`；内置带时区签名原子校验的本地 SQLite 增量缓存（热刷新仅 **~74ms**）。
- **小时 / 天 / 月三视角 & 原位明细钻取**：点击趋势图左上标题循环切换 **`近 7 日 → 近 24 小时 → 近 6 个月`**（悬停浮现原生 `↕` 胶囊，自动记忆上次视角），点击右侧 `当日 / 周期总量` 一键切换 **`M ↔ B`** 单位（两侧始终一致）；点击任意小时 / 日期 / 月份柱子即可在上方表格原位钻取明细与模型分布，切换全程柱状图 `0.0pt` 零跳动，展开抽屉采用单时钟 60fps 高度裁剪动效。
- **克制的防风控刷新策略**：
  - 点开状态栏弹窗**不自动发请求**，秒开零打扰；
  - 后台默认 **15 分钟**静默刷新（偏好设置可选 `15分 / 30分 / 60分`，带 ±8% 随机抖动），并在系统休眠唤醒后按需补刷；
  - **90 秒安慰剂手动刷新**：无论上次是手动还是后台自动刷新，90 秒内手动点击均播放顺滑「加载 → 对勾」动效而不发出重复请求（若静默刷新正在进行中则直接复用该次请求）。
- **偏好设置与国际化**：右上角齿轮进入原位设置，支持订阅与 Agent 的排序/隐藏、预警阈值、静默刷新频率、开机自启，以及 **中文 / English / 跟随系统** 语言切换。
- **菜单栏自由切换**：支持 **`自动 · 最紧迫`**、**`仅图标`**（异常或达预警阈值时带提醒角标）或 **常驻指定 Agent**（实时显示百分比）。
- **活跃触发式静默自动升级**：
  - 应用运行后每 **1 小时**检查一次 GitHub 最新 Release——**仅在过去 1 小时内有点击查看状态栏时才会请求网络**；
  - 若 1 小时内没有任何点击，自动进入休眠不再 fetch，直到你下次点击状态栏后再重新开始 1 小时计时；
  - 发现新版本后后台静默下载、SHA-256 与签名校验，并在浮窗关闭状态下完成原子替换并静默重启（右键菜单或设置内也支持随时手动 `检查更新`）。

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

推送形如 `v0.3.3` 的 tag 后，GitHub Actions 会自动编译、打包并发布新的 Release。

## 测试与截图验收

Rust 单元测试：

```bash
CARGO_TARGET_DIR="$HOME/.cache/quotabar-target" cargo test
```

内置进程内零抢鼠标的 22 组交互 E2E 测试（`INT-001`..`INT-022`，73 帧静态截图 + `MOT-01`..`MOT-07` 共 7 段原生 60fps `.mp4` 录像与 `@2x` 分镜图）与 Volcengine `ds1214-flash` 三分片并发蜂群脚本：

```bash
python3 ./scripts/run_e2e_swarm.py --out-dir /tmp/quotabar-e2e
```

## License

[MIT](LICENSE)
