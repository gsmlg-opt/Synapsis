# Agent filesystem tools

The Session Worker and its managed children expose four filesystem tools. Their Elixir implementation lives in `synapsis_agent`, `synapsis_core`, and `synapsis_workspace`. All four run without a Node executable or an npm install.

| Tool | Behavior |
| --- | --- |
| `synapsis::read` | Reads a guarded byte snapshot. Text reads support one-based line offsets and UTF-16 cursors. Supported image content and document advisories use the same captured bytes. |
| `synapsis::write` | Writes the requested text to the selected path and returns a change receipt. |
| `synapsis::edit` | Matches all requested replacements against one original text snapshot and applies the resulting edit. |
| `synapsis::ls` | Lists direct children, including dotfiles, in UTF-16 code-unit order. It marks directories with a trailing slash and returns a filename cursor when more entries remain. |

## Execution

`Synapsis.Filesystem.Local` resolves relative paths from the session's project directory and expands `~` to the service account's home. A primary session with Full access can use host paths outside the project. Managed children and sessions with configured restrictions use the project as their filesystem boundary. Paths under `@synapsis/` go through `Synapsis.Workspace.ToolFiles` for authorization and projection lookup. Both paths retain the operation deadline and output budget.

`Synapsis.Filesystem.Access` coordinates concurrent access to overlapping paths. Local captures file contents and directory entries under guarded path access. Workspace writes and edits also update the associated resource metadata before publishing changes. Model-facing results contain `content` and `details`.

## Other runtime users

`SYNAPSIS_FILESYSTEM_NODE` still selects the Node runtime for other features, including Skill Workshop metadata, session history and web fetch. Skill Workshop uses it for subsecond modification times and locale-aware name ordering. Its metadata helper is packaged in `apps/synapsis_core/priv/filesystem_metadata`.
