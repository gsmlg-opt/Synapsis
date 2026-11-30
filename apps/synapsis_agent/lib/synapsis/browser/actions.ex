defmodule Synapsis.Browser.Actions do
  @moduledoc false
  alias Backplane.AgentRuntime.Error
  alias Backplane.CDP.MCP

  @commands %{
    "tabs" => "list_pages",
    "open" => "new_page",
    "focus" => "select_page",
    "close" => "close_page",
    "navigate" => "navigate_page",
    "snapshot" => "take_snapshot",
    "screenshot" => "take_screenshot",
    "console" => "list_console_messages",
    "requests" => "list_network_requests",
    "errors" => "list_console_messages",
    "emulate" => "emulate",
    "dialog" => "handle_dialog",
    "text" => "evaluate_script"
  }
  @interactions %{
    "click" => "click",
    "hover" => "hover",
    "drag" => "drag",
    "fill" => "fill",
    "fill_form" => "fill_form",
    "press" => "press_key",
    "type" => "type_text",
    "wait" => "wait_for",
    "resize" => "resize_page",
    "evaluate" => "evaluate_script"
  }
  @lifecycle ~w(status doctor start stop)
  @schemas Map.new(MCP.tools(), fn tool ->
             schema =
               update_in(
                 tool["inputSchema"]["properties"],
                 &Map.drop(&1, ~w(filePath sourcePath))
               )

             {:ok, validator} = Formata.Schema.json_schema(schema["inputSchema"])
             {tool["name"], {Map.keys(schema["inputSchema"]["properties"]), validator}}
           end)

  def names, do: @lifecycle ++ Enum.sort(Map.keys(@commands)) ++ ["act"]

  def instructions do
    "open/navigate: url (or targetUrl); all page-specific actions: pageId from tabs. " <>
      "snapshot: optional verbose. screenshot: optional format, quality, fullPage, uid. " <>
      "act: request with kind click/hover/fill/drag/press/type/wait/resize/evaluate or fill_form. " <>
      "Use snapshot uid (or ref), fill value, type text, press key, drag from_uid/to_uid, wait text list, resize width/height. " <>
      "text: visible body text. console/errors/requests: optional pageSize/pageIdx. " <>
      "dialog: action accept/dismiss, optional promptText. emulate: viewport/colorScheme as supported by CDP."
  end

  def prepare(action, args) when action in @lifecycle and args == %{}, do: {:ok, action}

  def prepare("act", args) when is_map(args) do
    {request, outer} = Map.pop(args, "request")

    with true <- is_map(request),
         {kind, details} <- Map.pop(request, "kind"),
         {:ok, command} <- Map.fetch(@interactions, kind),
         true <- Map.keys(outer) -- ~w(pageId targetId) == [] do
      fields = Map.merge(outer, details) |> rename("ref", "uid") |> rename("fn", "function")

      fields =
        if kind == "drag",
          do: fields |> rename("startRef", "from_uid") |> rename("endRef", "to_uid"),
          else: fields

      validate(command, fields)
    else
      _ -> invalid("Browser act requires a supported request kind and its arguments")
    end
  end

  def prepare(action, args) when is_map(args) and is_map_key(@commands, action) do
    command = Map.fetch!(@commands, action)
    args = args |> rename("targetUrl", "url") |> rename("ref", "uid")
    args = if action == "focus", do: Map.put_new(args, "bringToFront", true), else: args
    args = if action == "errors", do: Map.put(args, "types", ["error"]), else: args

    args =
      if action == "text",
        do: Map.put(args, "function", "() => (document.body?.innerText || '').slice(0, 20000)"),
        else: args

    args = if action == "screenshot", do: rename(args, "type", "format"), else: args
    validate(command, args)
  end

  def prepare(_, _), do: invalid("Unsupported Browser action or arguments")

  defp validate(command, args) do
    args = rename(args, "targetId", "pageId")
    {fields, schema} = Map.fetch!(@schemas, command)

    if Map.keys(args) -- fields == [] and Formata.validate(args, schema) == :ok,
      do: {:ok, {command, args}},
      else:
        invalid(
          "Invalid arguments for #{command}. Supported fields: #{Enum.join(Enum.sort(fields), ", ")}"
        )
  end

  defp rename(map, old, new) do
    case Map.pop(map, old) do
      {nil, _} -> map
      {value, remaining} -> Map.put_new(remaining, new, value)
    end
  end

  defp invalid(message), do: {:error, Error.new(:validation, message)}
end
