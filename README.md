<p align="center">
  <img src="docs/icon.png" width="112" height="112" alt="FlightRunner Icon" />
</p>

<h1 align="center">FlightRunner</h1>

<p align="center">
  macOS 14+ 原生桌面常驻机票监控与低价捡漏看板
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14.0%2B-000000?logo=apple&logoColor=white" alt="macOS 14.0+" />
  <img src="https://img.shields.io/badge/UI-SwiftUI%20%2B%20AppKit-F05138?logo=swift&logoColor=white" alt="SwiftUI + AppKit" />
  <img src="https://img.shields.io/badge/Engine-Python%203%20%2B%20SQLite-3776AB?logo=python&logoColor=white" alt="Python 3 + SQLite" />
  <img src="https://img.shields.io/badge/License-MIT-22C55E" alt="MIT License" />
</p>

**FlightRunner** 是一款专为 macOS（macOS 14+）打造的原生桌面常驻机票监控与低价捡漏看板应用。采用 **SwiftUI / AppKit 原生前端 + Python 轻量级无浏览器抓取引擎 + SQLite 历史趋势分析** 架构，以无边框毛玻璃浮窗常驻桌面层并常驻系统菜单栏，帮助你同时追踪多个出发地的「随时出发最低价」「固定日期精准比价」与「同期羊毛捡漏」，点击即可直达对应平台订票。

### 界面预览

<p align="center">
  <img src="docs/preview-card.png" width="92%" alt="FlightRunner 三列桌面机票监控看板预览" />
</p>

<details>
<summary>点击查看「设置中心 · 外观与个性」预览</summary>
<p align="center">
  <img src="docs/preview-settings.png" width="76%" alt="FlightRunner 设置中心外观预览" />
</p>
</details>

---

## 目录

