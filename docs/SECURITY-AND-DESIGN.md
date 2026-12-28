# 安全设计与架构参考文档（Scheme C）

本文档补充说明 `cc-switch-codex-autoswitch` 的内部状态机、数据边界、并发控制与测试覆盖范围，供审查与二次开发参考。

## 1. 设计目标与非目标

### 目标
- 当 `Codex Desktop` 当前在用账号的 **5 小时窗口（`window_minutes == 300`）** 剩余额度触及自定义阈值（或收到已验证的 `usage_limit_exceeded`）时，自动切换到可成功刷新且重置时间更近的备用账号。
- 定向安全重启 `OpenAI.Codex` 桌面端并直达原未完成会话，通过桌面端原生 UI 发送 `继续完成任务`，避免后台 CLI 持有会话锁。
- 全程可观测、可回滚、可自定义，日志严格限制在 `<= 1 MiB` 内。

### 非目标
- 不读取、解析、修改或导出任何 `auth.json`、OAuth Token、Cookie 或密码。
- 不依赖周额度（`window_minutes == 10080`）触发切换。
- 不通过坐标盲点、模拟按键猜测或跨进程盲杀来完成关键状态变更。

## 2. 四层架构与核心不变量

### Layer 0：配置与日志（`cc-codex-config.ps1`）
- **严格校验**：`Test-AndNormalizeCcAutoSwitchConfig` 拒绝未知键、数组、`null`、字符串布尔值（如 `"false"`）、非整数与越界数值，**绝不静默钳位**。
- **原子写入**：`Write-CcAtomicText` 先写入同目录临时文件再调用 `File.Replace` / `File.Move`，避免断电或并发导致半截 JSON。
- **有界脱敏日志**：`Write-CcRotatedLog` 以路径哈希命名互斥锁（`Global\CcSwitch_C_<SID>_Log_<SHA256>`）串行化写入，超过 `MaxLogBytes`（硬上限 `1 MiB`）时从行边界截断原子轮转，并用正则将邮箱脱敏为 `[REDACTED_ACCOUNT]`。

### Layer 1：双触发入口与共享门闸
- **实时监听器（`cc-codex-realtime-watcher.ps1`）**：
  - 订阅 `rollout-*.jsonl` 的 `Created` / `Changed` / `Renamed` / `Error` 事件，配合每 60 秒一次的近 5 分钟对账扫描防止缓冲区溢出。
  - **完整行偏移与边界戳**：`Read-RolloutAppendedLines` 只提交以 LF (`0x0A`) 结尾的完整行偏移，并记录末尾 64 字节的 SHA-256 戳（`PreviousStamp`），可安全应对 UTF-8 多字节跨块截断、文件原地截断、同长度重写与超大单行跳过。
  - **来源与新鲜度过滤**：仅处理 `originator == "Codex Desktop"` 且事件年龄在 `[-30s, 120s]` 内、不早于监听器启动时刻 `StartedAtUtc` 的记录。
  - **协作式优雅停止**：停止文件仅写入目标实例的 `StartedAtUtc`；监听器核对一致后自行退出，从不凭 PID 文件强杀陌生进程。
- **定时兜底（`cc-codex-scheduled-runner.ps1` + 控制中心 `Assert-CcOwnedTask`）**：
  - 控制中心在更新或停用计划任务前强制验证：`TaskPath == '\'`、`Description == 'CC Switch Scheme C managed v2'`、单一 `Exec` 动作且参数完全匹配、无自定义工作目录、`Interactive` + `Limited`、单一 `MSFT_TaskTimeTrigger` 重复触发器。
  - `Test-CcTaskOwnerMatch` 兼容 Windows 计划任务对本地账户将 `Principal.UserId` 存为裸用户名或当前用户 SID 的行为，同时严格拒绝 `SYSTEM`、其他主机名或空主体。
- **统一入口门闸**：实时与定时共享跨进程互斥锁 `Global\CcSwitch_C_<SID>_Pipeline`、冷却文件 `.latch.json.guard` 及持久锁存文件 `cc-codex-auto-switch.latch.json`。

