# 接口与事件契约文档（TodoNotch）

## 文档版本记录

| 版本/任务标识 | 北京时间（+08:00） | 变更摘要 | 影响接口/事件 | 原因及需求来源 | 适用代码版本与环境 | 验证状态 |
|---|---|---|---|---|---|---|
| `v0.2-design` (`20261124-1836`) | 2026-11-24 18:36 +08:00 | 建立首份本地触发契约（含开放第三方本地通知入口）与外部 SMTP/Webhook 推送契约 | `API-LOCAL-01`（`.trigger` JSON 事件）、`API-PUSH-01`（SMTP）、`API-PUSH-02`（Webhook） | 需求 `20261124-1748`（REQ-003, REQ-004, REQ-005） | 现行仅支持纯时间戳 `.trigger`；结构化契约为 v1 待实施 | 待实施与验证 |
| `v1.0-impl` (`20261125-0815`) | 2026-11-25 08:15 +08:00 | 已实现 `inbox/` 原子 JSON 投递（`Watchers.swift` + `scan_todos.py`）、纯 Swift TLS 465 SMTP 与 5 平台 Webhook 客户端（`PushDispatcher.swift`） | `API-LOCAL-01`、`API-PUSH-01`、`API-PUSH-02` | 设计 `20261124-1836` 闭环实施 | macOS arm64 | 单元与隔离目录集成测试通过；真实 SMTP/Webhook 发信待用户在设置页填入授权码/URL 后实测 |
| `v1.2-no-smtp` (`20261125-0933`) | 2026-11-25 09:33 +08:00 | 按用户确认移除 SMTP 邮件发送功能（`API-PUSH-01` 废弃），离席推送仅保留 5 平台 Webhook（`API-PUSH-02`） | `API-PUSH-01`（已移除） | 用户决定去掉邮箱发送功能 | macOS arm64 | `swift test` 8/8 通过，`TodoNotch.app` 重载生效 |
| `20261126-desktop-dispatch` | 2026-11-26 11:01 +08:00 | Codex 停止等待原生 turn 终态，Antigravity 桥接新增按 dispatch_id 停止回执，定时任务历史可直达桌面详情 | API-LOCAL-DISPATCH | 11-26 用户确认的三项修复 | macOS arm64 本地开发版 | 两种 Agent 会话已读回，Codex 详情已确认，Antigravity 一键定位未通过 |
| `20261126-desktop-followup` | 2026-11-26 11:48 +08:00 | 定时详情按原生 ID 搜索和回读，Antigravity 回执携带本轮回复位置 | API-LOCAL-DISPATCH | 11-26 早午班 14:31 和四项 P2 复验 | macOS arm64 本地开发版 | 核心回归通过，14:31 跳转实测打开 x-ai-vertical-daily |
| `20261126-retention-filter` | 2026-11-26 12:58 +08:00 | Antigravity 确认识别到空列表后再提交目标筛选，选择唯一匹配项并核对详情地址 | API-LOCAL-DISPATCH | 用户要求修复旧列表误点 | macOS arm64 本地开发版 | 14:31 实机复验打开 x-ai-vertical-daily |
| `20261126-completion-toast` | 2026-11-26 13:24 +08:00 | 核对成功事件的横幅图标调整，事件契约沿用现有定义 | API-LOCAL-01 | 用户要求完成时去掉截图中的机器人表情 | macOS arm64 本地开发版 | 已核对通知入口与路由 |
| `20261126-search-replace` | 2026-11-26 14:00 +08:00 | Antigravity 搜索框以辅助功能接口替换整个查询值 | API-LOCAL-DISPATCH | 干净版复验出现查询拼接 | `e923f63` 加本次修复，macOS arm64 | 14:31 真实记录连续三次打开指定详情 |
| `20261126-desktop-navigation-feedback` | 2026-11-26 21:35 +08:00 | 按来源返回可区分的桌面导航终态，Antigravity 增加中英文空结果和多候选保护 | API-LOCAL-DISPATCH | AC-DESKTOP-02 回归整改 | macOS arm64 本地源码 | 编译与定向单测通过，桌面待验 |
| `20261127-scan-codex-commentary` | 2026-11-27 13:47 +08:00 | 核对扫描命令及导出字段，修正 Codex 日志补读的答复识别 | F-BASE-01；事件投递和外部接口契约无变化 | 本地真实入口故障复查 | `59546bc` 加本地修复，macOS arm64 | 同一命令、同一真实日志前后读回通过 |
| `20261127-failure-retry` | 2026-11-27 16:46 +08:00 | 同一事件重试、调度快照复核和结构化失败回执 | API-LOCAL-DISPATCH、API-LOCAL-01、API-PUSH-02 | TASK-TODONOTCH-RETRY-DEV | `cf39e17` 加本轮本地差异，macOS arm64 | 隔离构建与 41 项定向测试通过，桌面与真实送达待验 |
| `20261127-blue-violet-ui` | 2026-11-27 18:08 +08:00 | 测试推送先通过设置校验、凭据检查和配置写入 | API-PUSH-02 | TodoNotch-UI-Impl · 蓝紫方案 | 本地源码，macOS arm64 | 隔离发送替身验证通过，真实外推待授权 |
| `20261127-recovery` | 2026-11-27 18:43 +08:00 | 推送统一读取已提交设置，当前属主的同轮运行回执解除待确认 | API-PUSH-02、API-LOCAL-DISPATCH | TodoNotch-UI-Impl R9/R10 | 本地 macOS arm64 | 隔离子进程中断、桥接心跳恢复和三种推送入口通过 |
| 20261129-todo-cross-session | 2026-11-29 16:18 +08:00 | 盘中采证、核验 JSON 和受锁提交入口 | F-BASE-01 / F-BASE-02 | 用户确认三项 A 规则 | macOS arm64，本地工作区 | 46 项 Swift 和 Python 自测通过，独立复查 PASS，签名安装与启动/手动轮询实测通过 |
| 20261129-codex-todo-feedback | 2026-11-29 | 新增普通待办的 Codex 原会话入口及状态反馈 | API-LOCAL-DISPATCH | Codex 待办执行状态与锁提示 | macOS 本地 | 参见功能回归记录 |
| `20261129-unread-attention-clear` | 2026-11-29 17:38 +08:00 | 告警与关注事件已读状态沿用本地存储，外部推送与本地投递契约无变化 | `API-LOCAL-01`（无契约变更） | 修复未读 `attention` 卡死胶囊琥珀色 | macOS arm64，本地 Release | 84/84 测试与实机验收通过 |

