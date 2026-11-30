# 现有功能与回归清单（TodoNotch）

## 文档版本记录

| 版本/任务标识 | 北京时间（+08:00） | 变更摘要 | 影响功能 | 原因及需求来源 | 适用代码版本与环境 | 验证状态 |
|---|---|---|---|---|---|---|
| `v0.2-design` (`20261124-1836`) | 2026-11-24 18:36 +08:00 | 建立现行原型基线（`F-BASE-01 ~ 02`）与 v1 规划回归清单（`AC-01 ~ AC-15`） | 全部功能 | 需求 `20261124-1748` + 设计 `20261124-1836` | 原型运行于 macOS arm64（2026-11-24） | 基线已验证，v1 待实施 |
| `v1.0-impl` (`20261125-0815`) | 2026-11-25 08:15 +08:00 | v1 全部 4 个增量实现完成并实机运行 `TodoNotch.app`（`PID 94661`），更新各项 AC 验证状态 | `AC-01 ~ AC-15` | 设计 `20261124-1836` 闭环实施 | macOS arm64 Swift 6.4.2 | `swift test` 7/7 通过，`scan_todos.py --self-test` 通过，实机自动发现 22 任务；SMTP/Webhook 真实发信与双屏肉眼观感待用户现场体验确认 |
| `v1.1-parsers` (`20261125-0856`) | 2026-11-25 08:56 +08:00 | 新增 Claude、WorkBuddy（真实 `workbuddy.db` 只读）、ZCode（`db.sqlite` + `v2` JSON 只读）定时任务及近 7 天执行记录解析；工具分类筛选与 18 种动态表情已上线 | `AC-06`, `AC-07`, `AC-14` | 用户追加 Claude/WorkBuddy/ZCode 解析与 Lmemory 绿点验证 | macOS arm64 Swift 6.4.2 | `swift test` 8/8 通过（含三工具真实表结构只读用例），实机 `TodoNotch.app` 已重载 |
| `v1.3-ui-i18n` (`20261125-1142`) | 2026-11-25 11:42 +08:00 | 落地方案 A（精密暗炭顶光舱）全页面重设计与动态交互组件（滑动 Tab/筛选滑块、7 天节律点阵、时间线展开、5s 进度条、三态保存按钮、`Reduce Motion` 降级）；新增 IP 归属地默认语种初始化与手动中英文切换 | `AC-20 ~ AC-23` | 需求 `20261125-1106`（`REQ-007`、`REQ-008`）与选型 `design.md`（方案 A） | macOS arm64 | `swift test` 全部通过，Release 打包与实机重启验证；真实弹窗动态观感待用户现场操作确认 |
| `20261126-desktop-dispatch` | 2026-11-26 11:01 +08:00 | 未完成页逐行启停，保留原生会话，定时任务历史跳转桌面详情 | AC-DESKTOP-01 至 03 | 11-26 用户确认的三项修复 | macOS arm64 本地开发版 | 6 项定向测试通过，Antigravity 一键定位未通过 |
| `20261126-desktop-followup` | 2026-11-26 11:48 +08:00 | 补记父进程退出、迟到回执、本轮回复隔离和早午班详情 | AC-DESKTOP-01 至 03 | 11-26 早午班 14:31 和四项 P2 复验 | macOS arm64 本地开发版 | 10 项定向测试通过，14:31 桌面详情实测通过 |
| `20261126-retention-filter` | 2026-11-26 12:58 +08:00 | 补记待确认裁剪验证边界与 14:31 刷新验收 | AC-DESKTOP-02、03 | 用户要求修复剩余两项 P2 | macOS arm64 本地开发版 | 14:31 最终构建复验通过 |
| `20261126-completion-toast` | 2026-11-26 13:24 +08:00 | 执行成功横幅使用绿色对勾 | AC-09 | 用户要求完成时去掉截图中的机器人表情 | macOS arm64 本地开发版 | 同一真实成功记录回放通过，机器人状态定向测试通过 |
| `20261126-search-replace` | 2026-11-26 14:00 +08:00 | 修复筛选串拼接，复验早午班 14:31 一键定位 | AC-DESKTOP-02 | 用户要求使用真实数据连续复验三次 | `a8ac84f`、`e923f63` 加本次修复，macOS arm64 Release | 连续三次通过 |
| `20261126-desktop-navigation-feedback` | 2026-11-26 21:35 +08:00 | 补记桌面定位终态、失活状态和快速切换的验收 | AC-DESKTOP-02 | AC-DESKTOP-02 回归整改 | macOS arm64 本地源码 | 7 项定向单测通过，桌面待验 |
| `20261127-reliability-ui-polish` | 2026-11-27 09:10 +08:00 | 修复待办写回按 `todoKey` 校验（忽略已勾选 `- [x]`）与收件箱延后至 SQLite 落盘成功后再删文件，并完成深色锁定、首击直达、双对勾消歧、Tab 1 角标对齐、设置吸底保存条与无运行记录任务桌面定位按钮 | `F-BASE-02`, `AC-13`, `AC-20 ~ AC-23`, `AC-DESKTOP-02` | P1 数据可靠性修复与 UI P0 打磨 | macOS arm64 本地源码 | 12/12 定向单测及 Release `TodoNotch.app`（`6.3M`）编译签名通过；桌面 UI 与 AC-DESKTOP-02 实机复验待执行 |
| `20261127-cert-and-ac-desktop-02` | 2026-11-27 10:17 +08:00 | `build-app.sh` 默认改用本地固定证书 `TodoNotch Local Dev` 签名，同步更新 `/Applications/TodoNotch.app` 后验证重编译免重授权；`DesktopNavigationRules.decideRows` 修复 ID 前缀重叠（早午班/晚班）误判多候选问题 | `AC-DESKTOP-02` | 用户确认固定签名并实机复验 `AC-DESKTOP-02` | macOS arm64，`/Applications/TodoNotch.app`（`PID 17023`） | `DesktopNavigationTests` 8/8 通过；Antigravity 普通会话页点击早午班 14:31 实测打开 `/sidecars/x-ai-vertical-daily?q=x-ai-vertical-daily`（OSLog 与 `audit_logs id=28` 均为 `opened`） |
| `20261127-codex-scheduled-tasks` | 2026-11-27 11:12 +08:00 | 补全 Codex 近 7 天多条运行历史、`in_progress`/`cancelled` 状态映射、`NULLIF` 空摘要回退与 TOML 单引号/行尾注释解析，新增 `testCodexScheduledTaskDiscoveryAndDBRuns`、`testCodexScheduledTaskSpecExtractionAndFallbacks` | `AC-06`, `AC-07`, `AC-DESKTOP-01`, `AC-DESKTOP-02` | 完善 Codex 定时任务功能与测试，并完成真机全链路验收 | macOS arm64，`/Applications/TodoNotch.app`（`PID 34669`） | 15/15 定向单测与 Release 打包签名通过；实机自动发现 `codex:automation`、空态及历史桌面深链均 `accepted` 唤起 `com.openai.codex`，运行中停止干净落为 `stopped` 并保留会话 `01a21afc-16ba-77f1-be2a-fe2d9ef92e4d`（原线程忙时自动 fork），`automation.toml` 零修改 |
| `20261127-todo-completion-polling` | 2026-11-27 12:00 +08:00 | 新增每 5 分钟后台轮询与多 CLI 回退链（`codex → claude → pi → opencode → cursor → grok → qoder → antigravity`）只读核验未完成待办，基于证据指纹去重并仅在高置信整条闭环时安全写回 `每日待办.md` | `F-BASE-02`, `AC-09` | 用户要求每 5 分钟轮询检查「未完成」列表中是否已有实际完成的条目并更新状态 | macOS arm64，`/Applications/TodoNotch.app`（`PID 55420`） | 5/5 定向单测（`testTodoCompletion*` 等）与 `scan_todos.py --self-test` 通过；实机 `/Applications/TodoNotch.app` 触发 `codex exec --ephemeral -s read-only` 核验 16 条有更新的待办并持久化指纹，无变更零调用，未误标复合待办 |
| `20261127-scan-codex-commentary` | 2026-11-27 13:47 +08:00 | 修复 Codex 原始会话补读把进度消息写成答复 | `F-BASE-01` | 本地真实入口故障复查 | `59546bc` 加本地修复，macOS arm64 / Python 3.12.13 | 改前仅有进度的真实会话答复 106 字符，改后为空；已完成会话的答复哈希一致 |
| `20261127-failure-retry` | 2026-11-27 16:46 +08:00 | 增加失败原因、事件重试及隔离回归 | AC-RETRY-01 至 04 | TASK-TODONOTCH-RETRY-DEV | `cf39e17` 加本轮本地差异，macOS arm64 | 隔离构建与 41 项定向测试通过，桌面与真实送达待验 |
| `20261127-blue-violet-ui` | 2026-11-27 18:08 +08:00 | 记录蓝紫状态机、机器人绘制、设置交互及 Webhook 保存校验 | AC-01、AC-02、AC-03、AC-12、AC-UI-20261127 | TodoNotch-UI-Impl · 蓝紫方案 | 本地 Release，macOS arm64 | 定向测试 20 项通过，桌面待验 |
| `20261127-recovery` | 2026-11-27 18:48 +08:00 | 关闭桥接恢复及未提交推送设置缺口，增加本机隔离验收入口 | AC-UI-20261127、AC-RETRY-04、API-PUSH-02 | TodoNotch-UI-Impl R9–R11 | 本地 macOS arm64 | 27 项定向测试通过；签名、实机验收状态见本轮交接 |
| `20261129-agy-running-log` | 2026-11-29 17:11 +08:00 | Antigravity 定时任务兼顾 `Triggering command` 与异步 `agentapi new-conversation` 启动后的 `brain/<conversationId>/.../transcript.jsonl` 实时在途判定（在途期间暂缓产出完成事件，`Shutting down`/`Scheduler started` 或超过 10 分钟静默自动解除）；修复定时任务列表行被已被新定时运行超越的旧 `todo_dispatches` 徽标覆盖及外部运行中不显示 `运行中` 徽标的问题；空配置用例改查 `failureCode` | AC-RETRY-04、AC-08、AC-09 | 2026-11-29 审查修复与 17:00 晚班实机验收 | 本地 Release `/Applications/TodoNotch.app`（`PID 38387`），macOS arm64 | 4 组测试 83/83 通过；17:00:09 晚班会话 bd7f72a7 触发后 17:00:26–17:08:14 全程准确保持 running 且零提前误报，17:08:26 收尾后自动恢复 success 并写入完成事件。`x-ai-vertical-daily-evening` 左侧竖条变天蓝，点击播放提示「任务正在执行」且零新增派发，完成事件为 `11-29 17:00 执行完成`（顶部胶囊因库内 8 条未读 `attention` 按 `AC-02` 优先级保持琥珀色） |
| 20261129-todo-cross-session | 2026-11-29 16:18 +08:00 | 同轮进行消项、进行中注记和新项目发现 | F-BASE-01 / F-BASE-02 | 用户确认三项 A 规则 | macOS arm64，本地工作区 | 46 项 Swift 和 Python 自测通过，独立复查 PASS，签名安装与启动/手动轮询实测通过 |
| 20261129-codex-todo-feedback | 2026-11-29 | 待办运行状态及 Codex 原会话跳转反馈 | 普通待办 | Codex 待办执行状态与锁提示 | macOS 本地 | 定向测试结果见下文 |
| `20261129-unread-attention-clear` | 2026-11-29 17:38 +08:00 | `SQLiteStore.listUnreadAlertEvents` 统一全表查询未读 `missed`/`error`/`attention`（突破 80 条缓存截断）并作为 `unreadAlertEvents` 与 `RobotStateMachine` 的唯一数据源；未完成页告警区新增琥珀色 `attention` 卡片、单条已阅及顶部「全部已阅」按钮，顶栏告警胶囊直达未完成页 | AC-02、AC-UI-20261127 | 修复未读 `attention` 无已读入口导致顶部胶囊常驻卡在琥珀色 | 本地 Release `/Applications/TodoNotch.app`（`PID 1060`），macOS arm64 | 4 组测试 84/84 通过；实机点击单条打勾（`8 → 7`）与「全部已阅」（`7 → 0`）后胶囊恢复蓝紫工作量脸，启动「每日 9 点跨项目待办提醒」期间顶部胶囊与面板头部机器人均变天蓝，停止后回归蓝紫 |
| `20261130-stale-todo-autocomplete` | 2026-11-30 18:02 +08:00 | 新增可配置「待办超时消项」设置（默认开启、2 天，范围 1–7 天，步进器 + 输入校验与 SQLite 持久化）；后台在启动第 1 个 tick、每 60 秒、文件变更、手动刷新与保存设置时，基于全部关联会话 mtime、派发时间、来源尾注日期与无日期首次发现时间检查未完成个人及项目待办，加锁自动勾选并记入 `audit_logs` | `F-BASE-02`, `AC-UI-20261127` | 用户要求支持可配置未推进待办超时自动消项 | macOS arm64 本地工作区 | `TodoStale|BlueVioletUITests|TodoCrossSessionPollTests|TodoNotchRecoveryTests` 42/42 通过；独立验签与隔离弹窗渲染待 `@verifier` 复核 |