- [核心功能](#核心功能)
- [系统架构](#系统架构)
- [环境要求](#环境要求)
- [快速开始](#快速开始)
- [桌面交互与个性化外观](#桌面交互与个性化外观)
- [多数据源策略与价格分析机制](#多数据源策略与价格分析机制)
- [命令行（CLI）管理指南](#命令行cli管理指南)
- [配置与数据存储](#配置与数据存储)
- [可选增强：配置飞猪 FlyAI API Key](#可选增强配置飞猪-flyai-api-key)
- [项目目录结构](#项目目录结构)
- [常见问题与排查](#常见问题与排查)
- [卸载](#卸载)
- [开源协议与免责声明](#开源协议与免责声明)

---

## 核心功能

### 1. 三列并排机票监控看板（按出发地独立分组）

| 栏目 | 说明 | 核心能力 |
| :--- | :--- | :--- |
| **✨ 随时出发（Explore）** | 发现未来 `7 / 14 / 30 / 60` 天内目标城市的最低票价 | 支持**往返**（停留预设 `2-4` / `3-5` / `3-7` / `5-10` 天）与**单程**切换；冷门航线无往返日历缓存时自动采用去程+返程单程拼价并标注「拼价」；默认每 `4h` 自动更新（可调 `3h / 4h / 6h`）。 |
| **📅 固定日期（Fixed）** | 精准盯防指定去程/返程日期的实时航班报价 | 支持**往返 / 单程**、**仅直飞过滤**、**指定航班号重点追踪**与**智能防绕路飞行时长过滤**；多数据源并行比价并在悬停提示中展示各平台对比；一键清理过期航线；默认每 `1.5h` 自动更新（可调 `1h / 1.5h / 2h`）。 |
| **🔥 同期羊毛（Bargains）** | 自动对齐「固定日期」的出行窗口，扫描全网同期低价目的地 | 支持切换扫描范围（`仅境外/港澳台` / `国内+境外全部` / `仅国内`）；采用「绝对白菜价上限 + 相对 180 天均价暴跌」双重口径识别，标出 **🔥神价 / 📉暴跌 / 💰白菜价**；可选飞猪 FlyAI / Google Flights 二次实时核验；支持点右侧 `+` 一键加入「固定日期」正式追踪。 |

### 2. 多出发地并行比价 & 免疫 VPN 漂移定位

- **多出发地对比**：支持同时勾选多个出发城市（例如 `深圳 + 香港 + 广州` 或全球任意城市），每个出发地在卡片中独立成组展示；同一航线多出发地有有效报价时自动高亮最低价出发地 **「最省」** 标签。
- **三级定位优先级**：`手动锁定城市（支持多选）` > `macOS CoreLocation（Wi-Fi 硬件定位，不受 VPN/代理影响）` > `IP 估算兜底`（`ip-api.com` / `ipinfo.io`）。
- **精准机场归一化与跨境防护**：内置 **580 个机场 / 530 个全球城市**（120 国内 + 410 国际）坐标库，自动完成一城多机场归一化（如 `PVG/SHA → SHA`、`NRT/HND → TYO`、`KIX/ITM → OSA`）；在中国大陆境内自动屏蔽跨境机场，避免深圳等地误匹配为香港机场，并优先选取 65km 内的枢纽机场。
- **全球城市混合搜索**：支持中文、繁体转简体、英文、全拼、拼音首字母、国家名、别名与 3 位 IATA 三字码即时检索；本地未命中时自动防抖联网补全（携程国际 POI 为主，去哪儿兜底），选中后自动持久化到 `~/.flight-widget/custom_cities.json` 供前端与引擎共享。

### 3. 历史趋势分析、分账防抖与系统通知

- **五级历史周期「好价」判定**：自动结合本机 90 天同源历史、携程 180 天跨月季节基线（24h 缓存）与 Google Flights 典型价格区间，判断当前价格属于「历史好价（绿）」还是「偏高（红）」，并绘制迷你趋势折线图（Sparkline）。
- **分源分账防抖（Anti-Jitter Source Ledger）**：按供应商（`flyai` / `google` / `ctrip` / `ctrip_ow_pair` / `csair`）严格分账统计涨跌幅、7d/30d 均价与 30 天新低，消除多数据源切换带来的虚假降价波动。
- **原生 macOS 降价通知 & 缓存防误报**：跌破心理价位（`💰破阈`）或创 30 天新低（`🔥30天新低`，要求至少 3 个自然日存在波动样本）时推送 macOS 通知中心提醒（默认 12 小时冷却去重）；接口异常或限流时保留上次有效报价并标注 `旧价 HH:MM`，绝不误报。
- **零抓取原地调整阈值**：在设置页点击任意航线的心理价位胶囊即可原地修改或清除，前端无损同步更新本地快照，立即生效无需重新抓网。

### 4. 省电调度与零轮询热更新

- **双通道自动刷新**：同时支持应用内定时调度、休眠唤醒自动重定位与补抓，以及 macOS `launchd` 后台独立定时任务。
- **TCC-Safe 运行时镜像**：安装 `launchd` 服务时自动同步脚本与依赖至 `~/.flight-widget/runtime/`，避开 macOS TCC 对 `~/Desktop` 目录的后台访问限制。
- **省电与并发保护**：定时脚本在 macOS 开启「低电量模式」或断网时自动跳过；跨进程 `flock` 文件锁防止定时任务、应用内刷新与 CLI 调用产生并发冲突；前端通过 `DispatchSourceFileSystemObject` 零轮询监听数据目录变更，配置与快照秒级热更新。

---

## 系统架构

```mermaid
flowchart LR
    subgraph UI["macOS 原生桌面端 (FlightRunner.app)"]
        Card["桌面毛玻璃浮窗\nCardView + DesktopCardPanel"]
        Menu["系统菜单栏\nMenuBarController"]
        Settings["5 标签设置中心\nSettingsView"]
        Loc["CoreLocation 定位\nLocationService"]
        Bridge["EngineBridge\n文件监听 + 进程调度"]
    end

    subgraph Engine["Python 轻量级引擎 (engine/monitor.py)"]
        Fetch["多源并发抓取器\n携程 / 飞猪 FlyAI / Google Flights / 南航"]
        Analyzer["SQLite 分账统计\n180天周期基线 + 同期羊毛引擎"]
        Notifier["macOS 通知中心\n12h 冷却去重"]
    end

    subgraph Storage["本地持久化 (~/.flight-widget/)"]
        Cfg["config.json\n航线与出发地配置"]
        DB["flight.db (SQLite WAL)\n90天历史与周期基线"]
        Snap["latest.json\n原子快照"]
        Cities["custom_cities.json\n在线补全城市缓存"]
    end

    Launchd["macOS launchd\ncom.flightrunner.{explore,fixed,app}"]

    Loc --> Bridge
    Card <--> Bridge
    Menu <--> Bridge
    Settings <--> Bridge
    Bridge <--> Cfg
    Bridge <-- "FS Watch (零轮询)" --> Snap
    Bridge -- "手动/唤醒触发" --> Fetch
    Launchd -- "定时触发 (TCC-safe Mirror)" --> Fetch
    Fetch --> Analyzer
    Analyzer --> DB
    Analyzer --> Snap
    Analyzer --> Notifier
    Cfg --> Fetch
    Cities <--> Bridge
    Cities <--> Fetch
```

---

## 环境要求

- **操作系统**：macOS 14.0（Sonoma）及以上（支持 Apple Silicon 与 Intel）
- **编译工具**：Xcode Command Line Tools（提供 `swiftc` 与 `codesign`，**无需安装完整 Xcode**）
  ```bash
  xcode-select --install
  ```
- **运行依赖**：
  - macOS 系统自带 `/usr/bin/python3`（Python 3.9+）与 `/usr/bin/curl`（无需额外 `pip` 依赖）
  - Node.js / npm（用于安装飞猪官方 CLI `@fly-ai/flyai-cli`，固定日期实时航班查询核心依赖）

---

## 快速开始

### 1. 克隆仓库并安装 Node 依赖（飞猪 FlyAI CLI）

```bash
git clone https://github.com/hannirio/FlightRunner.git
cd FlightRunner
npm install
```

### 2. 编译并安装 `FlightRunner.app`

```bash
bash app/build_app.sh
```

脚本会自动完成以下操作：
- 使用 `swiftc` 针对当前芯片架构编译 `FlightRunner` 二进制并打包为 `dist/FlightRunner.app`
- 注入项目路径、内置机场坐标库 `airports.json` 与应用图标 `AppIcon.icns`
- 执行 Ad-hoc 代码签名（macOS CoreLocation 权限必需）
- 同步安装副本至 `~/Applications/FlightRunner.app`
- 如已安装 `launchd` 运行时镜像，自动同步最新引擎文件

### 3. 启动桌面应用

```bash
open ~/Applications/FlightRunner.app
# 或直接启动编译目录产物
open dist/FlightRunner.app
```

首次启动时若开启了「自动包含当前定位」，macOS 会弹出定位权限请求，授权后即可自动识别当前城市并免疫 VPN 漂移；若首次无本地缓存，应用会自动触发一次全量抓取。

### 4. 安装后台定时任务与开机自启（推荐）

```bash
bash launchd/install_launchd.sh
```

将注册 3 个用户级 `LaunchAgent`（位于 `~/Library/LaunchAgents/`）：
- `com.flightrunner.explore`：每 3600 秒唤醒检查一次（实际遵循 `config.json` 中的 `explore.interval_hours`）
- `com.flightrunner.fixed`：每 1800 秒唤醒检查一次（实际遵循 `config.json` 中的 `fixed.interval_hours`）
- `com.flightrunner.app`：登录 macOS 时后台静默自启 `FlightRunner.app`

---

## 桌面交互与个性化外观

### 桌面浮窗与菜单栏操作

- **桌面层 / 置顶切换**：默认常驻桌面层（位于桌面图标之上、普通应用窗口之下，跨所有 Spaces 可见）；点击卡片右上角图钉图标或在菜单栏中可一键切换「置顶悬浮」。
- **自由拖拽与四角缩放**：拖动卡片任意空白区域可移动位置；将光标移至浮窗 **4 个角** 可自由拖拽调整尺寸（2 列与 3 列模式分别记忆自定义宽度），**双击任意角落** 一键恢复自动适配尺寸。
- **防误触锁定**：在菜单栏或设置页开启「锁定位置与大小」后，顶部出现锁形图标，防止日常点击航线时误拖浮窗。
- **快速刷新与防风控冷却**：
  - 点击右上角刷新按钮触发全量刷新（60 秒冷却保护防风控；**按住 `Option` 键点击**可忽略冷却强制刷新）。
  - 「随时出发」「固定日期」「同期羊毛」列头均提供独立局部刷新按钮。
- **菜单栏速览**：系统菜单栏实时显示最优破阈或最低价航线（例如 `💰马尼拉 ¥880`），下拉菜单支持直达各航线订票页、切换主题、重置位置/大小、手动重定位与打开设置中心。

### 5 标签设置中心

在卡片右上角点击设置图标，或菜单栏按 `⌘,` 打开 `FlightRunner · 设置`：

1. **出发地与定位**：多出发地快捷勾选 + 全球城市联想搜索、CoreLocation / IP 重定位、系统定位权限快捷入口、降价通知开关。
2. **随时出发**：往返/单程切换、探索窗口（7/14/30/60 天）、停留天数预设、更新频率、目的地管理与**原地阈值编辑**。
3. **固定日期**：更新频率、最长飞行防绕路策略、一键清理过期航线、支持指定航班号与仅直飞的航线添加及**原地阈值编辑**。
4. **同期羊毛**：开关、国内/境外/全部扫描范围、每出发地展示条数（2~5 条）、白菜价上限、周期暴跌门槛、飞猪二次核验开关与立即扫描。
5. **外观与个性（实时预览）**：
   - **5 套一键预设**：`跟随系统` / `深邃毛玻璃` / `清透白昼` / `极简透明` / `暗夜高对比`
   - **外观定制**：主题模式（跟随系统 / 浅色 / 夜间）、背景材质（磨砂毛玻璃 / 极简清透 / 纯色高对比）、界面密度（紧凑 / 标准 / 大字）、卡片圆角（小 / 标准 / 大）
   - **精细透明控制**：背景不透明度（15%~100%，保持文字与价格始终清晰）、整体不透明度（35%~100%）、**鼠标移开自动变淡（Idle Dimming，悬停瞬间恢复清晰）**

---

## 多数据源策略与价格分析机制

### 1. 多源路由与降级策略

| 模式 | 航线类型 | 数据源优先级 |
| :--- | :--- | :--- |
| **随时出发（Explore）** | 国内 / 国际往返与单程 | 携程 `fuzzySearch` 批量探索 → 携程单程拼价（冷门往返兜底）→ Google Flights 探索 / 南航 `minPrice`（国内单程） / 飞猪 FlyAI 兜底 |
| **固定日期（Fixed）** | 中国大陆国内航线 | 飞猪 FlyAI CLI + 携程（并行比价） |
| **固定日期（Fixed）** | 大中华区 ↔ 海外航线 | 飞猪 FlyAI CLI + Google Flights + 携程（三源并行比价） |
| **固定日期（Fixed）** | 纯海外航线 | Google Flights + 携程（并行比价；Google 无结果时降级 FlyAI） |
| **同期羊毛（Bargains）** | 全网同日期扫描 | 携程全网低价扫描 + 180 天周期基线计算（可选飞猪 FlyAI / Google Flights 二次核验） |

### 2. 智能防绕路过滤（固定日期）

为避免 30+ 小时超长中转的“伪低价”干扰固定日期报价，引擎内置自适应时长上限算法：
- `智能防绕路`（`max_duration_min = 0`，默认）：按该航线最短可用行程耗时 `min_dur` 动态计算上限 `max(480, min(min_dur × 1.75, min_dur + 480))`（分钟），既过滤短途离谱中转，又自动兼容跨洲长途航线。
- 也可手动设为固定上限（`≤ 8h / 12h / 16h / 24h`）或 `不限时长`（`-1`），并支持针对单条航线单独覆写。

### 3. 双重羊毛识别规则

在「同期羊毛」扫描中，每个候选目的地按以下两条独立口径评估（满足其一即命中）：
- **口径 1 · 绝对白菜价（`💰白菜价`）**：往返价格 ≤ 设定预算上限（默认境外 `¥1,600`、国内 `¥650`；单程按 55% 折算）。
- **口径 2 · 周期暴跌（`📉暴跌`）**：当前价低于该航线 180 天季节均价 ≥ `min_discount_pct`（默认 `20%`），或贴近 180 天最低价（≤ `1.02 × 最低价` 且低于均价 ≥ `12%`）。
- **双重命中（`🔥神价`）**：同时满足白菜价与周期暴跌，排序最高并重点高亮。

---

## 命令行（CLI）管理指南

所有配置变更都会原子写入 `~/.flight-widget/config.json`，运行中的 `FlightRunner.app` 会在数秒内自动热更新。

### 查看状态与配置

```bash
# 查看当前所有出发地、随时出发、固定日期与同期羊毛快照
/usr/bin/python3 engine/monitor.py status

# 查看完整 JSON 配置
/usr/bin/python3 engine/monitor.py config show

# 检索全球城市/机场（本地 530 城 + 在线补全）
/usr/bin/python3 engine/monitor.py search-city "内罗毕"
```

### 抓取与刷新数据

```bash
# 全量刷新（探索 + 固定日期 + 同期羊毛）
/usr/bin/python3 engine/monitor.py fetch --mode all

# 仅刷新随时出发 / 固定日期 / 同期羊毛
/usr/bin/python3 engine/monitor.py fetch --mode explore
/usr/bin/python3 engine/monitor.py fetch --mode fixed
/usr/bin/python3 engine/monitor.py fetch --mode bargains

# 触发通知并仅在超过设定间隔时才抓取（定时任务常用参数）
/usr/bin/python3 engine/monitor.py fetch --mode all --notify --if-due
```

### 出发地与定位管理

```bash
# 自动定位模式（CoreLocation），并附加额外对比出发地（如香港、广州）
/usr/bin/python3 engine/monitor.py config set-origin --mode auto --extra HKG,CAN

# 手动锁定多出发地
/usr/bin/python3 engine/monitor.py config set-origin --mode manual --cities SZX,HKG

# 快捷增删单个出发地
/usr/bin/python3 engine/monitor.py config add-origin --city SHA
/usr/bin/python3 engine/monitor.py config remove-origin --city CAN

# 使用 IP 估算定位并保存
/usr/bin/python3 engine/monitor.py resolve-ip --save
```

### 随时出发（Explore）管理

```bash
# 添加/更新目的地及心理价位（支持中文城市名、英文或三字码）
/usr/bin/python3 engine/monitor.py config add-explore --to 大阪 --threshold 1200

# 移除目的地
/usr/bin/python3 engine/monitor.py config remove-explore --to OSA

# 调整探索天数窗口（3~90 天）
/usr/bin/python3 engine/monitor.py config set-window --days 30

# 切换往返/单程及停留天数区间
/usr/bin/python3 engine/monitor.py config set-trip --type roundtrip --stay-min 3 --stay-max 7
```

### 固定日期（Fixed）管理

```bash
# 添加固定日期往返航线（可选 --direct-only、--focus-flight、--max-hours）
/usr/bin/python3 engine/monitor.py config add-fixed \
  --to 东京 --date 2026-12-25 --return-date 2026-12-29 --threshold 2200

# 添加单程航线并重点盯防指定航班号
/usr/bin/python3 engine/monitor.py config add-fixed \
  --to 上海 --date 2026-12-20 --oneway --direct-only --focus-flight ZH9501 --threshold 700

# 设置全局防绕路飞行时长上限（--auto 智能防绕路 / --max-hours 12 / --unlimited）
/usr/bin/python3 engine/monitor.py config set-fixed-duration --auto

# 移除指定航线 / 一键清理过期航线
/usr/bin/python3 engine/monitor.py config remove-fixed --to 东京 --date 2026-12-25
/usr/bin/python3 engine/monitor.py config prune-expired
```

### 同期羊毛（Bargains）管理

```bash
# 开启同期羊毛、设置扫描范围与门槛，并启用飞猪核验
/usr/bin/python3 engine/monitor.py config set-bargains \
  --enable --scope all --max-items 4 \
  --max-price-intl 1600 --max-price-domestic 650 \
  --min-discount 20 --verify-flyai
```

### 查询 SQLite 历史价格趋势

```bash
sqlite3 ~/.flight-widget/flight.db \
  "SELECT mode, origin || '->' || destination AS route, depart_date,
          MIN(price) AS low, ROUND(AVG(price), 0) AS avg, MAX(price) AS high, COUNT(*) AS samples
   FROM fare_history
   WHERE price IS NOT NULL
   GROUP BY mode, origin, destination, depart_date
   ORDER BY low ASC LIMIT 20;"
```

---

## 配置与数据存储

默认数据目录为 `~/.flight-widget/`（可通过环境变量 `FLIGHT_RUNNER_HOME` 或兼容变量 `FLIGHT_WIDGET_HOME` 自定义），保留向下兼容以便平滑升级不丢失历史数据：

| 路径 | 用途说明 |
| :--- | :--- |
| `~/.flight-widget/config.json` | 出发地策略、随时出发/固定日期航线、心理价位、通知与同期羊毛配置 |
| `~/.flight-widget/flight.db` | SQLite（WAL 模式）数据库，包含 `snapshots`、`fare_history`、`alert_log`、`route_cycle_baseline` 四张表（自动滚动保留近 90 天） |
| `~/.flight-widget/latest.json` | 引擎原子写入的最新完整快照，供桌面卡片与菜单栏直接渲染 |
| `~/.flight-widget/custom_cities.json` | 用户通过联网联想补全的全球城市缓存（Swift 与 Python 双向共享） |
| `~/.flight-widget/.fetch.lock` | 跨进程 `flock` 排他锁文件 |
| `~/.flight-widget/logs/` | 调度日志（`scheduler.log` 自动限额截断 ~512KB）、`launchd-*.log` 与应用引擎错误日志 `app-engine.log` |
| `~/.flight-widget/runtime/` | `launchd` 使用的 TCC-safe 引擎与 `node_modules` 运行时镜像 |

窗口外观、位置、大小及置顶偏好存储在 macOS 标准用户偏好域 `com.local.flightrunner` 中（首次从旧版升级时会自动无感迁移原 `com.local.flightwidget` 偏好）。

---

## 可选增强：配置飞猪 FlyAI API Key

飞猪 `@fly-ai/flyai-cli` 开箱即可在体验模式下使用；若希望解除体验模式结果条数限制、获得更完整的固定日期航班列表，可前往 [飞猪 AI 开放平台](https://flyai.open.fliggy.com/) 免费申请 `FLYAI_API_KEY`，然后写入：

```bash
mkdir -p ~/.flyai
echo 'export FLYAI_API_KEY="你的Key"' > ~/.flyai/env
chmod 600 ~/.flyai/env
```

`engine/monitor.py` 与 `engine/run_scheduled.sh` 均会自动加载 `~/.flyai/env` 中的密钥。

---

## 项目目录结构

```text
FlightRunner/
├── app/                              # macOS 原生 SwiftUI + AppKit 前端
│   ├── Sources/
│   │   ├── main.swift                # 应用入口、单实例保护、旧偏好无感迁移与设置窗口
│   │   ├── CardView.swift            # 三列并排毛玻璃看板卡片与 Sparkline 渲染
│   │   ├── DesktopCardWindow.swift   # 无边框桌面层 NSPanel、四角缩放手柄与悬停淡出
│   │   ├── MenuBarController.swift   # 系统菜单栏常驻控制与快捷订票菜单
│   │   ├── SettingsView.swift        # 5 标签设置面板与原地阈值编辑器
│   │   ├── AppearanceSettings.swift  # 主题预设、材质、透明度与尺寸状态存储
│   │   ├── EngineBridge.swift        # Python 引擎调用桥接、目录零轮询监听与唤醒补抓
│   │   ├── LocationService.swift     # CoreLocation + CLGeocoder 系统定位封装
│   │   ├── CitySearchService.swift   # 本地 + 在线（携程 POI / 去哪儿）全球城市检索
│   │   ├── CitySearchField.swift     # 键盘导航城市联想搜索组件
│   │   └── Models.swift              # 机场词库索引、快照与配置 Codable 模型
│   ├── Info.plist                    # Bundle 配置（com.local.flightrunner / CoreLocation 说明）
│   ├── Package.swift                 # SwiftPM 包清单
│   ├── AppIcon.icns                  # macOS 应用图标
│   └── build_app.sh                  # 免 Xcode 编译、签名并打包 FlightRunner.app
├── engine/                           # Python 价格抓取与分析引擎
│   ├── monitor.py                    # 多源并发抓取、SQLite 趋势、180天基线、同期羊毛与 CLI
│   ├── airports.json                 # 内置 580 个全球机场 / 530 个城市坐标与拼音词库
│   └── run_scheduled.sh              # launchd 定时封装（低电量检测 + 网络探活 + 日志轮转）
├── launchd/                          # macOS 后台定时与开机自启脚本
│   ├── install_launchd.sh            # 部署 TCC-safe 运行时镜像并注册 com.flightrunner.* 服务
│   └── uninstall_launchd.sh          # 卸载全部 LaunchAgents 与运行时镜像
├── docs/                             # 文档图标与界面预览图
├── dist/                             # 本地编译产物目录（由 build_app.sh 生成，不纳入 Git）
├── package.json                      # Node 依赖清单（@fly-ai/flyai-cli）
├── LICENSE                           # MIT 开源协议
└── README.md                         # 项目文档
```

---

## 常见问题与排查

1. **CoreLocation 定位未生效或提示无权限**
   - 重新编译签名后 macOS 可能需要重新授权定位权限。请打开「系统设置 → 隐私与安全性 → 定位服务」，勾选 **FlightRunner**（或在设置页「出发地与定位」点击「系统定位权限」直达）。
   - 如果暂时不想开启定位，可直接在卡片左上角「多选出发地」中关闭「自动包含当前定位」并手动勾选城市。
2. **海外航线在 Google Flights 上无结果**
   - `monitor.py` 会自动读取环境变量（`HTTPS_PROXY` / `ALL_PROXY`）或 macOS 系统代理访问 Google Flights；若网络无法直连 Google，请开启系统代理，或等待引擎自动降级至携程 / 飞猪报价。
3. **后台定时任务没有按预期触发**
   - 请检查是否开启了 macOS「低电量模式」（开启时 `run_scheduled.sh` 会主动跳过以省电）。
   - 查看定时日志与状态：
     ```bash
     launchctl list | grep flightrunner
     tail -n 50 ~/.flight-widget/logs/scheduler.log
     ```
4. **卡片位置跑到外接显示器外或大小异常**
   - 从菜单栏选择「重置卡片位置到右上角」或「恢复默认卡片大小」，或在浮窗任意角落**双击**恢复默认尺寸。

---

## 卸载

```bash
# 1. 卸载所有 LaunchAgents 与运行时镜像
bash launchd/uninstall_launchd.sh

# 2. 退出并删除已安装的应用程序
pkill -x FlightRunner || true
rm -rf ~/Applications/FlightRunner.app dist/FlightRunner.app

# 3. （可选）如需彻底清除历史数据、配置与偏好设置
rm -rf ~/.flight-widget
defaults delete com.local.flightrunner 2>/dev/null || true
```

---

## 开源协议与免责声明

- 本项目基于 [MIT License](LICENSE) 开源。
- **免责声明**：本项目所展示的机票价格均来自公开查询接口（携程、去哪儿、飞猪 FlyAI CLI、Google Flights、南方航空等），仅供个人学习与合理低频自用。票价与余票状态实时变动，请以各平台或航司最终出票页面为准；使用时请遵守对应平台的服务条款，切勿用于高频爬取或商业用途。