### Layer 2：候选刷新与双快照卡片映射
- **窗口与页签守卫**：`Select-UniqueCcSwitchTauriWindow` 仅接受同一 `cc-switch` 进程下唯一可见、非最小化的 `Tauri Window / CC Switch`；当传入 `-RestoreWindowIfMinimized` 时，主控与全部三个子脚本均会在唯一 PID 且唯一 `Tauri Window` 句柄前提下自动调用 `SW_SHOW`（托盘隐藏）+ `SW_RESTORE`（最小化），持续核对原 HWND/PID，并通过 `Wait-CcCardPageReady` / `Wait-CcStableCardSnapshot` 轮询等待 WebView2 UIA 就绪后再通过守卫。`Assert-CodexCardPage` 验证 `Codex` 导航页签激活态（`bg-selected`/`text-title`）且无编辑弹窗打开。
- **保守候选刷新**：仅操作授权中心 `ChatGPT` 分组，必须观测到刷新状态 `busy -> ready` 且无失败标记；缓存值绝不当作新查询。刷新返回 `0–100` 有效读数，由映射阶段按总控传入的最低剩余阈值动态筛选（剔除当前账号、异常/歧义项与不满足门槛的候选）；已有低值读数不触发空池重刷，真正空池仅限复核后一次额外刷新。
- **排序规则**：先按 5 小时重置剩余分钟数升序（更早重置先用），未显示重置时间排后；重置时间相同则按剩余额度降序。
- **双快照映射**：返回 Codex 页后执行 Snapshot 1 与 Snapshot 2 两次独立采样，按规范化完整账号（去除空白、小写比较）精确匹配唯一卡片，并保留全角 `（T1）` / 半角 `(T1)` 原始字面；无匹配、重复、脱敏省略号或快照间漂移均 fail-closed 中止。

### Layer 3：全身份绑定切卡与定向安全重启
- **切前复核与写前锁存**：确认与任务扫描后再次执行 `CodexTreeProvider` 复查原桌面进程树未发生变化；随后 Snapshot 3 通过 `Ensure-OnCodexCardPage -ReadOnlyNoNavigate` 复核窗口 HWND/PID、在用卡与目标卡名、账号 SHA-256 前缀及 UIA `RuntimeId`（页面识别失败细分为 `CODEX_EDIT_DIALOG_OPEN` / `CODEX_PAGE_TIMEOUT` / `CODEX_PAGE_AMBIGUOUS` / `CODEX_PAGE_CHANGED` / `CODEX_PAGE_UNPROVEN`）；最后先落盘 `IN_PROGRESS` 持久锁存，再向 `cc-codex-card-switch-windowfix.probe.ps1` 传入 `-ExpectedBinding` 执行**单次 `Invoke`**（严禁自动重试）。
- **切后复验**：只读重新采样确认目标卡唯一在用且原卡已失活；任何失败或未知状态立即升级为 `LOCKED` 锁存并中止，**绝不重启 Codex**。
- **定向进程树重启**：
  - 严格隔离并保护 VS Code `codex.exe`、Skydive 进程树、`codex-windows-sandbox-service.exe` 与 Chrome 原生宿主。
  - 若 CIM 进程 `ExecutablePath` 临时缺失，通过 `Resolve-CcMissingMemberPath` 调用第二来源句柄核验（校验 PID / SessionId / 精确创建时间 / 文件名及空命令行约束），配合 `Wait-CcTrustedDesktopTree` 最多 5 次整树重采样；通过 `Test-CcPredatesParent`（子进程创建时间早于父进程则判定 PID 复用）排除无关进程；重启前对刚出现且可验证的外部子进程进行短暂收敛等待，随后调用 `CloseMainWindow()` 等待 3 秒优雅退出。
  - 若 Electron 壳进程未在 5 秒内自行退出，仅对关闭前已预固定句柄且逐项通过身份校验的成员执行终止：要求 `InstallLocation\app\`（或辅运行时子进程 `OpenAI.CodexPrimaryRuntime*`）、`SessionId`、精确 CIM 创建时间戳（微秒/毫秒截断比对，无 `±2s` 容差）、非保护 PID 且非当前脚本 PID；`System32\conhost.exe` 子进程仅校验身份并被动等待其随宿主自动回收，绝不主动 `Kill`。
  - 退出确认后，通过官方 AppX 入口 `chatgpt-desktop.exe --single-argument codex://threads/<ThreadId>` 单实例拉起，并验证新根 PID、可见 `Chrome_WidgetWin_1` 与子进程 `app-server` 就绪。