---

## 1. 现行已实现功能（必须保留且不得回归）

| 功能 ID | 模块与入口 | 当前行为与边界 | 历史缺陷与防回归要点 | 回归命令与最近验证 |
|---|---|---|---|---|
| `F-BASE-01` | [scan_todos.py](../scan_todos.py) | 优先读 Lmemory 会话摘录 + 截断/未同步会话原始日志末段补读（`ASK_CLIP=2000`, `ANSWER_CLIP=2500`）；首次 7 天建池、此后按 `state.json` 增量扫描；支持 `--sync-lmemory`、`--out`、`--commit`、`--notify` | ① 曾因 `ASK_CLIP=400` 与只看末轮空回复漏掉 GEO 报告挂起待办（`82252200`）；② 曾因 `TAIL_BYTES=320KB` 漏抓长工具链会话；③ 曾因 `glob` 顺序覆盖跨天摘录 | `python3 scan_todos.py --self-test`（2026-11-24 `SELF_TEST_OK`） |
| `F-BASE-02` | `TodoNotch.app`（[Sources/TodoNotch/main.swift](../Sources/TodoNotch/main.swift)） | 原生 Swift 应用，监听 `每日待办.md` 与 `.trigger`，勾选复选框直接写回原文件；开机自启 `local.libo.todo-notch.plist` | ① 曾因 `y` 偏移下探遮挡应用标题栏；② 曾因 `earWidth=96` 遮挡右侧菜单栏图标；现已修正为 `y=frame.maxY-notchHeight`、`earWidth=30`（当前） | `swiftc -O ...` 编译通过 + `launchctl` 加载运行（2026-11-24） |

