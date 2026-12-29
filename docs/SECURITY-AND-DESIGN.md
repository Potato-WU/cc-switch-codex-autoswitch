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
  - **心跳诊断与互斥退避队列**：监听器写入 `HeartbeatVersion=1`，空闲每 15 秒刷新状态时间戳与阶段信息，控制中心据此实时区分 `RUNNING` / `BUSY` / `SUSPENDED` / `STALE` / `EXITED` / `LEGACY`；当跨进程互斥锁忙或遇并发拒绝（`CONCURRENT_RUN_BLOCKED`）时，在内存中最多暂存 128 个文件的事件游标，每 2 秒重查直至事件产生后 120 秒，并每次重开原文件复核签名、冷却与锁存。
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

### Layer 4：流式超大尾扫、分段兼容与原生无锁续接（`cc-codex-task-continuation.ps1`）
- **状态识别与分段/超大文件支持**：通过 `StreamReader` 流式读取 rollout 文件尾部并逐级扩展（最高 `1 GiB`，避免整块大数组内存分配），识别 `IN_PROGRESS`、`FAILED_USAGE_LIMIT`（`task_complete` 且 `payload.error.codex_error_info` 为 `usage_limit_exceeded` / `usage_limit_reached`）与可配置恢复的中断状态；新增 `Test-CcSameThreadRolloutSuperseded`，仅当严格的分段命名文件 `rollout-...-<ThreadId>_<SegmentId>.jsonl` 与已非恢复态结束的旧段形成零时间重叠交接时允许平滑过渡，其余重复文件继续保持 Fail-Closed（`SCAN_INCOMPLETE`）。默认排除用户主动取消，多未完成任务同时存在时严格受控。
- **防重复回执**：在 `.cc-turn-receipts\` 按 `ThreadId + TurnId` 记录已发送/已验证回执，防止重复触发造成多次续接。
- **桌面端原生续接（`DesktopUiResume`）**：
  1. 向 `Chrome_RenderWidgetHostHWND` 发送 `WM_GETOBJECT`（`0x003D` / `OBJID_CLIENT=-4`）唤醒 DOM UIA 节点树。
  2. 双层会话绑定与侧栏镜像处理：Tier-1 优先从编辑框与发送按钮各自的 UIA 祖先链解析精确线程 UUID（冲突必拒）；Tier-2 在当前 Desktop 未暴露 UUID（状态为 `NONE`）时，要求**新根进程命令行匹配 `codex://threads/<ThreadId>` + 工具栏标题匹配 + `session_index.jsonl` 同名/截断碰撞唯一性校验通过**。`Resolve-CcSidebarSelection` 仅对唯一可证明的目标尝试一次 `ScrollIntoView`；`Get-CcUniqueSelectedRow` 在 `-ForReveal`（双节点离屏）下仍要求双节点 UUID 匹配，在可见选中行旁允许经实时索引唯一校验的不可见未选中隐藏 DOM 镜像。
  3. 聚焦、草稿保护与跨任务输入守卫：归一化 `\r\n` 处理空 `ProseMirror-trailingBreak`（`"\n"`）；发现任意非空草稿（含与提示词完全相同的文本）立即返回 `DESKTOP_COMPOSER_NOT_EMPTY` 中止；多任务批次内共享 `BatchGuard`、`PriorTitles` 与 `PriorSelectionKeys`，一旦检测到键鼠归属异常、窗口变化或前序发送结果不确定，整批立即终止后续导航与写入。
  4. 最多一次提交与闭环验证（支持可控多任务顺序续接）：界面尚未就绪时最多尝试 5 轮（每轮重核原轮次），且仅重试明确标记“尚未写入”的瞬态故障；调用已返回/异常/结果不确定时仅观察回执，绝不盲目重发。持续轮询原 rollout 直到观测到全新 `task_started` / `task_complete` 且 `NewTurnId != OldTurnId`，才写入独立回执。开启 `AllowMultipleTasks`（默认 `false`，安全上限 `MaxTasksToResume=3`、可设 `1..5`）时，附加任务必须满足同账号、上次切换之后、120 秒内且可证明开始/结束轮次的限额失败（若存在独立未锁定运行中任务则阻止切号）；第 2/3 个任务在已验证清空首任务输入栏（含 `ProseMirror` DOM 重渲染实时兜底）后，经 `Test-CcEffectiveThreadNavVerified` 在同一桌面根进程内顺序切入 `codex://threads/<ThreadId>`：若 UIA 暴露 UUID 则严格校对目标 UUID，若桌面端无 UUID 则强制要求唯一索引标题 + 工具栏标题切换且有别于已接续会话 + 侧栏 `SelectionKey` 实际发生未曾见过的切换（并允许长侧栏触发只读 `ScrollIntoView`），结果严格分开统计自动成功、外部恢复、跳过与未验证。

- **备用 CLI 模式（`ExecResume`）**：默认自动路径使用只读可退出的 `codex.exe -a never -s read-only exec resume --skip-git-repo-check <ThreadId> -`（提示词仅走 stdin，不持有交互窗口），由 `Wait-CcReadOnlyCli` 与 `Test-CcCliRelease` 严格验证 CLI 正常退出并无其他写入进程后才恢复重启桌面端；手动独立入口保留 `-InteractiveCli`（附加 `--no-daemon`，降低共享守护进程残留锁概率），避免自动与手动模式混用。控制中心提供「停止托管 CLI」按钮（`Get-CcManagedCliTarget` / `Stop-CcBlockingCodexCliProcesses`）：仅读取本套脚本签发的 `cc-codex-cli.owner` 记录并校验 `AppX codex.exe` 路径、命令行结构、`ProcessId`、`SessionId`、精确创建时间（微秒级无模糊窗口）与 SHA-256 签名，确认后在全局管道互斥锁下固定句柄再复核一次才调用 `Kill()` 并等待退出，绝不误杀 `ChatGPT.exe`、`Code.exe` 或守护进程。

