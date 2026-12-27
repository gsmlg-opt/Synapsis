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
- Backplane 提供方与共享连接从 `GET /v1/model-catalog/synapsis` 发现独立模型选单，沿用已保存的地址前缀和凭据。目录统一使用 Codex 的 `models` 数组，将 `slug`、`display_name`、`context_window`、`input_modalities` 转为本地模型的 ID、显示名、上下文窗口和输入类型；Codex 指令不会导入。命名端点继续使用自身的 `/endpoints/{name}/v1/models` 与 `data` 数组。在 Settings → Models 点击 **Discover Models** 后，可用 **Import All** 一次导入目录，并保留已有模型的显示名、上下文窗口、启停状态与 ID。空目录或请求失败不会回退到全量模型列表。
- 实时语音可选择 Backplane Realtime 或使用服务端 API Key 直连 OpenAI Live。Voice Agent 使用浏览器设备；每台宿主最多有一个 Device Voice Agent，独占宿主麦克风、扬声器，并始终使用同一个持久会话。参见 [实时语音 Agent](realtime-voice.md)。
- Skills、MCP、Memory 与 Sigma 等其他 Backplane agent 共享相同的运行时代码和调用方式，Synapsis 不另造一套协议。
- 存储沿用 ADR-006：会话进程是在途回合的读权威，Concord 保存每回合快照，配置为 TOML，记忆为文件。

Agent 的 Overview 中，Agent ID 为只读。可编辑的 Name 用于显示，Name 和 Assistant profile 会加入文字与实时语音的助手身份上下文。旧配置沿用原显示名，原 Description 不会进入上下文。Name 旁的头像可长按打开编辑弹窗，上传或恢复默认头像后随配置保存。头像显示在 Agent 列表与会话中。

Agent 的启停统一在 Management 中管理。旧配置中的 `read_only` 在加载时忽略，保存时清除。

已保存的 Agent 可以在配置的 Workspace 页设置工作区路径，并在同页的 Files 中编辑该目录下的四个 Markdown 文件。`AGENTS.md` 写工作规则，`SOUL.md` 写助手风格，`USER.md` 写用户偏好，`MEMORY.md` 保存长期记忆。路径和文件独立保存，文件编辑器始终使用已保存的路径。使用同一工作区的 Agent 共享这些文件。私有主会话可读取全部四项，子会话和关闭记忆上下文的会话只读取其中的工作规则和助手风格。

**工作区初始化**分为准备文件和首次私有对话两步。已保存的 Agent 可在 Management → **Initialize workspace files** 检查目标目录并确认。系统从随应用发布的 Markdown 模板补齐四份文件，并升级与上一版起始模板逐字节一致的文件。用户编辑过的文件和主动留空的文件保留。文字会话启动或恢复、语音首次连接也会补齐缺失的文件；首次使用空目录时会一并准备引导，已有项目可从 Management 主动开启引导。

**首次私有对话**使用工作区的临时 `BOOTSTRAP.md`。Agent 优先处理用户当前的请求，再逐项商定角色与语气、用户偏好、工作约定和需要长期记住的决定。Agent 将用户同意的内容写入对应文件，回读核对，完成后移除引导。用户也可自行在 Workspace 编辑文件，再到 Management 点击 **Finish setup**。工作区记录已生成过引导，完成后重启或再次初始化都会沿用这一状态。子会话、共享会话和自动化任务不会收到首次对话引导。后续模型运行仍会在首次请求前按会话范围和上下文预算读取工作区文件。

文本 Agent 的 Model 卡片从 Settings → Models 选择主力和备用模型。新会话使用主力模型，聊天中可以手动选择配置好的备用模型。各项可以独立选择 Think level、上下文预算和 Compact ratio。上下文预算以 token 计量，也可以沿用 Settings 中的模型上下文窗口。Compact ratio 默认 0.9，可在 0.45–0.95 内设置。预计 token 使用量超过该比例时，系统压缩旧消息。OpenAI GPT-6 系列的 Light 档位使用 API 值 `low`。备用项可以设置聊天选择器中的显示名。

Settings → Skills 中启用且来源可用的技能对所有已配置的原生 Agent 开放。点击技能可只读浏览其文件、SKILL.md 的 YAML front matter 和正文。带有 `disable-model-invocation: true` 的技能仅供显式调用。