`F-BASE-01` Codex 补读回归：用日常扫描命令 `python3 scan_todos.py --out <临时目录>/scan.json`。在 `source: raw-tail` 的会话里，只含 `commentary` 的最后一轮应保留问题且答复为空。有 `final_answer` 的对照会话应保留最终答复。旧式 `event_msg.agent_message` 中显式标记的 `commentary` 同样排除。

---

### 五分钟跨对话轮询

- 启动第 15 秒、其后按 100 个 3 秒计时周期和手动刷新触发。两栏都可自动勾选整条高置信完成项。进行中部分完成只更新原句后的 `〔进展：…〕`，已验证的新会话来源放在最后供 ▶ 续跑。
- 新开启且明确有后续的项目只写入「进行中 / 未收尾项目任务」。与当前、已勾选及近期消项去重。空清单可发现，缺文件时跳过。没有有效新证据且没有重试时不调用模型。
- 定向命令为 `python3 scan_todos.py --self-test` 与 `swift test --filter 'TodoCrossSessionPollTests|TodoCompletion|RetryExecutionTests'`。覆盖跨日期归属、最新来源、第二轮零调用、旧响应和人工/执行中保护。Swift 与 Python 争抢同一文件锁的验证在临时文件进行。

本机安装验收（2026-11-29）：启动轮询核验 7 条，为其中 3 条更新进展注记。手动刷新核验 3 条，清单没有额外变更。约五分钟后的周期轮询核验 3 条并再次更新其中 1 条已有注记，三轮 SQLite 审计状态均为 OK。验收对应 SQLite 审计记录 36、37、38。

