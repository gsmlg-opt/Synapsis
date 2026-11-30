defmodule Synapsis.Agent.Tools.DisplayCatalog do
  @moduledoc """
  Static display metadata for implemented native tools.

  Listing metadata does not build runtime descriptors, discover sources, grant
  permissions, or establish readiness. Runtime admission remains authoritative.
  """

  @entries [
    {"synapsis::tool_describe", :workflow,
     "Read frozen public metadata for an exact selected tool, including deferred tools."},
    {"list_mcp_resources", :workflow,
     "List resource pages from explicitly selected MCP sources."},
    {"list_mcp_resource_templates", :workflow,
     "List resource-template pages from explicitly selected MCP sources."},
    {"read_mcp_resource", :workflow, "Read an exact resource URI from a selected MCP source."},
    {"synapsis::browser", :web, "Use the host browser through the Chrome DevTools Protocol."},
    {"web::fetch", :web, "Read a web document using the host's selected fetch backend."},
    {"synapsis::web_search", :web, "Search the web using the host's selected search backend."},
    {"synapsis::tavily_search", :web, "Search with Tavily options, scores and answer summaries."},
    {"synapsis::firecrawl_search", :web,
     "Search Firecrawl sources with optional article content."},
    {"apply_patch", :filesystem, "Apply an ordered native patch to project files."},
    {"view_image", :filesystem, "View a local project image."},
    {"exec", :execution, "Execute JavaScript through the selected native tools."},
    {"wait", :execution, "Resume or terminate a yielded native Code Mode cell."},
    {"exec_command", :execution, "Run a command with streamed output and cancellation."},
    {"write_stdin", :execution,
     "Write input or close pipe input to an existing command session."},
    {"synapsis::process", :execution,
     "List and inspect native command records, read or poll byte logs, and remove finalized inspection."},
    {"clock::curr_time", :execution, "Read the current UTC time."},
    {"clock::sleep", :execution, "Wait for a bounded duration."},
    {"spawn_agent", :orchestration, "Spawn a native collaboration child agent."},
    {"send_message", :orchestration, "Send a message to a native collaboration child agent."},
    {"followup_task", :orchestration, "Assign a follow-up task to a collaboration child."},
    {"interrupt_agent", :orchestration, "Interrupt a collaboration child agent."},
    {"list_agents", :orchestration, "List native collaboration child agents."},
    {"wait_agent", :orchestration, "Wait for a native collaboration child update."},
    {"synapsis::automations", :planning,
     "Read-only routine and heartbeat configuration and source-attributed terminal run history visible to the configured execution route."},
    {"synapsis::automations_create", :planning,
     "Create a stored automation bound to its original creator and source conversation."},
    {"synapsis::automations_update", :planning,
     "Patch an automation while preserving its creator and original source conversation."},
    {"synapsis::automations_remove", :planning,
     "Remove an automation and request cancellation of its captured work, preserving Run history."},
    {"synapsis::automations_manage", :planning,
     "Run a visible routine or heartbeat when due, or explicitly force an immediate run."},
    {"synapsis::automations_wake", :planning,
     "Accept a manual event into an existing conversation's next-turn lane; execution and completion follow separately."},
    {"synapsis::agents_list", :orchestration, "List enabled configured Agents."},
    {"synapsis::read", :filesystem,
     "Read text/image file (jpg/png/gif/webp/bmp); images attach to model context. Text caps 2000 lines or 50KB. Continue with offset/limit, or cursor within a long line."},
    {"synapsis::write", :filesystem, "Write/overwrite file; creates parent directories."},
    {"synapsis::edit", :filesystem,
     "Exact single-file replacements. oldText unique/non-overlapping against original. Merge nearby changes; omit large unchanged spans."},
    {"synapsis::ls", :filesystem,
     "List directory entries in binary filename order, including dotfiles and links. Names are JSON-quoted; / marks actual directories. Pass the returned after cursor with the same path to continue."},
    {"synapsis::workspace_memory_search", :memory, "Search workspace memory documents."},
    {"synapsis::workspace_memory_get", :memory, "Read a workspace memory document."},
    {"memory::search", :memory, "Search shared Backplane memory with provenance filters."},
    {"memory::get", :memory, "Read a shared Backplane memory record and its history."},
    {"memory::recent", :memory, "List recent shared Backplane worklogs."},
    {"memory::remember", :memory, "Remember a shared Backplane record with provenance."},
    {"memory::forget", :memory, "Forget a shared Backplane record with an explicit reason."},
    {"synapsis::memory_source_search", :memory, "Search configured semantic memory sources."},
    {"synapsis::memory_save", :memory, "Save semantic memory."},
    {"synapsis::memory_update", :memory, "Update semantic memory."},
    {"synapsis::skills_search", :workflow, "Search automatically available skills."},
    {"synapsis::skills_create", :workflow, "Create a skill on a configured Backplane source."},
    {"synapsis::skills_read", :workflow, "Read an automatically available skill."},
    {"synapsis::skill", :workflow, "Read an explicitly selected skill."},
    {"synapsis::skill_workshop", :workflow,
     "List, view, author, version, archive and restore this Agent's private learned skills."},
    {"synapsis::ask_user", :interaction, "Ask the user an interactive question."},
    {"synapsis::todo_read", :planning, "Read the session task list."},
    {"synapsis::todo_write", :planning, "Update the session task list."},
    {"synapsis::session_status", :session, "Read live or durable session status."},
    {"synapsis::sessions_list", :session,
     "List bounded durable session metadata, including inactive sessions."},
    {"synapsis::sessions_history", :session,
     "Read durable session history windows and pending input context."},
    {"synapsis::session_summarize", :session, "Create a session summary."}
  ]

  @catalog Enum.map(@entries, fn {name, category, description} ->
             %{name: name, category: category, description: description, source: "built-in"}
           end)

  def list, do: @catalog
end