## 3. 离线测试覆盖矩阵（共 1,916 项断言）

所有测试仅使用临时目录、内存对象与纯虚构 `.invalid` 数据，可通过 `.\run-tests.ps1` 一键复现：

| 测试套件 | 断言数 | 主要覆盖内容 |
| --- | ---: | --- |
| `cc-codex-scheme-c.offline.tests.ps1` | 211 | 配置严格校验与原子写、3 线程并发日志轮转与邮箱脱敏、UTF-8 跨块/截断/重写偏移校验、`TriggerEventKey` 监听器→主控契约、双信号与周额度忽略、去重/冷却/锁存/互斥、预检失败短退避与 `USAGE_LIMIT_EXCEEDED` 升级、临时目录真实 `FileSystemWatcher`、128 队列延迟重试与 15 秒心跳、控制中心健康状态（`RUNNING`/`BUSY`/`SUSPENDED`/`EXITED`/`STALE`/`LEGACY`）、「停止托管 CLI」`cc-codex-cli.owner` 签名与句柄锁定防误杀、多任务配置严格校验与向后兼容 |
| `cc-codex-auto-switch-and-restart.offline.tests.ps1` | 579 | 额度门闸、`-ForceCheck`、联动候选下限、Dry-Run 默认保护、切卡前二次进程树复查与 Snapshot 3 无导航复核、页面细分错误码、切卡失败锁存与不重启、第二来源路径核验与 5 次整树重采样、`Test-CcPredatesParent` PID 复用防误判、精确 CIM 时间戳与 `CodexPrimaryRuntime`/`conhost.exe` 身份隔离、事件源唯一绑定、多任务附加成员资格（同账号/120s/单轮起止/外部独立运行任务阻断）与计数对账、0 任务安全切号重启、动态模块加载隔离、`MultiTaskPolicy`、只读自动 CLI 退出门闸、同线程 CLI 冲突检测 |
| `cc-codex-task-continuation.offline.tests.ps1` | 836 | 流式超大（`>70 MiB` 跨 64 MiB）尾扫、分段滚存文件 `<ThreadId>_<SegmentId>.jsonl` 单向接替与时间戳重叠拒绝、`FAILED_USAGE_LIMIT` 识别、主动取消排除、多任务歧义 fail-closed、最多一次提交与防重回执、双层 UIA/深链 UUID 校验、无 UUID 客户端标题与 `SelectionKey` 双位移窗内导航核验、独立每轮回执、自动/外部/跳过/未验证分类计数、跨任务 `BatchGuard` 共享拒发、可见选中行旁精确索引镜像放行与 `-ForReveal` 严格限制、`session_index.jsonl` 同名与截断标题碰撞拦截、ProseMirror `\r\n` 与相同草稿拒绝、`Update-CcInputGuard` / `Resolve-CcLiveInputStamp` 粘滞拒发矩阵、只读可退出自动 CLI（`Wait-CcReadOnlyCli` / `Test-CcCliRelease`）与独立 `-InteractiveCli --no-daemon` 分离、零隐私泄漏 |
| `cc-codex-candidate-card-map.readonly.offline.tests.ps1` | 152 | 唯一匹配、全/半角原字面保留、拒绝短后缀猜测、重复与脱敏绑定拒绝、跨快照漂移检测、`0–100` 有效读数阈值联动筛选、空池单次重试、托盘恢复 HWND/PID 身份守卫与 WebView2 稳定采样、零邮箱泄漏 |
| `cc-codex-card-switch-windowfix.probe.offline.tests.ps1` | 73 | Tauri 窗口唯一筛选（0/多窗/IPC 辅助窗/最小化/隐藏/错误页签）、恢复窗口持续 HWND/PID 校验与 Codex 卡页状态守卫 |
| `cc-codex-start-all-timers.offline.tests.ps1` | 33 | `OnlyUnstarted` 与 `AllAvailable` 目标筛选、排除禁用/0%/代理/重复哈希卡、`'111'` 专聊兜底定位与命令行/标题歧义消除、交互式活跃任务放行策略、300 分钟 `resets_at` 回执解析与摘要邮箱脱敏 |
| `cc-codex-health-check.offline.tests.ps1` | 32 | 监听器断连/重复/超时、计划任务禁用/过期/后续恢复消警、安全锁存、孤立 CLI 锁、桌面端崩溃僵尸子进程、限额卡死元数据提取与零正文泄密 |

## 4. 已知限制与升级注意事项

- 若 OpenAI Codex Desktop 或 CC Switch 未来大版本变更 UI 控件类名/文本结构，脚本会按 Fail-Closed 策略停止而不会盲目点击；请在客户端大版本更新后先运行 `-ForceCheck` 验证。
- 离线测试不能替代真实桌面 UI、真实账户额度与长周期 Windows 调度验证；任何变更应先在隔离目录完成验证后再用于日常环境。