## 2. v1 待实施回归与验收清单（均标待执行）

| AC ID | 对应 REQ | 验证方式 | 核心断言与禁止副作用 | 当前状态 |
|---|---|---|---|---|
| `AC-01` | REQ-001 | LIVE-PATH（内建刘海屏） | 胶囊底边与 `32pt` 菜单栏齐平（0px 下探），单侧耳翼 `<= 32pt`，不覆盖右侧图标 | 待实施 |
| `AC-02` | REQ-001 | UNIT + LIVE-PATH | 漏跑 > 报错 > 关注 > 运行 > 成功 > 普通待办分档。勿扰和减少动态效果冻结轮换 | 定向单测通过，真机待验 |
| `AC-03` | REQ-001 | LIVE-PATH（双屏） | 两屏常驻胶囊零跳屏；焦点在外接 2K 屏时弹窗仅落外接屏；合盖切换无崩溃 | 待实施 |
| `AC-04` | REQ-002 | REAL-DATA-DRY-RUN / 隔离目录 | 已有 Vault 幂等复用不被覆盖，改前生成备份文件 | 待实施 |
| `AC-05` | REQ-002 | SYNTHETIC（只读文件） | 单 Agent 受限/含注释不阻断其余 Agent，原文件无损且界面给修复指引 | 待实施 |
| `AC-06` | REQ-003 | REAL-DATA-DRY-RUN | 准确发现本机 Antigravity 4 个 + Codex 18 个（1 ACTIVE/16 PAUSED） | 待实施 |
| `AC-07` | REQ-003 | SYNTHETIC（临时任务） | 新增定时任务 10 秒内自动出现，原配置 SHA-256 零修改 | 待实施 |
| `AC-08` | REQ-003 | UNIT（模拟休眠时钟） | 剔除休眠时长 + 唤醒 5 分钟宽限期；运行中不误报漏跑 | 待实施 |
| `AC-09` | REQ-004 | LIVE-PATH | 5 秒轻提示不抢编辑器焦点。5 秒内并发 3 条合并展示，无重叠闪烁。同时存在逾期事项时，执行成功横幅左侧显示绿色对勾。 | 图标已通过本地 inbox 回放验证。2026-11-26 13:20 的「X 工作日双轨智能回复」真实成功记录在旧版显示哭脸，在新版显示绿色对勾。焦点和合并仍待验收。 |
| `AC-10` | REQ-004 | LIVE-PATH + STATIC | SMTP 授权码与完整 Webhook URL 仅存 Keychain，磁盘/日志零明文泄露 | 待实施 |
| `AC-11` | REQ-004 | SYNTHETIC（断网） | 断网时本地浮窗正常弹出，外部推送标失败可重试，不阻塞 UI | 待实施 |
| `AC-12` | REQ-005 | UNIT（时钟注入） | 勿扰 `22:00-08:30` 在 `23:30` / `07:15` 屏蔽弹窗与外推，保留机器人色+静音标 | 待实施 |
| `AC-13` | REQ-005 | SYNTHETIC（缺失文件） | 点击已删产出文件给出内联提示，应用不闪退 | 待实施 |
| `AC-14` | REQ-005 | SYNTHETIC（状态变更） | `夜间维护.md` 为 `nightly: failed` 时健康栏 10 秒内变红并可一键打开 | 待实施 |
| `AC-15` | REQ-004 | REAL-DATA-DRY-RUN | GEO 样本 `82252200` 的长提问与挂起待办完整保留不截断 | 已在原型 `scan_todos.py` 验证，v1 集成后复验 |