原生 Agent 在 Skills 配置中选择 Backplane 发现来源，保存为 `config["backplane_skill_source_ids"]`。会话独立读取来源的常驻摘要。使用 `synapsis::skills_search(query="*")` 并省略 `source_id`，可列出当前 Agent 可自动使用的全局技能和自己的私有技能，结果遵循 `limit` 并标明截断。`synapsis::skills_search` 的 `source_id` 参数搜索该来源，其结果带精确 revision/digest，并标明该版本是否已同步且可读取。`synapsis::skills_read` 的可选 `resource` 读取同一已验证包中列出的相对文件，读取结束清理临时目录。常驻发现与搜索通过 Backplane Skill Protocol SDK 调用。未确认发现视图的旧服务端返回 `unsupported_capability`。

Synapsis 监督 Backplane Skill Protocol 的共享 `Directory`。每个启用的 Skill Protocol 来源用当前凭据订阅 `/skill-protocol/v1/events`。SDK 接收初始目录，按通知更新变更的技能，重连时使用上一次 generation。新会话快照读取该目录，根据技能启用状态、来源可用性和精确版本判断读取资格。旧服务对通知端点返回 404 时，使用 `catalog?view=always`。权限拒绝会撤下该来源的目录。搜索、精确版本读取和全局技能清单同步继续走各自的 HTTP 接口。

`synapsis::skills_create` 使用来源当前凭据创建 Backplane 技能，必填 `source_id`、小写连字符 `slug`、显示名称 `name`、`description` 与 Markdown 正文 `content`。新 Agent 沿用原生写工具默认策略。已有 Agent 可在 Settings → Tools → Toolset 页面创建或编辑 Toolset，于 Workflow 分类选中该工具，再在具体 Agent 的 Tools 配置选择这个 Toolset，并在 Skills 选择目标 Backplane 发现来源。来源凭据需要 `skill::write` 权限。创建返回精确版本引用，全局启用状态与来源的常驻展示分别管理。私有技能继续通过 `synapsis::skill_workshop` 编辑。

原生技能发现使用已配置的本地技能目录和 Agent 私有 workshop。显式本地根可以指向 `~/.agents/skills`。通过 Synapsis 连接的 Sigma 使用 Sigma 执行端的来源策略。外部 Codex 的技能发现由其实际 app-server 版本与配置决定。

## 3. 工具范围

Settings → Plugins 的 Marketplace 标签页配置当前 Backplane 来源。保存后，Plugins 标签页显示来源目录和已安装插件。可逐行勾选插件，也可用表头复选框全选当前页，再批量启用或禁用。首次启用时校验并安装所选版本。停用会从运行目录撤下该插件的 Skills 和 MCP 组件，并停止它的 MCP 服务。已校验的安装记录和数据目录会保留，重新启用时可继续使用。在已安装插件的操作列中可为每个 Streamable HTTP MCP 组件单独选择或清除运行凭据。升级改变组件 URL（含查询参数）后需要重新选择凭据。卸载插件会清除绑定，保留共享凭据。

| 档位 | 工具族 |
| --- | --- |
| 启用 | 本地命令与补丁（`exec_command`/`write_stdin`/`apply_patch`/`view_image`）、filesystem、进程查看、web fetch/search、memory、skills、MCP、子代理协作、ask_user、会话状态/摘要、automations/heartbeat |
| 暂缓（不默认启用） | browser、会话目录/历史/状态、Code Mode |
| 删除 | 其余全部 |

新增工具需要说明它服务于第 1 节的哪个用途。

Settings → Tools → Built in 按分类列出本机的全部内置工具，可按名称、分类或说明搜索。点击工具会在当前列表上打开弹窗。有独立配置的工具显示表单，其他工具显示说明及适用的共享设置入口。保存成功或取消后回到原来的筛选结果。内置工具的独立配置保存在 `built_in_tools.toml`，供本机所有 Agent 共用。每个 Agent 仍通过 Toolset 选择可调用的工具。

- 文件工具 `read`、`write`、`edit`、`ls` 由 Elixir 实现。主会话使用 Full access 时，相对路径从项目目录解析，绝对路径和 `~/` 可访问运行 Synapsis 的系统用户有权访问的本机文件。受限会话和托管子 Agent 的本地文件范围为项目目录。`@synapsis/` 使用当前会话的工作区身份。
- `exec_command` 默认继承 Synapsis 服务进程已导出的环境变量。在服务启动时设置 `SYNAPSIS_EXEC_COMMAND_INHERIT_ENV=HOME,PATH,LANG` 可按名称继承，设置为 `none` 可关闭继承。此设置适用于获准调用本地命令的主会话和子代理。
- Web Fetch 默认通过 Elixir 获取 HTTP(S) 页面，可切换到本机 Lightpanda 或 Firecrawl。请求和重定向可访问任意主机。Lightpanda 可指定可执行文件，Firecrawl 可指定服务地址和已保存的凭据。
- Web Search 默认关闭，可选择 Ollama Cloud、Exa 或 Tavily，使用 Settings → Credentials 中保存的凭据。Tavily Search 和 Firecrawl Search 可分别配置自己的连接。清除独立连接后，仅在 Web Search 使用对应后端时继承其配置。
- Browser 使用 `backplane_cdp` 连接本机端口（默认 9222）。首次浏览时若端口未监听，Synapsis 会执行配置的启动命令并等待 CDP 就绪。各会话分别持有页面编号和元素引用。Synapsis 启动的浏览器可由 `stop` 关闭，默认空闲 300 秒后自动关闭，设为 0 可改为仅手动关闭。连接到已经运行的浏览器时，其进程由原启动方管理。