---

## 1. 架构定位说明

TodoNotch 为**纯本地 macOS 原生桌面应用**，不暴露公网 HTTP 监听端口。为满足本机既有脚本（如 `scan_todos.py`）及其他第三方 Agent/自定义脚本的标准化接入，提供文件级/URL Scheme 本地通知入口，并对外部推送（SMTP / Webhook）制定统一契约。

---

## 2. 本地开放接入契约（第三方脚本/新 Agent 零改代码接入）

### `API-LOCAL-01`：本地事件投递目录（Drop-in Event JSON）
- **协议与路径**：文件原子落盘至 `~/Library/Application Support/TodoNotch/inbox/<uuid>.json`（先写 `.tmp` 再 `rename` 原子提交；兼容现行 `.trigger` 触发 `daily-todo-reminder` 刷新）。
- **权限与安全边界**：目录权限 `0700`（仅当前 macOS 登录用户可写），不开放网络监听，天然防跨用户/远程越权；单文件载荷上限 `64 KB`，超限拒绝并记录审计日志。
- **最小请求示例（协议示例）**：
```json
{
  "schema_version": "1",
  "event_id": "antigravity:daily-todo-reminder:2026-11-24T09:00",
  "source": "antigravity",
  "task_id": "daily-todo-reminder",
  "task_name": "每日 9 点跨项目待办提醒",
  "status": "attention",
  "summary": "共 12 项待处理（6 项等你亲自处理），已自动消项 2 项",
  "artifact_path": "<vault>/05 时间日志/每日待办.md",
  "log_path": "",
  "occurred_at": "2026-11-24T09:00:08+08:00"
}
```
- **字段校验**：`status` 仅允许 `running | success | attention | error | missed`；`summary` 超 500 字符截断；`event_id` 幂等去重且 `dispatch:` 前缀由本机派发保留；非法 JSON 移入 `inbox/rejected/` 并写 `audit_logs`。
- **可观察结果**：处理成功后删除该 inbox 文件，按 `REQ-004` 规则更新 SQLite、机器人表情、触发 5s 轻提示或大浮窗及外部推送。

---

## 3. 外部离席推送契约

### `API-PUSH-01`：通用 SMTP 邮件推送（纯 Swift `NWConnection`）
- **协议**：原生 TLS 465（SMTPS，默认适配 QQ 邮箱 `smtp.qq.com:465` / 163 `smtp.163.com:465`）与 STARTTLS 587（Gmail `smtp.gmail.com:587`）。
- **凭据管理**：发件授权码/密码从 macOS Keychain（`com.libo.TodoNotch` / `smtp_password`）实时读取，内存用完即释放，严禁写入日志或配置文件。
- **超时与重试**：连接+发信总超时 `15s`；后台异步执行绝不阻塞 UI；失败不无限自动重试（防重复发信/限流），在 `run_events.push_status` 标为 `failed` 并供用户手动点「重试推送」。
- **发信触发条件**：默认仅当 `status IN ('error', 'missed')` 或 `task.notify_level == 'priority'` 且当前非勿扰状态时发送。