## 2026-11-26 桌面执行回归

| 验收 | 操作与通过条件 |
|---|---|
| `AC-DESKTOP-01` | 从 TodoNotch 启动任务，等进度回复后停止。在 Codex 或 Antigravity 桌面原会话中读到用户消息、进度回复和中断状态。 |
| `AC-DESKTOP-02` | 展开现有定时任务，从其历史点击「在桌面应用打开定时任务」，核对 Agent 桌面打开的是同一任务详情。 |
| `AC-DESKTOP-03` | 「待处理」及「进行中」各选一条未完成待办，逐行启动后停止，刷新后仍显示真实终态。已有批量执行沿用同一入口。桥接失联时保存待确认且不推送，收到真实终态后纠正原执行历史。 |

定向回归使用 `swift test --filter 'CoreTests/(testCodexAppServerCancelSendsInterruptAndKillsTree|testCodexAppServerProtocolParsers|testAntigravityBridgeRoutingAndFallbackProcessTreeKill|testAntigravityBridgeHealthAndResultParsing|testStoppedStatusCompletionCuesAndProcessCancellation|testTodoDispatchSQLitePersistence)'`。

本机验证记录（2026-11-26）：两条临时真实待办均从未完成页启动并停止，状态读回为已停止。Codex 桌面会话与 automation 详情由用户确认，Antigravity 会话由桌面和原生回执核对。已授权后的 Antigravity 历史按钮尚未稳定定位到早午班详情。临时待办已移除，测试会话保留。