### Layer 4：64 MiB 尾扫与原生无锁续接（`cc-codex-task-continuation.ps1`）
- **状态识别**：从 rollout 文件尾部动态扩展读取（最高 `64 MiB`），识别 `IN_PROGRESS` 与 `FAILED_USAGE_LIMIT`（`task_complete` 且 `payload.error.codex_error_info` 为 `usage_limit_exceeded` / `usage_limit_reached`）。默认排除用户主动取消，多未完成任务同时存在时 fail-closed。
- **防重复回执**：在 `.cc-turn-receipts\` 按 `ThreadId + TurnId` 记录已发送/已验证回执，防止重复触发造成多次续接。
- **桌面端原生续接（`DesktopUiResume`）**：
  1. 向 `Chrome_RenderWidgetHostHWND` 发送 `WM_GETOBJECT`（`0x003D` / `OBJID_CLIENT=-4`）唤醒 DOM UIA 节点树。
  2. 双层会话绑定与侧栏镜像处理：Tier-1 优先从编辑框与发送按钮各自的 UIA 祖先链解析精确线程 UUID（冲突必拒）；Tier-2 在当前 Desktop 未暴露 UUID（状态为 `NONE`）时，要求**新根进程命令行匹配 `codex://threads/<ThreadId>` + 工具栏标题匹配 + `session_index.jsonl` 同名/截断碰撞唯一性校验通过**。`Resolve-CcSidebarSelection` 仅对唯一可证明的目标尝试一次 `ScrollIntoView`；`Get-CcUniqueSelectedRow` 在 `-ForReveal`（双节点离屏）下仍要求双节点 UUID 匹配，在可见选中行旁允许经实时索引唯一校验的不可见未选中隐藏 DOM 镜像。
  3. 聚焦、草稿保护与可选严格输入戳：归一化 `\r\n` 处理空 `ProseMirror-trailingBreak`（`"\n"`）；发现任意非空草稿（含与提示词完全相同的文本）立即返回 `DESKTOP_COMPOSER_NOT_EMPTY` 中止。实时路径默认以直接 UIA 线程/侧栏/草稿/rollout 校验为判据，避免重启聚焦或正常键鼠微动引发 `DESKTOP_LAUNCH_OR_INPUT_CHANGED` 误停；同时保留 `Get-CcDesktopInputSample` / `Update-CcInputGuard` / `Resolve-CcLiveInputStamp` 及显式 `-StrictInputGuard` 开关，用于无人值守严格输入与归属粘滞拒发。
  4. 最多一次提交与闭环验证（支持可控多任务顺序续接）：界面尚未就绪时最多尝试 5 轮（每轮重核原轮次），且仅重试明确标记“尚未写入”的瞬态故障；调用已返回/异常/结果不确定时仅观察回执，绝不盲目重发。持续轮询原 rollout 直到观测到全新 `task_started` / `task_complete` 且 `NewTurnId != OldTurnId`，才写入回执并清除锁存，返回 `SWITCH_RESTART_AND_CONTINUATION_VERIFIED`。当配置开启 `AllowMultipleTasks`（默认上限 `MaxTasksToResume=3`，可在控制中心开关与调整）且处于 `DesktopUiResume` 模式时，Step 10C 先通过首任务深链重启单实例桌面端并核验首任务开启新轮次；第 2/3 个任务经由 `Test-CcEffectiveThreadNavVerified` 在同一桌面根进程内顺序切入目标 `codex://threads/<ThreadId>`，仍要求单根窗口 `RootPid/CreatedUtc` 连续、工具栏标题匹配、`session_index.jsonl` 无同名碰撞且侧栏唯一选中后才依次提交与验收，避免重开桌面端中断首个已在运行的新轮次；若任意后续任务存在标题碰撞或未通过验证，立即对该条安全止损并报告部分成功结果，绝不误发错会话。

- **备用 CLI 模式（`ExecResume`）**：默认自动路径使用只读可退出的 `codex.exe -a never -s read-only exec resume --skip-git-repo-check <ThreadId> -`（提示词仅走 stdin，不持有交互窗口），由 `Wait-CcReadOnlyCli` 与 `Test-CcCliRelease` 严格验证 CLI 正常退出并无其他写入进程后才恢复重启桌面端；手动独立入口保留 `-InteractiveCli`（附加 `--no-daemon`，降低共享守护进程残留锁概率），避免自动与手动模式混用。控制中心提供「强停 CLI 解锁」按钮（`Get-CcBlockingCodexCliProcesses` / `Stop-CcBlockingCodexCliProcesses`），仅针对当前会话、精确匹配进程名与创建时间的 `codex.exe ... resume ...` 进程执行确认后强停，严格隔离桌面端 `ChatGPT.exe`、`app-server` 及 `app-server-daemon`。