### `API-PUSH-02`：通用 Webhook 推送（`URLSession` HTTPS POST）
- **协议与安全**：强制仅允许 `https://`（本地调试允许 `http://localhost` / `http://127.0.0.1`）。完整 URL（含内嵌 token/key）存 macOS Keychain，服务为 `com.libo.TodoNotch`，账号由已提交设置选择。旧配置仍读取 `webhook_url`。
- **超时与载荷**：单次请求超时 `10s`，单次 JSON 载荷上限 `16 KB`；支持 5 种内置模板（飞书 `msg_type: "text"`、企业微信 `msgtype: "markdown"`、钉钉 `msgtype: "markdown"`、Bark `title/body/group`、通用 JSON）并在设置页提供「发送测试消息」。
- **设置页「测试推送」**：勿扰时间有误、缺少有效的 Webhook URL、Keychain 保存失败或 SQLite 配置写入失败都会在发送前显示错误。可编辑的校验错误同时定位对应字段。
- **地址更新**：新地址写入单独的 Keychain 项。SQLite 同时提交配置和唯一凭据标识，提交前普通通知、重发、测试和设置预览继续使用旧地址。选中的凭据缺失时按缺地址处理。
- **发送开关与类型**：三个发送入口一次读取已提交的启用状态、格式和凭据标识。设置已关闭时，未保存或保存失败的开启草稿无法发送。语言、专注和初始化只保存各自字段。
- **代表性失败处理**：HTTP 非 2xx、DNS/网络不可达或超时 → 记录脱敏错误至 `run_events.push_error` 与 `audit_logs`。运行失败的通知正文用固定原因和下一步指引。「重发通知」只向原事件重送推送。

---

## 4. 外部只读数据源契约（零侵入消费方）

| 数据源 | 读取路径 | 权限与读取方式 | 消费字段 |
|---|---|---|---|
| Antigravity 定时配置 | `~/.gemini/config/sidecars/*/sidecar.json` | 只读 JSON | `builtin`, `args[0]`, `display_name`, `description` |
| Antigravity 运行日志 | `~/.gemini/antigravity/sidecar_data/<id>/logs/sidecar.log` | 只读尾部增量 | `conversationId`, `Command completed successfully`, `Next execution scheduled` |
| Codex 定时配置 | `~/.codex/automations/*/automation.toml` | 只读 TOML | `id`, `name`, `status`, `rrule`, `target_thread_id`, `updated_at` |
| Codex 运行库 | `~/.codex/sqlite/codex.db` | `SQLITE_OPEN_READONLY` + `busy_timeout=1000` | `automations.last_run_at/next_run_at`, `automation_runs.*` |
| Claude 定时任务 | `~/.claude/scheduled-tasks/`（`SKILL.md`/`*.json`）、`~/.claude/scheduled_tasks.json`、`~/Library/Application Support/Claude*/local-agent-mode-sessions/**/scheduled_tasks.json` | 只读 JSON / Frontmatter | `id`, `name`, `cronExpression`/`schedule`, `enabled`/`status`, `lastRunAt`, `runs` |
| WorkBuddy 定时任务 | `~/.workbuddy/workbuddy.db`、`~/.workbuddy-ai/workbuddy.db` | `SQLITE_OPEN_READONLY` + `busy_timeout=1000` | `automations.*`（`deleted_at IS NULL`）、`automation_runs.*` |
| ZCode 定时任务 | `~/.zcode/cli/db/db.sqlite`、`~/.zcode/v2/{automations,scheduled-tasks,bot-config.v3}.json`、`~/.zcode/automations/*.json` | `SQLITE_OPEN_READONLY` + 只读 JSON | `workflow_definition`、`workflow_run` 及 JSON 定时任务字段 |
| Lmemory 健康页 | `<Vault>/90 系统文件/自动化/夜间维护.md` | 只读 frontmatter | `nightly`, `nightly_at`, `lane` |

`scan_todos.py` 补读 Codex 原始会话时，跳过 `response_item` 和旧式 `event_msg.agent_message` 中标明为 `commentary` 的助手进度消息。某轮还没有答复时，导出的 `tail_turns[].answer` 为空字符串。最终答复和没有 `phase` 字段的旧式答复沿用原有读取规则。

### 每日待办盘中采证与写入