### 14:31 详情及四项 P2 复验

- 从 Antigravity 普通会话页出发，点击 TodoNotch 的 11 月 25 日早午班 14:31 历史跳转按钮，检查实际详情地址为 `/sidecars/x-ai-vertical-daily`。
- SQLite 回归覆盖同 ID 待确认记录改为停止、普通待办无历史时补写成功记录，以及重复恢复不产生第二条历史。Codex 回归覆盖 app-server 父进程退出时，继承管道的子进程仍被清理。Antigravity 回归覆盖旧回执缺少证据、以及读取本轮回复时屏蔽同一会话的前后轮次。

- 本轮补测包含父进程退出后持续写 stdout 的真实子进程和同任务 A/B 两轮迟到回执，10 项 Swift 定向测试通过。用 14:31 的真实日志行验证了 CRLF、无尾换行的字节位置和旧轮次拒绝。移除旧的 `/Applications/TodoNotch.app` 授权项并开启项目目录版权限后，从 Antigravity 普通会话页点击 TodoNotch 的 11 月 25 日早午班 14:31 历史按钮，实测打开「X 每日 AI 垂直直发（早午班 09:30/11:30）」详情，实际地址为 `/sidecars/x-ai-vertical-daily?q=x-ai-vertical-daily`。

### 待确认记录与列表刷新

- 待确认关联记录应跨越普通历史的 500 条上限及 30 天期限，迟到回执处理后恢复普通保留规则。按用户要求只使用现有真实数据。本机有 57 条历史和 0 条待确认关联记录，验收采用只读 SQL 执行计划及独立复审，未复现 500 条负载。
- Antigravity 先出现本次清空查询的无匹配标记，再按目标任务 ID 筛选。北京时间 13:16，从 Antigravity 普通会话页点击 11 月 25 日早午班 14:31 历史按钮。最终构建实际打开 `/sidecars/x-ai-vertical-daily?q=x-ai-vertical-daily`，详情 ID 为 `x-ai-vertical-daily`。复验前观察到 Antigravity 会将空列表提示分段暴露，兼容后已复审并核对最终构建。

### 搜索框查询值替换