## 3. 离线测试覆盖矩阵（共 1,572 项断言）

所有测试仅使用临时目录、内存对象与纯虚构 `.invalid` 数据，可通过 `.\run-tests.ps1` 一键复现：

| 测试套件 | 断言数 | 主要覆盖内容 |
| --- | ---: | --- |
| `cc-codex-scheme-c.offline.tests.ps1` | 115 | 配置严格校验与原子写、3 线程并发日志轮转与邮箱脱敏、UTF-8 跨块/截断/重写偏移校验、`TriggerEventKey` 监听器→主控契约、双信号与周额度忽略、去重/冷却/锁存/互斥、预检失败短退避与 `USAGE_LIMIT_EXCEEDED` 升级、临时目录真实 `FileSystemWatcher`、任务名与 `Principal.UserId` 归属回归、控制中心「强停 CLI 解锁」PID 身份过滤、多任务配置字段严格校验与旧版配置向后兼容 |
| `cc-codex-auto-switch-and-restart.offline.tests.ps1` | 551 | 额度门闸、`-ForceCheck`、联动候选下限、Dry-Run 默认保护、切卡前二次进程树复查与 Snapshot 3 无导航复核、页面细分错误码、切卡失败锁存与不重启、第二来源路径核验与 5 次整树重采样、`Test-CcPredatesParent` PID 复用防误判、精确 CIM 时间戳与 `CodexPrimaryRuntime`/`conhost.exe` 身份隔离、事件源绑定与同轮次演进、0 任务安全切号重启、动态模块加载隔离、`MultiTaskPolicy` (`Block` / `ResumeLatest`)、只读自动 CLI 退出门闸、`DesktopUiResume` 多任务全部纳入与上限门闸、切前/切后并发阻止与同线程 CLI 冲突检测 |
| `cc-codex-task-continuation.offline.tests.ps1` | 681 | 64 MiB 尾扫与有界字节读、`FAILED_USAGE_LIMIT` 识别、主动取消排除、多任务歧义 fail-closed、最多一次提交与防重回执、双层 UIA/深链 UUID 校验、窗内顺序切会话导航核验与独立每轮回执、部分成功结果精确归因、`ScrollIntoView` 揭示与可见选中行隐藏 DOM 镜像判定、`session_index.jsonl` 同名与截断标题碰撞拦截、反引号/双省略号工具栏标题兼容、ProseMirror `\r\n` 与相同草稿拒绝、`Update-CcInputGuard` / `Resolve-CcLiveInputStamp` 粘滞拒发矩阵、只读可退出自动 CLI（`Wait-CcReadOnlyCli` / `Test-CcCliRelease`）与独立 `-InteractiveCli --no-daemon` 分离、零隐私泄漏 |
| `cc-codex-candidate-card-map.readonly.offline.tests.ps1` | 152 | 唯一匹配、全/半角原字面保留、拒绝短后缀猜测、重复与脱敏绑定拒绝、跨快照漂移检测、`0–100` 有效读数阈值联动筛选、空池单次重试、托盘恢复 HWND/PID 身份守卫与 WebView2 稳定采样、零邮箱泄漏 |
| `cc-codex-card-switch-windowfix.probe.offline.tests.ps1` | 73 | Tauri 窗口唯一筛选（0/多窗/IPC 辅助窗/最小化/隐藏/错误页签）、恢复窗口持续 HWND/PID 校验与 Codex 卡页状态守卫 |

## 4. 已知限制与升级注意事项

- 若 OpenAI Codex Desktop 或 CC Switch 未来大版本变更 UI 控件类名/文本结构，脚本会按 Fail-Closed 策略停止而不会盲目点击；请在客户端大版本更新后先运行 `-ForceCheck` 验证。
- 离线测试不能替代真实桌面 UI、真实账户额度与长周期 Windows 调度验证；任何变更应先在隔离目录完成验证后再用于日常环境。
