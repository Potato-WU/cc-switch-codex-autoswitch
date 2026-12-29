# CC Switch × Codex Desktop 自动切号与无锁续接（方案 C）

[![Platform](https://img.shields.io/badge/Platform-Windows%2010%20%2F%2011-0078D6?logo=windows)](#环境要求)
[![PowerShell](https://img.shields.io/badge/PowerShell-5.1-5391FE?logo=powershell)](#环境要求)
[![Encoding](docs/badge-encoding.svg)](#安全红线与设计边界)
[![Tests](docs/badge-tests.svg)](#自检与离线测试)
[![License](https://img.shields.io/badge/License-MIT-64748B)](LICENSE)

一套运行于 **Windows PowerShell 5.1** 的零人工干预自动化工具集，用于监控 **Codex Desktop** 当前账号的 **5 小时额度**，在额度触及自定义阈值或收到官方上限错误时自动完成：

1. **实时刷新与候选优选**：只刷新 CC Switch 授权中心 `ChatGPT` 分组，优先挑选 **5 小时重置时间更近**、额度充足的账号（周额度永不触发切换）。
2. **双快照精确绑卡与单次切卡**：按完整规范化账号唯一匹配 Codex 卡片（保留全角/半角原字面，绝不凭短后缀猜测），全身份绑定后仅执行一次 `Invoke` 并切后复验。
3. **定向安全重启桌面端**：严格隔离并保护 VS Code、Skydive、沙箱服务及浏览器进程树，绝不按进程名盲杀。
4. **桌面端原生无锁续接**：通过深链直达原会话，以 UIA 原生向 `ProseMirror` 输入框发送 `继续完成任务`，**彻底消除 CLI 并发导致的「已在另一个应用中打开」锁条**，并以 rollout 新 `TurnId` 作为成功闭环证据。

---

## 为什么选择方案 C？

| 方案 | 触发方式 | 资源占用 | 特点 |
| --- | --- | --- | --- |
| 方案 A | Windows 计划任务定时兜底 | 仅触发时运行 | 稳定可靠，防止事件遗漏或休眠唤醒后错过检测 |
| 方案 B | 内核级 `FileSystemWatcher` 实时监听 | 空载约 `0%` CPU | 额度跌破阈值或出现 `usage_limit_exceeded` 时秒级响应 |
| **方案 C（本仓库）** | **B（实时）+ A（定时兜底）+ 统一 GUI 控制中心** | **极低（日志 ≤ 1 MiB 轮转）** | 共享同一份热重载配置、跨进程互斥锁与冷却保护；阈值、周期、模式全部可自定义 |

---

## 全链路架构与运行流程图

### 一图看懂（通俗版总览）

![一图看懂 Codex 自动切号与续接任务流程](docs/workflow-overview.png)

> 无损矢量源文件：[docs/workflow-overview.svg](docs/workflow-overview.svg)（适合给同事、朋友快速讲清楚整体怎么跑）。

### 工程详版（技术架构与状态机）

![CC Switch 方案 C 全链路架构与运行流程图](docs/architecture-flowchart.png)

> 无损矢量源文件：[docs/architecture-flowchart.svg](docs/architecture-flowchart.svg)（可直接在浏览器或矢量编辑器中缩放审阅）。
> 更深入的状态机、偏移校验、进程隔离与并发锁设计说明见 [docs/SECURITY-AND-DESIGN.md](docs/SECURITY-AND-DESIGN.md)。

---

## 仓库目录结构

```text
cc-switch-codex-autoswitch/
├── README.md                                  # 项目说明与部署教程（本文件）
├── LICENSE                                    # MIT 开源协议
├── .gitignore                                 # 忽略运行时配置、日志、锁存与回执文件
├── setup.ps1                                  # 一键初始化默认配置与可选桌面快捷方式
├── run-tests.ps1                              # 纯 ASCII + AST 检查 + 全部离线回归入口
├── docs/
│   ├── workflow-overview.svg                  # 一图看懂运行流程（通俗版矢量源图）
│   ├── workflow-overview.png                  # 一图看懂运行流程（通俗版 2x 高清图）
│   ├── architecture-flowchart.svg             # 全链路架构与运行流程图（工程详版矢量源图）
│   ├── architecture-flowchart.png             # 全链路架构与运行流程图（工程详版 2x 高清图）
│   └── SECURITY-AND-DESIGN.md                 # 安全设计、状态机与测试矩阵详述
├── scripts/
│   ├── cc-codex-config.ps1                    # 共享配置严格校验、原子写、互斥锁与 1 MiB 轮转日志
│   ├── cc-codex-realtime-watcher.ps1          # 方案 B：FileSystemWatcher 实时监听与热重载
│   ├── cc-codex-scheduled-runner.ps1          # 方案 A：定时兜底入口，共享配置与白名单日志摘要
│   ├── cc-codex-control-center.ps1            # WinForms 统一可视化控制中心 GUI
│   ├── cc-codex-auto-switch-and-restart.ps1   # 主控编排：额度核验 → 候选/映射 → 切卡 → 定向重启 → 续接
│   ├── cc-codex-task-continuation.ps1         # 阶段 3：最高 1 GiB 流式尾扫、分段滚存兼容、防重回执与三种续接模式
│   ├── cc-codex-start-all-timers.ps1          # 一键轮流开启全部可用绑定卡 5 小时计时窗口（支持交互确认与回执校验）
│   ├── cc-codex-health-check.ps1              # 系统健康巡检与安全自愈脚本（只读检测 / -AutoRescue）
│   ├── cc-codex-candidate-card-map.readonly.ps1  # 双快照完整账号唯一绑定卡映射（只读）
│   ├── cc-candidate-refresh-windowfix.readonly.ps1 # 授权中心 ChatGPT 分组候选刷新与排序（只读）
│   └── cc-codex-card-switch-windowfix.probe.ps1    # 身份绑定单次 Invoke 切卡探针
└── tests/
    ├── cc-codex-scheme-c.offline.tests.ps1              # 211 项断言（事件源键契约、FSW 128 队列退避与 15s 心跳、并发轮转、失败升级、「停止托管 CLI」身份核验与多任务向后兼容）
    ├── cc-codex-auto-switch-and-restart.offline.tests.ps1 # 579 项断言（额度门闸、多任务独立事件/账号/120s限额资格与上限、只读 CLI 退出门闸、第二来源路径恢复与细分页面错误码）
    ├── cc-codex-task-continuation.offline.tests.ps1     # 836 项断言（真机侧栏双行精确镜像与滚动边界、无 UUID 客户端标题+选区双位移多任务导航、跨任务输入守卫、>64 MiB/分段滚存尾扫与分类计数）
    ├── cc-codex-candidate-card-map.readonly.offline.tests.ps1 # 152 项断言（含窗口身份复核、0-100 阈值筛选与空池单次重试）
    ├── cc-codex-card-switch-windowfix.probe.offline.tests.ps1 # 73 项断言（含 HWND/PID 恢复校验与 Codex 卡页守卫）
    ├── cc-codex-start-all-timers.offline.tests.ps1      # 33 项断言（目标筛选策略、'111' 专聊兜底定位、交互放行守卫、300m 重置回执与日志脱敏）
    └── cc-codex-health-check.offline.tests.ps1          # 32 项断言（监听器/计划任务/锁存/桌面端/滚存限额卡死巡检与零泄密校验）
```

---

## 环境要求

- **操作系统**：Windows 10 / Windows 11（桌面交互会话 Session 1）
- **脚本引擎**：Windows PowerShell 5.1（系统内置 `powershell.exe`，无需安装第三方模块）
- **依赖应用**：
  - **CC Switch**：已在「Codex」页签为每个待切换账号创建独立绑定卡片（不支持在单张卡片内改写登录下拉框）
  - **OpenAI Codex Desktop**（AppX / Electron 桌面版）
- **权限说明**：全程**普通用户权限**即可运行与创建计划任务，不需要常驻管理员权限。

---

## 快速部署教程

### 1. 克隆仓库

```powershell
git clone https://github.com/Potato-WU/cc-switch-codex-autoswitch.git
cd cc-switch-codex-autoswitch
```

### 2. 运行离线自检（强烈推荐）

不接触真实 CC Switch 窗口、真实账号、计划任务或凭据：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\run-tests.ps1
```

预期输出：20 个 `.ps1` 文件均通过纯 7-bit ASCII 与 AST 语法检查，7 套离线测试全部通过（**1,916 项断言**）。

### 3. 初始化配置并创建桌面快捷方式

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\setup.ps1 -CreateDesktopShortcut
```

该脚本会：
- 校验 `scripts\` 下 11 个核心脚本完整性
- 在 `scripts\cc-auto-switch-config.json` 生成默认配置（若已存在则保留原值并做严格校验）
- 在桌面创建两个快捷方式：
  - **「CC Switch 自动切号控制中心」**（隐藏控制台窗口启动 GUI）
  - **「CC Switch 一键开启全账号5小时计时」**（交互式预览目标账号并确认后轮流启动 5 小时计时）

> 如需跳过桌面快捷方式，去掉 `-CreateDesktopShortcut` 即可；如需重置配置为默认值，加上 `-ForceConfigReset`。

### 4. 在控制中心启用方案 C

双击桌面快捷方式打开控制中心界面：

1. **第 1 组 · 切换阈值与接续模式**：按需修改 5 小时阈值（`1–99%`）、比较条件（`<=` 或 `<`）、续接模式（默认推荐「桌面端原生接续」）、冷却秒数（`30–3600`），点击 **「保存配置」**（保存后实时监听器与定时任务立即热重载）。
2. **第 2 组 · 实时秒级监听（方案 B）**：点击 **「启动实时监听」**，关闭控制中心窗口不会停止后台监听器。
3. **第 3 组 · 定时兜底调度（方案 A）**：设定首次检查时间（须晚于当前至少 10 秒）与重复间隔（`1–10080` 分钟，或点击 `15m / 30m / 1h / 2h / 3h` 快捷按钮），点击 **「启用 / 更新定时」**。
4. **第 4 组 · 安全锁存与最近日志**：查看 `Latch` 是否为 `CLEAR (normal)` 及最近 20 行脱敏日志。

### 5. 首次安全干跑（Dry-Run）核验

在正式自动切号前，可执行一次不切换、不重启的实时只读核验：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\cc-codex-auto-switch-and-restart.ps1 -ForceCheck
```

---

## 配置项参考（`scripts\cc-auto-switch-config.json`）

该文件由 `.gitignore` 忽略，保存你的本机偏好（所有字段均受严格类型与边界校验，无静默钳位）：

| 字段 | 默认值 | 允许范围 / 枚举 | 说明 |
| --- | --- | --- | --- |
| `SchemaVersion` | `1` | `1` | 配置模式版本 |
| `QuotaThresholdPercent` | `10` | `1` – `99` | 5 小时剩余额度触发阈值（%） |
| `QuotaThresholdOperator` | `LessThanOrEqual` | `LessThanOrEqual` / `LessThan` | 触发条件：`<=`（含阈值）或 `<`（严格小于） |
| `TriggerOnUsageLimitError` | `true` | `true` / `false` | 遇到 `usage_limit_exceeded` 时是否触发实时复核切号 |
| `ContinuationMode` | `DesktopUiResume` | `DesktopUiResume` / `ExecResume` / `DetectOnly` | 重启后的任务续接方式 |
| `AllowMultipleTasks` | `false` | `true` / `false` | 是否允许在 `DesktopUiResume` 模式下同时顺序接续多个同账号未完成任务 |
| `MaxTasksToResume` | `3` | `1` – `5` | 启用多任务接续时单次最多接续的任务上限（开启时配置必须显式包含该键） |
| `IncludeAbortedTasks` | `false` | `true` / `false` | 是否同时接续可恢复的异常中断任务（主动取消始终排除） |
| `RestoreWindowIfMinimized` | `true` | `true` / `false` | CC Switch 窗口最小化或隐藏至系统托盘时是否自动恢复（`SW_SHOW` + `SW_RESTORE`） |
| `TaskLookbackMinutes` | `60` | `5` – `1440` | 扫描近期未完成会话的时间窗口（分钟） |
| `WatcherEnabled` | `true` | `true` / `false` | 实时监听配置开关 |
| `WatcherCooldownSeconds` | `180` | `30` – `3600` | B / A 共享的切号后冷却时间（秒） |
| `ScheduleIntervalMinutes` | `30` | `1` – `10080` | 定时兜底检查间隔（分钟，1 分钟至 7 天） |
| `MaxLogBytes` | `1048576` | `65536` – `1048576` | 日志轮转上限（字节，默认且最大 1 MiB） |

---

## 三种续接模式对比

| 模式 | 工作原理 | 桌面端锁定 | 推荐场景 |
| --- | --- | --- | --- |
| `DesktopUiResume`（默认） | 深链直达原会话 → `WM_GETOBJECT` 唤醒 DOM UIA → 校对工具栏标题与草稿保护 → 原生发送 `继续完成任务` → 轮询 rollout 验证新 `TurnId` | **无锁**（输入框完全正常） | 日常使用首选 |
| `ExecResume`（备用） | 优先拉起可见前台交互式终端（`wt.exe`，缺省或路径/提示词含 `;` 时回退原生控制台）运行 `codex.exe resume -C <Cwd> <ThreadId> <Prompt>`，轮询 rollout 确认新 `TurnId` 后保留窗口并在桌面端重启完成后重新置前（另保留 `-HeadlessExecOnly` 无头只读模式） | 可直接在前台 CLI 对话框查看输出并继续输入提示词 | 桌面 UI 异常或希望直接用 CLI 交互续接时 |
| `DetectOnly` | 完成切号、定向重启与会话定位，仅报告检测到的未完成任务，不自动发送消息 | 无锁 | 希望人工审阅后再继续的场景 |

---

## 命令行常用操作

```powershell
# 1. 安全 Dry-Run（即使额度足够也执行候选扫描与卡片映射，但不切卡、不重启）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\cc-codex-auto-switch-and-restart.ps1 -ForceCheck

# 2. 手动执行一次完整调度入口（读取 cc-auto-switch-config.json）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\cc-codex-scheduled-runner.ps1

# 3. 人工核实账户/桌面状态后，清除安全锁存（通常直接在控制中心点「解除锁存」）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\cc-codex-auto-switch-and-restart.ps1 -ClearLatch

# 4. 预览未开始 5 小时计时的可用账号（Dry-Run）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\cc-codex-start-all-timers.ps1 -DryRun

# 5. 一键轮流开启全部未计时可用账号的 5 小时窗口（交互式确认，快捷方式同款入口）
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\scripts\cc-codex-start-all-timers.ps1 -Apply -InteractiveConfirm

# 6. 系统全链路健康巡检（只读；如需自动修复退出监听器/计划任务等常规异常可加 -AutoRescue）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\cc-codex-health-check.ps1 -Detailed
```

---

## 配套运维脚本说明

### 一键开启全账号 5 小时计时（`scripts\cc-codex-start-all-timers.ps1`）
- **用途**：当手头有多张未触发 5 小时窗口的 `OpenAI Official` 绑定卡时，自动跳过已计时、额度已用完（`0%`）或第三方代理卡，逐一切卡并定向打开专属测试对话（支持在 Codex Desktop 未打开时按 `'111'` 专聊精准兜底定位，或通过 `-ThreadId <UUID>` 指定），经 UIA 核对无草稿冲突后发送 `111`，并等待后端 `rate_limits.primary (window_minutes=300)` 的 `resets_at` 时间戳落盘作为开启成功回执。
- **常用参数**：`-DryRun`（仅预览选择结果）、`-Apply -InteractiveConfirm`（桌面快捷方式默认模式；若存在 `IN_PROGRESS` 任务会明确列出详情并发起 `[Y/N]` 二次确认）、`-AllowActiveTasks`（命令行明确放行）、`-TargetScope AllAvailable`（包含已有倒计时的可用卡）、`-RestoreOriginalCard`（全部完成后切回起始卡）。

### 系统健康巡检与安全自愈（`scripts\cc-codex-health-check.ps1`）
- **只读巡检**：核查实时监听器进程与心跳、Windows 计划任务状态、最近日志成败（区分历史失败已被后续成功恢复的情况）、安全锁存、托管 CLI 锁残留、Codex Desktop 主/子进程健康度、CC Switch 窗口响应与近期限额卡死元数据（绝不读取 `auth.json`、邮箱或聊天正文）。
- **安全挽救 (`-AutoRescue`)**：在不清锁存、不盲杀桌面进程的前提下，通过 Explorer COM 拉起退出的监听器或桌面端、清理已确认死亡的 CLI 锁并恢复被禁用的托管定时任务。

---

## 安全红线与已知边界

- **零凭据接触**：全仓库脚本从不读取 `auth.json`、令牌或密钥；日志自动将邮箱格式脱敏为 `[REDACTED_ACCOUNT]`。
- **绝不按进程名盲杀**：重启桌面端前会预固定句柄并逐成员校验 `InstallLocation`/`OpenAI.CodexPrimaryRuntime`（辅运行时）、`System32\conhost.exe`（仅被动等待自动回收，不主动 `Kill`）、`SessionId` 与精确 CIM 创建时间戳（微秒/毫秒截断比对，无 `±2s` 模糊窗口）；若 CIM 路径临时缺失则启用第二来源核验（`Resolve-CcMissingMemberPath`）与最多 5 次整树重采样；通过父子创建时间校验（`Test-CcPredatesParent`）防止 PID 复用误判，并在切卡前执行二次进程树复查；VS Code、Skydive、Windows 沙箱服务、Chrome 原生宿主严格隔离保护。
- **双层无锁续接、多任务安全核验与严格输入保护**：`TriggerEventKey` 绑定触发源线程与轮次；桌面接续优先验证 UIA 祖先链 UUID（冲突必拒），当当前 Desktop 未暴露 UUID 时回退为**本轮深链启动 + 工具栏标题匹配 + `session_index.jsonl` 同名/截断碰撞唯一性校验**。对于真实客户端侧栏在可见选中行旁渲染的屏外未选中镜像 DOM 节点，仅在实时索引全局唯一且两行完整无截断匹配时放行（`-ForReveal` 滚动揭示阶段仍严格拦截未绑定镜像）；仅对明确“尚未写入”的瞬态 UI 未就绪重试（最多 5 轮），一旦可能已提交则只观察回执，拒绝覆盖任何已有草稿。开启 `AllowMultipleTasks` 时，附加任务仅允许同账号、上次切换后 120 秒内已证明开始与结束轮次的限额失败事件，并在批内共享进程作用域输入保护与窗口身份；无 UUID 客户端窗内后续任务还须同时通过工具栏标题切换与侧栏 `SelectionKey` 位移双重证明；自动结果严格区分自动成功、外部恢复、跳过与未验证。控制中心提供「停止托管 CLI」按钮，仅凭本套脚本签发的 `cc-codex-cli.owner` 签名与精度创建时间戳匹配后安全结束托管子进程。
- **Fail-Closed 持久锁存与细分错误码**：任何窗口歧义、快照漂移、切卡失败/结果未知、重启异常均会落盘锁存并立即停止，绝不自动重试；仅限人工核实后解除。页面识别失败细分报告 `CODEX_EDIT_DIALOG_OPEN`、`CODEX_PAGE_TIMEOUT`、`CODEX_PAGE_AMBIGUOUS`、`CODEX_PAGE_CHANGED` 与 `CODEX_PAGE_UNPROVEN`。
- **最小化/托盘隐藏自动恢复与阈值联动筛选**：启用 `RestoreWindowIfMinimized`（默认开启）时，主控、候选刷新、卡片映射和切卡探针均会在唯一 `cc-switch` 进程与唯一 `Tauri Window` / `CC Switch` 句柄前提下自动执行 `SW_SHOW` + `SW_RESTORE`，持续核对原 HWND/PID 并轮询等待 WebView2 就绪；切卡前复核使用无导航就绪检查，切换后重启前增加外部子进程短等待；候选刷新返回 `0–100` 有效读数并按总控阈值动态筛选，已有低值读数不再误触发空池重刷。
- **旧版管理员计划任务迁移（常见问题）**：若本机此前曾以管理员权限注册过同名计划任务 `CC Switch 五小时额度检查`，在控制中心点击「启用 / 更新定时」时会触发防误改保护并提示：
  ```text
  UNMANAGED_TASK:Task owner, action or trigger differs. Refusing to modify.
  ```
  解决方法（只需一次）：
  1. 在**管理员 PowerShell** 中注销旧任务：
     ```powershell
     Unregister-ScheduledTask -TaskPath '\' -TaskName 'CC Switch 五小时额度检查' -Confirm:$false
     ```
  2. 回到普通用户控制中心，重新点击 **「启用 / 更新定时」**。重建后的任务所有者为当前普通用户，后续无需管理员权限即可随时调整。
- **开机自启**：本仓库默认不写入 Windows 启动项；如需登录自动启动实时监听器，请在了解行为后自行配置。

---

## 停用与回滚

1. 打开控制中心，点击 **「停止实时监听」** 与 **「停用定时」**。
2. 如需彻底移除计划任务，在普通 PowerShell 中执行：
   ```powershell
   Unregister-ScheduledTask -TaskPath '\' -TaskName 'CC Switch 五小时额度检查' -Confirm:$false
   ```
3. 删除桌面快捷方式与本仓库目录即可完全卸载（不会修改 CC Switch 或 Codex Desktop 本身安装文件）。

---

## 许可证与免责声明

本项目基于 [MIT License](LICENSE) 开源。脚本通过 Windows UI Automation 与官方深链协议协同本地客户端，**仅限个人自有账号与合规场景使用**。客户端升级可能导致 UI 结构变化，届时脚本会按 Fail-Closed 原则安全中止，请先执行 `-ForceCheck` 验证兼容性。