旧 Agent 的浏览器 profile 和网页工具设置不再用于运行时配置。Browser 工具 revision 2 使用 CDP 的数字 `pageId` 和快照中的元素 `uid`。

Settings → Tools → MCP 的操作列支持单独启用、禁用服务器，也可勾选当前页的多行后批量操作。确认后只变更状态不同的服务器。禁用会停止运行中的服务，启用后可单独启动。插件提供的 MCP 可独立禁用，不影响同一插件的其他组件。重新启用插件或升级时，同一组件保留禁用状态。

模型调用 MCP 工具时，包括普通会话、实时语音和 Code Mode 的 `exec`，函数名都用来源名称，例如 `mcp__backplane__web__fetch`。来源 ID 只用来定位已保存的 MCP 服务器。调用按本次工具目录映射回该服务器和原始工具名。MCP 默认选择全部来源时，自动纳入的插件只提供当前已发现的工具。插件尚未就绪或发现失败时，其余工具仍可使用。自动纳入的插件工具若使用运行时不支持的输入 schema，会从本次工具列表中略去，同一插件的兼容工具仍可用。显式选择的来源、工具和资源仍须可用。

在 Agents → 具体 Agent → Automation 中添加定时任务时，任务绑定当前 Agent 并使用其配置的工具。执行时间可填 UTC cron 或带时区偏移的一次性时间。页面默认只记录执行历史。可立即运行、启停，或在 Run history 中逐页查看每次执行的结果和通知状态。全局队列和 Daemon 就绪状态可通过 `/api/agent/daemon/status` 查看，调度器健康可通过 `/api/health` 查看。

页面默认每次从头开始。周期任务可在 **Run context** 中选择 **Remember last result**，原生工具 `automations_create` 和 `automations_update` 可为 `cron` 或 `every` 设置 `session_target = "task"`。每次执行仍新建独立会话，在本次任务前附上同一任务、同一执行 Agent 最近成功提交的非空结果（最多 4 KiB，按 UTF-8 边界截断）、完成时间和已知的检查状态。只带入最终回答或检查摘要，不回放工具调用，不读取通知会话，也不写入 Agent 的全局记忆。Run history 会标明是否使用了前次结果以及是否截断。

结果指针与执行记录一起提交，静默检查也会更新。失败、取消、超时和空结果保留原有记忆。暂停、重启、改名或调整周期后仍可接续，修改任务内容、切换执行 Agent 或关闭再启用任务记忆会重新开始。第一次运行或记忆暂时不可用时，任务仍按原提示执行。版本 1 的独立周期任务可在任务行开关记忆，保留运行历史和通知基准。旧版任务和使用来源聊天上下文的任务保持原有行为。

周期任务可选 **Notify on change**，例如用 `*/5 * * * *` 每五分钟检查一次服务。选择当前 Agent 的一个未归档文字会话接收通知。页面创建的检查在独立会话中运行。此模式的执行会话不占用聊天侧栏的最近会话名额，可从 Run history → View run 打开。原生工具 `automations_create` 和 `automations_update` 可为周期任务（`cron` 或 `every`）设置 `delivery.mode = "on_change"`，通知始终发往创建任务时的会话。一次性任务不支持此模式。

检查时，运行时要求模型以 JSON 返回 `status`（`ok` 或 `alert`）、稳定的状态标识 `key` 和可读摘要 `summary`。首次正常结果只建立基准。状态或标识变化才通知，摘要里的时间和测量值不参与比较。首次异常或检查执行失败立即通知，持续相同异常或连续执行失败时保持安静，接下来明确返回正常时通知恢复。纯文本结果按合并空白后的全文比较，首次只记入历史，不推断健康状态。取消检查不改变基准。

检查结果、比较基准和待发送的通知一起持久化。原会话忙时通知排队，重启或后续检查可按顺序补送未确认的通知，复用同一条会话回执，不重新执行检查。删除原会话会清除它的基准和待发通知，后续结果仍可在任务历史中查看。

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