- 仅含 `a8ac84f` 和 `e923f63` 的干净构建曾将临时查询和目标 ID 拼在一起，导致结果为空。修复后通过辅助功能接口替换搜索框的整个值，并继续核对实际筛选结果和详情地址。
- 仅用两次提交加本次修复构建 Release 应用。从 Antigravity 普通会话页点击 2026-11-25 14:31:47 的同一条真实历史记录，三次分别于北京时间 13:59:18、13:59:41、14:00:03 打开 `/sidecars/x-ai-vertical-daily?q=x-ai-vertical-daily`，详情 ID 均为 `x-ai-vertical-daily`。三次均只打开详情。

### 桌面定位失败反馈与取消

- 从已有定时任务的执行记录点击桌面跳转。核对 Antigravity 详情 ID、改名后的同 ID 定位，以及同名多候选时保留精确筛选和前台轻提示。用英文、中文界面各核对空结果。
- 核对自动失活后定位继续，成功或失败后的胶囊首次点击展开主浮窗，Esc、收起、胶囊关闭或改点另一个任务可停止旧导航。权限提示可关闭并直达辅助功能设置。后续正常执行轻提示能显示。
- `swift build` 与 `swift test --filter DesktopNavigationTests` 已通过。浮窗焦点、真实 AX 树、Codex 详情及审计读回待桌面验收。

## 失败原因与再次尝试

| 验收 | 操作与通过条件 |
|---|---|
| `AC-RETRY-01` | 四处使用同一失败事件展示原因和指引，保留日志和桌面入口。在未启动的本机失败上使用「再次尝试」。从近期历史和告警同时操作，只产生一条子轮。 |
| `AC-RETRY-02` | 对已开始的失败和启用独立调度的失败检查确认文案。取消零派发。已运行、排队、停止、漏跑、等待用户、待确认、删除、完成以及外部原生失败均不能从该事件重试。 |
| `AC-RETRY-03` | 成功或失败后刷新和重启，原事件与新事件可区分。原事件状态、时间、原因保持，失败子轮可以继续尝试。丢回执保持待确认且不自动重发。 |
| `AC-RETRY-04` | v2 临时库升级至 v3，旧行新增列为空。锁繁忙、写库失败、已有新轮、目标失效和外部排队时零派发。已读、7 天查询、停止和重发通知保留原用途。 |

隔离验证使用 `swift test --filter 'RetryExecutionTests|CoreTests/(testSQLiteIdempotencyAndValidation|testTodoDispatchSQLitePersistence|testRecoveredAntigravityDispatchHistory|testLateAntigravityHistorySurvivesRetryingSameTask|testAntigravityBridgeHealthAndResultParsing|testAntigravityBridgeRoutingAndFallbackProcessTreeKill|testCodexAppServerCancelSendsInterruptAndKillsTree|testCodexAppServerStopAfterParentExitWithWritingChild|testPendingInboxDeletesOnlyAfterSQLitePersistence|testCodexScheduledTaskDiscoveryAndDBRuns|testClaudeWorkBuddyAndZCodeDiscovery|testMissedRunCalculatorSleepAndRunningProtection|testTaskDiscoveryInboxAndLmemoryHealth|testScheduledTaskSpecExtractionAndAntigravityLogUTF8Tail)'`。四处实机交互、当前安装版升级、原生 Agent 与真实 Webhook 仍待单独验收。

本轮在临时 SQLite 和替身进程上通过 41 项定向测试。另通过 `swift build`、`node --check scripts/agy_bridge_sidecar.mjs` 和 `git diff --check`。

## 蓝紫浮窗与机器人（AC-UI-20261127）

