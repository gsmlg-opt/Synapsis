# Synapsis 设计（2026-11-10 重置）

本文取代此前的 OpenClaw 工具对齐计划及历史 PRD/设计/计划文档（均已删除，可在 Git 历史中查阅）。

## 1. 定位

Synapsis 是一个**常驻的个人 agent**，每台机器运行一个实例，通过 Web UI 使用。

- 管理本机的设备与数据资源、软件升级、代码项目。
- 与开发 agent（Codex、Sigma）交互，把开发工作委派给它们。
- 接入控制平台 [Samgita](https://github.com/gsmlg-opt/Samgita)，接受项目级的统一管理。

OpenClaw 只作为**产品形态参考**（常驻、记忆、技能、自动化、常用工具），不对齐其工具清单，也不以其行为作为验收标准。不做 Telegram/Slack 等消息渠道。

## 2. 运行时

- Agent 执行统一使用 Backplane 系列（`backplane_agent_runtime`、`backplane_ai_protocol`、`backplane_mcp_protocol`、`backplane_skill_protocol`）。会话回合由 Backplane `Conversation` 执行。
- OpenAI 兼容提供方（包括 Backplane）统一使用 Responses API。已有提供方沿用原地址和凭据，端点须支持 `POST /v1/responses`。Perplexity 网页搜索使用 Search API（`POST /search`）。
- 实时语音通过 Backplane Realtime 接入。Voice Agent 使用浏览器设备；每台宿主最多有一个 Device Voice Agent，独占宿主麦克风、扬声器，并始终使用同一个持久会话。参见 [实时语音 Agent](realtime-voice.md)。
- Skills、MCP、Memory 与 Sigma 等其他 Backplane agent 共享相同的运行时代码和调用方式，Synapsis 不另造一套协议。
- 存储沿用 ADR-006：会话进程是在途回合的读权威，Concord 保存每回合快照，配置为 TOML，记忆为文件。

已保存的 Agent 可以在配置的 Workspace 页设置工作区路径，并在同页的 Files 中编辑该目录下的四个 Markdown 文件。`AGENTS.md` 写工作规则，`SOUL.md` 写助手风格，`USER.md` 写用户偏好，`MEMORY.md` 保存长期记忆。路径和文件独立保存，文件编辑器始终使用已保存的路径。使用同一工作区的 Agent 共享这些文件。私有主会话可读取全部四项，子会话和关闭记忆上下文的会话只读取其中的工作规则和助手风格。

**工作区初始化**分为准备文件和首次私有对话两步。已保存的 Agent 可在 Management → **Initialize workspace files** 检查目标目录并确认。系统从随应用发布的 Markdown 模板补齐四份文件，并升级与上一版起始模板逐字节一致的文件。用户编辑过的文件和主动留空的文件保留。文字会话启动或恢复、语音首次连接也会补齐缺失的文件；首次使用空目录时会一并准备引导，已有项目可从 Management 主动开启引导。

**首次私有对话**使用工作区的临时 `BOOTSTRAP.md`。Agent 优先处理用户当前的请求，再逐项商定角色与语气、用户偏好、工作约定和需要长期记住的决定。Agent 将用户同意的内容写入对应文件，回读核对，完成后移除引导。用户也可自行在 Workspace 编辑文件，再到 Management 点击 **Finish setup**。工作区记录已生成过引导，完成后重启或再次初始化都会沿用这一状态。子会话、共享会话和自动化任务不会收到首次对话引导。后续模型运行仍会在首次请求前按会话范围和上下文预算读取工作区文件。

原生 Agent 在 Skills 配置中选择 Backplane 发现来源，保存为 `config["backplane_skill_source_ids"]`。会话独立读取来源的常驻摘要。使用 `synapsis::skills_search(query="*")` 并省略 `source_id`，可列出当前 Agent 有权自动使用的已分配技能和私有技能，结果遵循 `limit` 并标明截断。该来源已分配的其他技能仍可搜索与读取。`synapsis::skills_search` 的 `source_id` 参数搜索该来源，其结果带精确 revision/digest 和分配条件。完整清单同步继续更新可分配记录，发现结果通过既有 `skill_ids` 分配约束读取。`synapsis::skills_read` 的可选 `resource` 读取同一已验证包中列出的相对文件，读取结束清理临时目录。常驻发现与搜索通过 Backplane Skill Protocol SDK 调用。未确认发现视图的旧服务端返回 `unsupported_capability`。

`synapsis::skills_create` 使用来源当前凭据创建 Backplane 技能，必填 `source_id`、小写连字符 `slug`、显示名称 `name`、`description` 与 Markdown 正文 `content`。新 Agent 沿用原生写工具默认策略。已有 Agent 可在 Agent → Tools 页面创建或编辑 Toolset，于 Workflow 分类选中该工具，再在具体 Agent 的 Tools 配置选择这个 Toolset，并在 Skills 选择目标 Backplane 发现来源。来源凭据需要 `skill::write` 权限。创建返回精确版本引用，分配与常驻展示由各自配置管理。私有技能继续通过 `synapsis::skill_workshop` 编辑。

原生技能发现使用显式分配的本地根和 Agent 私有 workshop。显式本地根可以指向 `~/.agents/skills`。通过 Synapsis 连接的 Sigma 使用 Sigma 执行端的来源策略。外部 Codex 的技能发现由其实际 app-server 版本与配置决定。

## 3. 工具范围

| 档位 | 工具族 |
| --- | --- |
| 启用 | 本地命令与补丁（`exec_command`/`write_stdin`/`apply_patch`/`view_image`）、filesystem、进程查看、web fetch/search、memory、skills、MCP、子代理协作、ask_user、会话状态/摘要、automations/heartbeat |
| 暂缓（不默认启用） | browser、会话目录/历史/状态、Code Mode |
| 删除 | 其余全部 |

新增工具需要说明它服务于第 1 节的哪个用途。

模型直接调用 MCP 工具时，函数名包含来源名称，例如 `mcp__backplane__agent-note__get_note`。普通会话和实时语音均按本次请求的工具目录将调用映射回来源 ID 和原始工具名。

## 4. 委派与 Samgita

所有跨 agent 通信统一使用 **samgita_protocol**。

- **项目级工作走 Samgita**：每台 Synapsis 都注册为 Samgita Agent。
  - 每个实例都是 executor（`worker`），声明本机能力（如 `device:<hostname>`），claim 并执行派给自己的 Task。
  - 每个项目由一个实例担任 coordinator（`manager`）：接收 `project_events.v1`，拆解 Task 树，assign 给 Codex/Sigma/其他 Synapsis。
  - `reviewer`（自动验收）默认不授予，由用户人工验收。
- **日常小活直连**：从 Web UI 直接委派给本机的 Codex（`samgita_codex_driver`）或 Sigma（需 Sigma 实现 samgita_protocol host）。
- 设备管理只针对本机；SSH 查看远端设备状态以后再做。

## 5. 权限

默认 yolo，本期不做审批。以后的方向：危险动作交给专门的 agent 执行；用户授意的操作直接通过，agent 自行决定的操作才交给用户裁决。

## 6. 阶段

| 阶段 | 内容 | 依赖 |
| --- | --- | --- |
| P1 | 删除范围外工具、夹具、vendored 依赖与死测试；`mix test` 全绿 | — |
| P2 | 主链路冒烟：Web UI 会话中读/改文件、跑命令、查网页、写记忆均真实成功 | P1 |
| P3 | 常驻能力：automations、heartbeat、memory、skills 端到端 | P2 |
| P4 | Codex 直连：Web UI 委派本机 Codex | P2 |
| P5 | 接入 Samgita：connect、`project_events.v1`、executor claim/report | P2 |
| P6 | coordinator 闭环 | P5；Samgita design §10（assign、结果通知）实现 |
| P7 | Sigma 直连 | Sigma 实现 samgita_protocol host |

P4 优先于 P3/P5。上游阻塞按 `AGENTS.md` 的依赖规则提 issue，不在本地绕过。

## 7. 工作方式

- 每个阶段写一份简短计划；完成标准是可演示的用户场景，而不是能力清单的覆盖率。
- 每批改动运行相关测试；阶段结束时 `mix test` 必须全绿。
- 文档只记录当前事实与决策，不记录逐批流水证据。