- `python3 scan_todos.py --poll-json --vault <path> --since <unix_ts>` 按实际文件修改时间返回 `sessions`，覆盖跨日期目录。其中会话起始时间、项目归属和本机来源可用于判断新工作及关联进展。默认只读，显式 `--sync-lmemory` 只执行本机摘录导入。盘中入口不推进每日扫描的 `state.json`。
- `python3 scan_todos.py --locked-write <target_md> --from-file <prepared_md> --expect-sha256 <readback_hash>` 在 `<target_md>.lock` 内原子替换。哈希取开始读清单时的文件字节，首次生成传 `missing`。退出码 3 表示文件已被更新，重新读取和合并后再提交。
- 模型对既有待办返回 `results`，每项含 `todoKey`、`action`、`confidence` 和 `reason`，进行中进展可附单行 `progressNote` 及已提供的 `latestSource`。兼容旧布尔字段 `completed`。对发现候选返回 `newItems`，每项按 `candidateKey` 给出 `keep` 或高置信 `add`。新增条目使用采证确定的项目和本机可续跑会话。缺失或非法条目留待下一轮。

## 5. 手动执行和桌面定位（API-LOCAL-DISPATCH）

- 「未完成」和「定时任务」的手动运行创建一个 `dispatch_id`。等候、停止、结果都使用同一标识。停止已完成的运行时，保留 Agent 已确认的终态。
- 普通待办的「在 Codex 打开」将派发记录中的完整会话 UUID 交给注册了 `codex://threads/<id>` 的 Codex 桌面应用。系统接受 URL 只证明已交接，界面是否恢复原会话由 Codex 决定。该入口不派发、不发送消息、不创建分支。
- Codex 使用 `app-server` 非临时会话。收到停止后等待真实 `turnId`，发出 `turn/interrupt`，按 `turn/completed` 的 `interrupted` 确认停止。提交后丢失回执或超时显示「待确认」，不会重新派发。回写使用实际 thread ID 和原生 rollout 路径。
- Antigravity 桌面桥把开始请求写入 `bridge/requests/<dispatch_id>.json`，把停止请求写入 `bridge/stops/<dispatch_id>.json`（UUID 文件名、原子写入）。启动和停止都绑定接收请求的桥接实例。桥接调用原生会话停止接口，按 `bridge/results/<dispatch_id>.json` 回写状态、会话 ID、桥接实例及本次停止请求 ID。拒绝停止时保持运行状态并回传对应错误。桥接断开且无最终回执时保留会话并显示待确认。
- 待确认的当前派发收到健康属主的同轮 `running` 回执后恢复显示。真实停止还在等待时保留停止状态，只有匹配原停止请求的拒绝才解除该状态。恢复过程只回写本机数据。
- 定时任务历史打开 Codex 的本地 automation 深链，或通过 Antigravity 桌面「Automations」打开详情。定位使用任务自身的 `native_id`，日志按钮保持打开运行日志。

- Antigravity 完成回执的 `reply_evidence` 包含本轮助手日志行的 `offset`、`length` 和 `step_index`。桥先匹配本轮用户提示词，再记录已完成助手消息的位置。接收端核对该行，缺失证据的旧回执保留待确认，避免引用其他轮次。
- Codex 通过具备 `codex` URL 处理能力的 Codex 桌面应用受理本地 automation 深链。结果区分应用未安装、链接无法受理和 macOS 已受理。
- Antigravity 历史跳转通过辅助功能接口替换搜索框的整个查询值。同一窗口的网页区域先读到本轮唯一查询的中英文空结果，再按 `native_id` 筛选。完整读到稳定的多个候选时停留在列表。唯一候选公开 ID 时要求精确匹配，未公开 ID 时只允许点击已识别的本地定时任务行。结果以详情路径 `/sidecars/<native_id>` 为准。

### 按失败事件再次尝试

- 「最近手动执行」「待办对话」「近 7 天记录」「未读告警」都用同一 `event_id` 读取原因和发起事件重试。外部监控事件只提供原工具详情和通知入口。
- 所有本机开始动作共用 SQLite 占位。定时任务派发前重新读取支持来源的配置与运行快照，发现正在运行或排队时拦截。普通待办重新从当前清单查找可唯一定位的未完成条目，并检查原会话可读取的运行证据。独立调度器仍可能在占位之后开始。
- 本机终止失败且仍为最新一轮时可再次尝试。原轮可能产生副作用或外部调度器仍启用时，确认提示涵盖当前风险，再按最新配置派发。每条原失败最多认领一条直接子轮。
- Antigravity 桥接的终结回执可附带白名单 `failure_code` 和 `execution_started`，未能确认执行结果时返回 `unconfirmed`。旧桥接的超时或无法确定接单边界的通用错误也按待确认处理。原始响应保留在日志或桌面详情。