- 机器人取个人和项目未完成合计，按 0、1–5、6 条及以上分档。普通待办正文日期不触发告警。实际执行异常和关注状态优先。三处位置使用共享相位，每 12 秒顺序切换。勿扰叠月亮。系统减少动态效果和勿扰均固定主脸。
- 打开主浮窗后用三个胶囊核对跳转，以中英文切换确认名称。往返设置页核对首组可见、正文独立滚动、保存条与底栏固定，检查下拉当前项、键盘焦点及 Esc 逐层处理。保存后重开核对持久化值。
- 设置「测试推送」入口在勿扰时间、URL、Keychain 保存或 SQLite 写入错误时停止发送。可编辑的校验错误会定位到相应字段。在隔离数据和替身上核对，真实外推需另行授权。
- SQLite 中间配置字段失败时，旧配置和旧地址保留，发送替身调用为零。重开后有效桥接 `starting` 保持原脸，`running` 回执按当前派发写回后显示天蓝扫描。均已在隔离条件下验证。
- 恢复轮实测两项历史缺口。桥接心跳先过期再恢复，当前属主的同轮 `running` 回执恢复运行表情，异属主、旧派发和终态受到保护，停止令牌仍按原轮处理。凭据写入后、SQLite 提交前强制终止子进程，重开后三种推送入口均使用旧已提交地址。发送由替身捕获。
- 保存为关闭时，未保存和保存失败的开启草稿均为零推送。隔离启动下，用第二个临时 Vault 验证路径草稿修改后，语言切换及勾选仍作用于原隔离样本。
- 一键部署只在启动时保存选中的 Vault。部署期间另存的路径在部署完成及重新打开时仍可读回。定向用例使用两个临时 Vault 与部署替身。
- 离屏渲染已核对外接胶囊 86 pt 下 0 的绿色对勾、99、100 与四位数。刘海和外接的实际 0 px 下探、裁切、两屏切换和 VoiceOver 待真机验收。

## Codex 普通待办的执行状态与会话跳转

- 真实未派发样本显示「未执行」和播放图标。已开始且有确认终态的 Codex 待处理样本显示「本轮已结束 · 待处理」，右侧直接打开原会话。仍待用户处理的派发保留占用保护，允许再次执行的历史条目使用再次执行图标。待确认记录使用既有待确认口径。文案、悬停和无障碍名称支持中英文。
- 在「微信表情包」真实样本卡片右侧或对话抽屉点击「在 Codex 打开」。核对 TodoNotch 跳转提示、同一桌面会话及历史。不重新派发，不创建聊天分支。若桌面仍残留写入冲突提示，使用客户端「重试」。
- `swift test --filter 'CodexTodoFeedbackTests|DesktopNavigationTests|RetryExecutionTests/(testLegacyUnconfirmedFailureBlocksManualAndRetryAndSurvivesTrim|testSameParentAcrossConnectionsAndEntrypointsLaunchesOnce)'` 覆盖卡片、桌面链接、待确认及重复派发保护。改前实机验证由电脑操作工具拒绝读取 Codex 桌面窗口，有旧锁记录和装机资源证据，未确认同路由是否自动重试。
- 本机回查：14 项过滤测试零失败。17:09 的签名运行包含本轮已审增量。电脑操作实测 A/B 同屏区分，A 的原会话入口显示运行已结束及重试指引。验收前后 A 的派发记录和审计条目一致。Codex 桌面窗口的工具权限受限，原会话历史及「重试」读回待核对。

## 待办超时自动消项

- 设置页新增「待办超时消项」分区（默认开启、阈值 `2` 天，支持 `1–7` 天整数输入与 `-` / `+` 步进调整）；非法输入定位到 `.todoAutoCompleteDays` 并阻断 SQLite 写入，关闭开关时不阻塞保存且按 `1–7` 夹逼，保存有效设置后立即触发检查。
- 范围覆盖未完成的个人与项目待办，跳过 `running` / `stopping`、重复 key 及已勾选条目；最近活跃时间取同项目派发记录与全部关联会话（transcript 优先、摘录回退）最新 mtime、来源尾注日期（排除正文日期）及手动无日期条目的首次发现时间（`todo_first_seen_at`）。写回复用 `TodoMarkdownFile.update` 文件锁与运行时复核，仅在非勿扰下展示轻提示并写入 `todo_stale_auto_complete` 审计日志。
- 定向命令：`swift test --filter 'TodoStale|BlueVioletUITests|TodoCrossSessionPollTests|TodoNotchRecoveryTests'`（42/42 通过，含 `TodoStaleCoreTests` 7 项与 `TodoStaleUITests` 6 项及中英文设置页 `ImageRenderer` 离屏渲染）。
