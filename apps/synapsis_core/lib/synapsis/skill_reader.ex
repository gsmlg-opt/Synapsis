defmodule Synapsis.SkillReader do
  @moduledoc """
  Bounded, inert reads of global and private learned skills for a persisted agent.

  Snapshots bind global record UUIDs separately from source-qualified catalog IDs.
  Schema-2 discovery pairs assigned bindings with revision-qualified workshop
  bindings. Search can use a trusted prepared body view. Reads recheck assigned
  source configuration and validate only the selected learned tree/document.
  Historical nil digests remain nil; a document hash is evidence of the read,
  not an immutable snapshot.

  Assigned documents use the protocol parser's 2 MiB document ceiling; learned
  acquisition retains the workshop owner's 1 MiB limit. The installed source's
  256 KiB non-prompt read rule uses host `prompt_visible` eligibility here.
  Actual prompt rendering can omit otherwise eligible entries, so this host
  adaptation is not a claim of identical source `promptListed` membership.

  Local reads reject links and check ancestry/file identity around bounded IO;
  they do not provide atomic containment against hostile concurrent renames.
  Remote reads reuse the host loader's exact revision/optional artifact digest
  checks and per-request credentials. A deadline and owner-loss predicate allow
  cooperative unwinding. A forced kill cannot guarantee loader `after` cleanup.
  """

  alias Backplane.SkillProtocol.{Eligibility, Parser, Source.Local, Validator}
  alias Synapsis.{AgentConfigs, SkillCatalog, SkillDiscovery, SkillSearch, Skills, SkillWorkshop}
  alias Synapsis.Config.Store
  alias Synapsis.SkillCatalog.Entry

  defmodule BodySearch do
    @moduledoc false
    defstruct [:agent_id, :workshop_scope, :bindings]
  end

  @max_document 2 * 1_024 * 1_024
  @non_prompt_instruction_bytes 256 * 1_024
  @timeout 1_000

  def snapshot(agent_id) do
    bounded([], fn _ -> capture(agent_id) end)
  end

  def valid_snapshot?(%{schema: 2} = snapshot), do: SkillDiscovery.valid_snapshot?(snapshot)

  def valid_snapshot?(%{agent_id: agent_id, assignment_ids: ids, bindings: bindings} = snapshot) do
    if is_list(ids) and is_list(bindings) do
      record_ids = MapSet.new(ids)

      Map.keys(snapshot) |> Enum.sort() == [:agent_id, :assignment_ids, :bindings] and
        valid_id?(agent_id) and Enum.all?(ids, &valid_id?/1) and
        MapSet.size(record_ids) == length(ids) and
        Enum.all?(bindings, fn
          %{record_id: id, entry: %Entry{}, fingerprint: fingerprint} = binding ->
            map_size(binding) == 3 and MapSet.member?(record_ids, id) and
              is_binary(fingerprint) and byte_size(fingerprint) == 64

          _ ->
            false
        end)
    else
      false
    end
  end

  def valid_snapshot?(_), do: false

  @doc "Persisted Agent identity from a captured legacy or combined snapshot."
  def agent_id(%{schema: 2, assigned: %{agent_id: id}}), do: id
  def agent_id(%{agent_id: id}), do: id
  def agent_id(_), do: nil

  @doc "Exact assigned-first bindings from a valid legacy or combined snapshot."
  def bindings(%{schema: 2} = snapshot), do: SkillDiscovery.bindings(snapshot)

  def bindings(snapshot) do
    if valid_snapshot?(snapshot), do: snapshot.bindings, else: {:error, :invalid_snapshot}
  end

  @doc "Stable typed identity, separate from the binding's captured content revision."
  defdelegate binding_key(binding), to: SkillDiscovery

  def search(snapshot, query, opts \\ []) do
    with :ok <- options(opts, [:limit, :deadline, :body_view]),
         {:ok, end_time} <- deadline(opts),
         true <- valid_snapshot?(snapshot),
         true <- is_binary(query) and String.valid?(query) and byte_size(query) in 1..2048,
         limit = Keyword.get(opts, :limit, 5),
         true <- is_integer(limit) and limit in 1..20,
         view = Keyword.get(opts, :body_view),
         :ok <- validate_body_view(snapshot, view) do
      # Rank only public metadata. Copying both the assigned snapshot and the full
      # prepared body corpus into the heap-limited worker exhausts it on large catalogs.
      entries = snapshot |> bindings() |> Enum.filter(&eligible?(&1.entry)) |> Enum.map(&public/1)
      evidence = freshness(snapshot)

      with {:ok, index} <- query_index(view, query, end_time),
           :ok <- current(evidence, end_time),
           {:ok, result} <-
             bounded([deadline: end_time], fn _ ->
               matches = rank(entries, query, index)
               output(%{results: Enum.take(matches, limit), truncated: length(matches) > limit})
             end) do
        output(search_coverage(result, view))
      end
    else
      false -> {:error, :invalid_input}
      error -> error
    end
  end

  defp query_index(nil, _query, _deadline), do: {:ok, nil}
  defp query_index(_view, "*", _deadline), do: {:ok, nil}
  defp query_index(view, query, deadline), do: SkillSearch.for_query(view.index, query, deadline)

  @doc false
  def validate_body_view(_snapshot, nil), do: :ok

  def validate_body_view(snapshot, %{snapshot: same, index: index, coverage: coverage}) do
    count = Enum.count(bindings(snapshot), &eligible?(&1.entry))

    if same === snapshot and is_map(index) and
         match?(
           %{bodyIndexed: indexed, metadataOnly: metadata, truncatedBodies: truncated}
           when is_integer(indexed) and indexed >= 0 and is_integer(metadata) and metadata >= 0 and
                  is_integer(truncated) and truncated >= 0 and truncated <= indexed,
           coverage
         ) and coverage.bodyIndexed + coverage.metadataOnly == count,
       do: :ok,
       else: {:error, :invalid_input}
  end

  def validate_body_view(_, _), do: {:error, :invalid_input}

  defp rank(entries, "*", _view), do: Enum.sort_by(entries, &{&1.name, &1.locator})
  defp rank(entries, query, nil), do: SkillSearch.rank(entries, query)
  defp rank(entries, query, index), do: SkillSearch.rank(entries, query, index)

  defp search_coverage(result, %{coverage: %{metadataOnly: 0, truncatedBodies: 0}}), do: result
  defp search_coverage(result, %{coverage: coverage}), do: Map.put(result, :coverage, coverage)
  defp search_coverage(result, nil), do: result

  @doc "Pin exact eligible bindings for a batch of authorized body reads."
  def prepare_body_search(snapshot) do
    with true <- valid_snapshot?(snapshot),
         {:ok, end_time} <- deadline([]),
         :ok <- current(freshness(snapshot), end_time) do
      scope = source_context(snapshot, %{})
      allowed = snapshot |> bindings() |> Enum.filter(&eligible?(&1.entry)) |> MapSet.new()
      {:ok, struct!(BodySearch, Map.put(scope, :bindings, allowed))}
    else
      false -> {:error, :invalid_input}
      error -> error
    end
  end

  @doc "Read a search prefix after the selected source's required content verification."
  def search_body(snapshot, binding, max_bytes, opts \\ [])

  def search_body(%BodySearch{} = batch, binding, max_bytes, opts) do
    with :ok <- options(opts, [:deadline, :recheck]),
         {:ok, end_time} <- deadline(opts),
         true <- MapSet.member?(batch.bindings, binding) do
      scope = Map.take(batch, [:agent_id, :workshop_scope])
      read_prefix(scope, binding, max_bytes, opts, end_time)
    else
      false -> {:error, :invalid_input}
      error -> error
    end
  end

  def search_body(snapshot, binding, max_bytes, opts) do
    with :ok <- options(opts, [:deadline, :recheck]),
         {:ok, end_time} <- deadline(opts),
         true <-
           valid_snapshot?(snapshot) and binding in bindings(snapshot) and
             eligible?(binding.entry),
         evidence = freshness(snapshot),
         :ok <- current(evidence, end_time),
         result = read_prefix(source_context(snapshot, %{}), binding, max_bytes, opts, end_time),
         :ok <- current(evidence, end_time) do
      result
    else
      false -> {:error, :invalid_input}
      error -> error
    end
  end

  defp read_prefix(scope, binding, max_bytes, opts, end_time) do
    recheck = Keyword.get(opts, :recheck, fn -> :ok end)

    if is_integer(max_bytes) and max_bytes in 1..16_384 and is_function(recheck, 0) do
      bounded(
        [deadline: end_time],
        fn context ->
          context = Map.merge(context, scope)

          with :ok <- body_current(binding, context, recheck) do
            result = source_prefix(binding.entry, max_bytes, context)

            with :ok <- body_current(binding, context, recheck) do
              case result do
                {:error, reason} -> {:metadata_only, reason}
                other -> other
              end
            end
          end
        end,
        true
      )
    else
      {:error, :invalid_input}
    end
  end

  defp body_current(binding, context, recheck) do
    with :ok <- body_alive(context),
         :ok <- recheck.(),
         :ok <- scope_current(context),
         :ok <- binding_current(binding),
         do: body_alive(context)
  end

  # Workshop reads verify the selected tree and its revision in the workshop owner.
  defp binding_current(%{kind: :workshop}), do: :ok

  defp binding_current(%{entry: entry, record_id: id, fingerprint: expected}) do
    with %Synapsis.Skill{} = skill <- Skills.get(id, entry.source_id),
         true <- Skills.runtime_available?(skill),
         [^entry] <- SkillCatalog.snapshot([skill]),
         {^expected, _} <- fingerprint(skill, entry, %{}) do
      :ok
    else
      _ -> {:error, :stale_snapshot}
    end
  end

  defp body_alive(context),
    do: if(context.cancelled?.(), do: {:error, :timeout}, else: :ok)

  defp source_prefix(%Entry{loader: %{type: :inline}, body: body} = entry, max_bytes, _context)
       when is_binary(body) do
    with {:ok, _} <- native_validate(entry, body, :automatic) do
      prefix(body, max_bytes)
    end
  end

  defp source_prefix(%Entry{loader: %{type: :local, root: root}} = entry, max_bytes, context) do
    with :ok <- local_path(root, entry.skill_id),
         {:ok, raw, truncated, fallback?} <-
           local_prefix(root, entry.skill_id, max_bytes, context),
         :ok <- prefix_name(raw, entry.skill_id, fallback?),
         :ok <- prefix_integrity(entry, raw, truncated) do
      {:ok, %{content: utf8_replacement(raw), truncated: truncated}}
    end
  end

  defp source_prefix(%Entry{loader: %{type: :workshop}} = entry, max_bytes, context) do
    with {:ok, content} <- native_load(entry, context),
         :ok <- content_size(content),
         do: prefix(content, max_bytes)
  end

  defp source_prefix(_, _, _), do: {:metadata_only, :opaque_source}

  defp prefix(body, max_bytes) do
    size = min(byte_size(body), max_bytes)

    {:ok,
     %{content: utf8_replacement(binary_part(body, 0, size)), truncated: byte_size(body) > size}}
  end

  # Node's Buffer.toString replaces each maximal valid subpart once, then
  # reprocesses the rejecting byte. Never claim this is a whole read.
  defp utf8_replacement(bytes) do
    case :unicode.characters_to_binary(bytes, :utf8, :utf8) do
      text when is_binary(text) ->
        text

      {:incomplete, valid, _tail} ->
        valid <> "\uFFFD"

      {:error, valid, invalid} ->
        rest =
          case invalid do
            <<lead, second, third, rest::binary>>
            when third in 0x80..0xBF and
                   ((lead == 0xF0 and second in 0x90..0xBF) or
                      (lead in 0xF1..0xF3 and second in 0x80..0xBF) or
                      (lead == 0xF4 and second in 0x80..0x8F)) ->
              rest

            <<lead, second, rest::binary>>
            when (lead == 0xE0 and second in 0xA0..0xBF) or
                   (lead in 0xE1..0xEC and second in 0x80..0xBF) or
                   (lead == 0xED and second in 0x80..0x9F) or
                   (lead in 0xEE..0xEF and second in 0x80..0xBF) or
                   (lead == 0xF0 and second in 0x90..0xBF) or
                   (lead in 0xF1..0xF3 and second in 0x80..0xBF) or
                   (lead == 0xF4 and second in 0x80..0x8F) ->
              rest

            <<_invalid, rest::binary>> ->
              rest
          end

        valid <> "\uFFFD" <> utf8_replacement(rest)
    end
  end

  defp local_path(root, skill_id) do
    if is_binary(root) and Path.type(root) == :absolute and Path.expand(root) == root and
         is_binary(skill_id) and Path.type(skill_id) == :relative and
         not String.contains?(skill_id, ["\\", "\0"]) and
         Enum.all?(String.split(skill_id, "/"), &(&1 not in ["", ".", ".."])),
       do: :ok,
       else: {:error, :unsafe_path}
  end

  defp local_prefix(root, skill_id, max_bytes, context) do
    case prefix_file(Path.join([root, skill_id, "SKILL.md"]), max_bytes, context) do
      {:error, :not_found} ->
        with {:ok, raw, truncated} <-
               prefix_file(Path.join(root, "SKILL.md"), max_bytes, context),
             do: {:ok, raw, truncated, true}

      {:ok, raw, truncated} ->
        {:ok, raw, truncated, false}

      other ->
        other
    end
  end

  defp prefix_name(_raw, _skill_id, false), do: :ok

  defp prefix_name(raw, skill_id, true) do
    with {:ok, document} <- Parser.parse(utf8_replacement(raw)),
         true <- document.name == skill_id do
      :ok
    else
      _ -> {:error, :not_found}
    end
  end

  defp prefix_integrity(%Entry{artifact_digest: digest}, _raw, true) when not is_nil(digest),
    do: {:error, :unverified_whole_digest}

  defp prefix_integrity(_entry, _raw, true), do: :ok

  defp prefix_integrity(entry, raw, false) do
    with :ok <- content_size(raw),
         {:ok, _} <- native_validate(entry, raw, :automatic),
         :ok <- local_digest(entry, raw),
         do: :ok
  end

  defp prefix_file(path, max_bytes, context) do
    with :ok <- body_alive(context),
         {:ok, ancestors} <- ancestry(Path.dirname(path)),
         {:ok, stat} <- prefix_leaf(path),
         {:ok, io} <- File.open(path, [:read, :binary, :raw]) do
      try do
        with :ok <- body_alive(context),
             {:ok, info} <- :file.read_file_info(io, time: :posix),
             true <- same_file?(stat, File.Stat.from_record(info)),
             {:ok, bytes} <- prefix_bytes(io, max_bytes),
             :ok <- body_alive(context),
             {:ok, after_info} <- :file.read_file_info(io, time: :posix),
             true <- same_file?(stat, File.Stat.from_record(after_info)),
             {:ok, ^ancestors} <- ancestry(Path.dirname(path)),
             {:ok, final} <- prefix_leaf(path),
             true <- same_file?(stat, final) do
          {:ok, binary_part(bytes, 0, min(byte_size(bytes), max_bytes)),
           byte_size(bytes) > max_bytes}
        else
          false -> {:error, :unsafe_path}
          {:ok, _} -> {:error, :unsafe_path}
          error -> error
        end
      after
        File.close(io)
      end
    else
      {:error, :enoent} -> {:error, :not_found}
      error -> error
    end
  end

  defp prefix_leaf(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %{type: :regular, links: 1} = stat} -> {:ok, stat}
      {:ok, _} -> {:error, :unsafe_path}
      {:error, :enoent} -> {:error, :not_found}
      _ -> {:error, :unavailable}
    end
  end

  defp prefix_bytes(io, max_bytes) do
    case :file.read(io, max_bytes + 1) do
      :eof -> {:ok, ""}
      result -> result
    end
  end

  @doc "Exact locators that uniquely identify an automatically readable catalog entry."
  def readable_locators(snapshot) do
    case bindings(snapshot) do
      bindings when is_list(bindings) ->
        bindings
        |> Enum.filter(&eligible?(&1.entry))
        |> Enum.frequencies_by(& &1.entry.locator)
        |> Enum.flat_map(fn
          {locator, 1} -> [locator]
          _ -> []
        end)
        |> MapSet.new()

      _ ->
        MapSet.new()
    end
  end

  def select(snapshot, locator) do
    with true <- valid_snapshot?(snapshot),
         true <- is_binary(locator) and String.valid?(locator) and byte_size(locator) in 1..4096 do
      case Enum.filter(bindings(snapshot), &(&1.entry.locator == locator and eligible?(&1.entry))) do
        [binding] -> {:ok, binding}
        _ -> {:error, :not_found}
      end
    else
      _ -> {:error, :invalid_input}
    end
  end

  @doc "Select a skill explicitly, retaining locator and unique-name compatibility."
  def select_explicit(snapshot, input) do
    with true <- valid_snapshot?(snapshot),
         :ok <- explicit_input(input) do
      candidates = Enum.filter(bindings(snapshot), &explicit_eligible?(&1.entry))

      matches =
        case input do
          %{"locator" => locator} when locator != "" ->
            case Enum.find(candidates, &(&1.entry.locator == locator)) do
              nil -> []
              binding -> [binding]
            end

          %{"name" => name} when name != "" ->
            Enum.filter(candidates, &(&1.entry.name == name))

          _ ->
            []
        end

      case matches do
        [binding] -> {:ok, binding}
        [] -> {:error, :not_found}
        _ -> {:error, :ambiguous}
      end
    else
      false -> {:error, :invalid_input}
      error -> error
    end
  end

  def read(snapshot, locator, opts \\ []) do
    with {:ok, binding} <- select(snapshot, locator) do
      read_selected(snapshot, binding, :automatic, opts)
    end
  end

  @doc "Read an enabled skill explicitly without granting automatic invocation."
  def read_explicit(snapshot, input, opts \\ []) do
    with {:ok, binding} <- select_explicit(snapshot, input) do
      read_selected(snapshot, binding, :explicit, opts)
    end
  end

  defp read_selected(snapshot, binding, trigger, opts) do
    with :ok <- options(opts, [:deadline, :resource]),
         {:ok, end_time} <- deadline(opts),
         evidence = freshness(snapshot),
         :ok <- current(evidence, end_time) do
      scope = source_context(snapshot, %{})
      resource = Keyword.get(opts, :resource, "SKILL.md")

      with {:ok, content} <-
             bounded([deadline: end_time], fn context ->
               read_content(binding.entry, Map.merge(context, scope), trigger, resource)
             end),
           :ok <- current(evidence, end_time) do
        output(
          Map.merge(public(binding), %{
            content: content,
            document_digest: digest(content),
            citation: binding.entry.locator,
            resource: resource,
            location_note: resource_guidance(binding.entry)
          })
        )
      end
    end
  end

  defp read_content(entry, context, trigger, resource) when resource in [nil, "SKILL.md"] do
    with {:ok, content} <- native_load(entry, context),
         :ok <- instruction_size(entry, content),
         {:ok, content} <- native_validate(entry, content, trigger),
         :ok <- local_digest(entry, content),
         do: {:ok, content}
  end

  defp read_content(%Entry{authority: :backplane} = entry, context, trigger, resource) do
    with true <- safe_resource?(resource),
         loader when is_function(loader, 3) <-
           Application.get_env(:synapsis_core, :skill_resource_loader),
         {:ok, %{content: content, document: document}} <- loader.(entry, resource, context),
         {:ok, _} <- native_validate(entry, document, trigger),
         true <- is_binary(content) and String.valid?(content),
         :ok <- instruction_size(entry, content) do
      {:ok, content}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp read_content(_, _, _, _), do: {:error, :invalid_input}

  defp safe_resource?(resource) do
    is_binary(resource) and String.valid?(resource) and byte_size(resource) in 1..4096 and
      Path.type(resource) == :relative and not String.contains?(resource, ["\\", "\0"]) and
      Enum.all?(String.split(resource, "/"), &(&1 not in ["", ".", ".."]))
  end

  defp resource_guidance(%Entry{authority: :backplane}),
    do:
      "Read bundled files with synapsis::skills_read using this same locator and the relative resource path."

  defp resource_guidance(_), do: nil

  defp source_context(%{schema: 2, learned: %{scope: scope}} = snapshot, context) do
    Map.merge(context, %{agent_id: agent_id(snapshot), workshop_scope: scope})
  end

  defp source_context(snapshot, context), do: Map.put(context, :agent_id, agent_id(snapshot))

  defp capture(agent_id) do
    # The bindings survive the fold, while decoded config records do not. Reclaim
    # both heap generations before the bounded worker reserves its next heap.
    :erlang.process_flag(:fullsweep_after, 0)

    with true <- valid_id?(agent_id),
         %{enabled: true} <- AgentConfigs.get(agent_id) do
      {rows, _sources} =
        Skills.reduce_available({[], %{}}, fn skill, {rows, sources} ->
          [entry] = SkillCatalog.snapshot([skill])
          {fingerprint, sources} = fingerprint(skill, entry, sources)
          binding = %{record_id: skill.id, entry: entry, fingerprint: fingerprint}
          {[{skill.name, skill.id, binding} | rows], sources}
        end)

      rows = Enum.sort(rows)

      {:ok,
       %{
         agent_id: agent_id,
         assignment_ids: Enum.map(rows, &elem(&1, 1)),
         bindings: Enum.map(rows, &elem(&1, 2))
       }}
    else
      _ -> {:error, :unavailable}
    end
  end

  # Compare the complete captured assignment without copying the old and current
  # copies into the same bounded heap. Workshop scope is checked independently.
  defp freshness(%{schema: 2, assigned: assigned} = snapshot),
    do: {source_context(snapshot, %{}), hash(assigned)}

  defp freshness(snapshot), do: {source_context(snapshot, %{}), hash(snapshot)}

  defp current({scope, expected}, end_time) do
    bounded([deadline: end_time], fn _ ->
      with :ok <- scope_current(scope),
           {:ok, fresh} <- capture(scope.agent_id),
           true <- hash(fresh) == expected,
           :ok <- scope_current(scope) do
        :ok
      else
        false -> {:error, :stale_snapshot}
        {:error, :unavailable} -> {:error, :stale_snapshot}
        error -> error
      end
    end)
  end

  defp scope_current(%{agent_id: id, workshop_scope: scope}) when not is_nil(scope) do
    case SkillWorkshop.capture(id) do
      {:ok, ^scope} -> :ok
      {:ok, _} -> {:error, :stale_snapshot}
      error -> error
    end
  end

  defp scope_current(%{agent_id: id}) do
    if match?(%{enabled: true}, AgentConfigs.get(id)), do: :ok, else: {:error, :stale_snapshot}
  end

  defp fingerprint(skill, %Entry{authority: :backplane, source_id: id}, sources) do
    case Map.fetch(sources, id) do
      {:ok, state} ->
        {hash({skill, state}), sources}

      :error ->
        state = source_fingerprint(id)
        {hash({skill, state}), Map.put(sources, id, state)}
    end
  end

  defp fingerprint(skill, _entry, sources), do: {hash(skill), sources}

  defp source_fingerprint(source_id) do
    case Store.get(:backplane, source_id) do
      {:ok, source} ->
        provider =
          case value(source, :provider_id) do
            nil -> nil
            id -> provider_state(Store.get(:provider, id))
          end

        hash({source_state(source), provider})

      _ ->
        :unavailable
    end
  end

  # Connection/ProviderSource route by these identities and endpoint fields.
  # Credentials are deliberately resolved live by the loader: rotating their
  # contents or updating a mutation timestamp must not invalidate this binding.
  defp provider_state({:ok, provider}),
    do: projection(provider, [:id, :type, :preset, :base_url, :credential_id, :enabled])

  defp provider_state(_), do: :unavailable

  defp source_state(source) do
    source
    |> projection([:id, :provider_id, :endpoint, :base_url, :enabled, :source_revision])
    |> Map.put(
      :metadata,
      source
      |> source_metadata()
      |> projection([:runtime_blocked_surfaces, :provider_migration_error])
    )
  end

  defp source_metadata(map) do
    case value(map, :metadata) do
      embedded when is_map(embedded) ->
        embedded

      _ ->
        case Formata.JSON.decode(value(map, :metadata_json) || "{}") do
          {:ok, decoded} when is_map(decoded) -> decoded
          _ -> %{}
        end
    end
  end

  defp projection(map, fields), do: Map.new(fields, &{&1, value(map, &1)})
  defp value(map, field), do: Map.get(map, Atom.to_string(field), Map.get(map, field))

  defp hash(term),
    do:
      Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic])),
        case: :lower
      )

  defp digest(content),
    do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, content), case: :lower)

  defp eligible?(entry),
    do: explicit_eligible?(entry) and entry.prompt_visible

  defp explicit_eligible?(entry),
    do:
      entry.enabled and
        (entry.authority != :backplane or (is_binary(entry.revision) and entry.revision != ""))

  defp explicit_input(input) when is_map(input) do
    valid_fields =
      Enum.all?(input, fn {key, value} ->
        key in ["locator", "name"] and is_binary(value) and String.valid?(value) and
          byte_size(value) <= 4096
      end)

    if valid_fields and Enum.any?(Map.values(input), &(&1 != "")),
      do: :ok,
      else: {:error, :invalid_input}
  end

  defp explicit_input(_), do: {:error, :invalid_input}

  defp public(%{entry: entry} = binding) do
    fields = %{
      source_authority: Atom.to_string(entry.authority),
      source_id: entry.source_id,
      skill_id: entry.skill_id,
      revision: entry.revision,
      artifact_digest: entry.artifact_digest,
      name: entry.name,
      description: entry.description,
      locator: entry.locator
    }

    case binding do
      %{record_id: record_id} -> Map.put(fields, :record_id, record_id)
      %{kind: :workshop} -> fields
    end
  end

  defp native_load(%Entry{loader: %{type: :local, root: root}} = entry, _context) do
    with true <- is_binary(root) and Path.type(root) == :absolute and Path.expand(root) == root,
         true <-
           is_binary(entry.skill_id) and Path.type(entry.skill_id) == :relative and
             not String.contains?(entry.skill_id, ["\\", "\0"]) and
             Enum.all?(String.split(entry.skill_id, "/"), &(&1 not in ["", ".", ".."])),
         {:ok, content} <- local_content(root, entry.skill_id, instruction_limit(entry)) do
      {:ok, content}
    else
      false -> {:error, :unsafe_path}
      error -> error
    end
  end

  defp native_load(%Entry{loader: %{type: :workshop}} = entry, context) do
    execution = %{deadline: context.deadline, assert_live: fn -> body_alive(context) end}

    with :ok <- body_alive(context),
         {:ok, %{content: content}} <-
           SkillWorkshop.read_catalog_entry(context.workshop_scope, entry, execution),
         :ok <- body_alive(context),
         do: {:ok, content}
  end

  defp native_load(entry, context) do
    case load(
           entry,
           Map.put(context, :skill_loader, Application.get_env(:synapsis_core, :skill_loader))
         ) do
      {:ok, content} when is_binary(content) -> {:ok, content}
      _ -> {:error, :unavailable}
    end
  end

  @doc "Read one configured local skill document with path, identity, size and digest checks."
  def local_document(%Entry{authority: :local, loader: %{root: root}, skill_id: id} = entry) do
    with :ok <- local_path(root, id),
         {:ok, raw} <- local_content(root, id, @max_document),
         :ok <- local_digest(entry, raw),
         do: Parser.parse(raw)
  end

  defp local_content(root, skill_id, limit) do
    case read_file(Path.join([root, skill_id, "SKILL.md"]), limit) do
      {:error, :not_found} ->
        with {:ok, content} <- read_file(Path.join(root, "SKILL.md"), limit),
             {:ok, document} <- Parser.parse(content),
             true <- document.name == skill_id do
          {:ok, content}
        else
          false -> {:error, :not_found}
          {:error, reason} when is_atom(reason) -> {:error, reason}
          _ -> {:error, :invalid_document}
        end

      result ->
        result
    end
  end

  defp native_validate(%Entry{loader: %{type: :inline, canonical?: false}}, content, _trigger),
    do: {:ok, content}

  # The workshop's pinned source contract accepts metadata beyond the protocol
  # parser's canonical subset. Its owner already verified the complete selected
  # tree and exact document; do not reinterpret those authored bytes here.
  defp native_validate(%Entry{loader: %{type: :workshop}}, content, _trigger),
    do: {:ok, content}

  # Legacy explicit reads validate the document but do not apply automatic or
  # user-invocation eligibility. Keep that contract separate from auto reads.
  defp native_validate(entry, content, :explicit) do
    case validate_content(entry, content) do
      {:ok, content} -> {:ok, content}
      _ -> {:error, :invalid_document}
    end
  end

  defp native_validate(entry, content, :automatic) do
    with {:ok, content} <- validate_content(entry, content),
         {:ok, document} <- Parser.parse(content),
         {:ok, :eligible} <- Eligibility.evaluate(document, :automatic, %{enabled: true}) do
      {:ok, content}
    else
      _ -> {:error, :invalid_document}
    end
  end

  defp local_digest(%Entry{authority: :local, artifact_digest: digest}, content)
       when is_binary(digest) do
    if digest == digest(content), do: :ok, else: {:error, :digest_mismatch}
  end

  defp local_digest(_, _), do: :ok

  defp instruction_limit(%Entry{prompt_visible: false}), do: @non_prompt_instruction_bytes
  defp instruction_limit(_), do: @max_document

  defp instruction_size(%Entry{prompt_visible: false}, content)
       when is_binary(content) and byte_size(content) > @non_prompt_instruction_bytes,
       do: {:error, :file_limit}

  defp instruction_size(_entry, content), do: content_size(content)

  defp content_size(content) when is_binary(content) and byte_size(content) <= @max_document do
    if String.valid?(content), do: :ok, else: {:error, :invalid_document}
  end

  defp content_size(_), do: {:error, :file_limit}

  defp read_file(path, limit) do
    with {:ok, ancestors} <- ancestry(Path.dirname(path)),
         {:ok, stat} <- leaf(path, limit),
         {:ok, io} <- File.open(path, [:read, :binary, :raw]) do
      try do
        with {:ok, info} <- :file.read_file_info(io, time: :posix),
             true <- same_file?(stat, File.Stat.from_record(info)),
             {:ok, content} <- file_content(io, limit),
             :ok <- content_size(content),
             {:ok, after_info} <- :file.read_file_info(io, time: :posix),
             true <- same_file?(stat, File.Stat.from_record(after_info)),
             {:ok, ^ancestors} <- ancestry(Path.dirname(path)),
             {:ok, final} <- leaf(path, limit),
             true <- same_file?(stat, final) do
          {:ok, content}
        else
          false -> {:error, :unsafe_path}
          {:ok, _} -> {:error, :unsafe_path}
          error -> error
        end
      after
        File.close(io)
      end
    else
      {:error, :enoent} -> {:error, :not_found}
      error -> error
    end
  end

  defp file_content(io, limit) do
    case :file.read(io, limit + 1) do
      :eof -> {:ok, ""}
      {:ok, content} when byte_size(content) > limit -> {:error, :file_limit}
      result -> result
    end
  end

  defp ancestry(path) do
    path
    |> Path.split()
    |> Enum.scan(&Path.join(&2, &1))
    |> Enum.reduce_while({:ok, []}, fn component, {:ok, acc} ->
      case File.lstat(component, time: :posix) do
        {:ok, %{type: :directory} = stat} -> {:cont, {:ok, [{component, identity(stat)} | acc]}}
        {:ok, _} -> {:halt, {:error, :unsafe_path}}
        {:error, :enoent} -> {:halt, {:error, :not_found}}
        _ -> {:halt, {:error, :unavailable}}
      end
    end)
  end

  defp leaf(path, limit) do
    case File.lstat(path, time: :posix) do
      {:ok, %{type: :regular, links: 1, size: size} = stat} when size <= limit -> {:ok, stat}
      {:ok, %{type: :regular, links: 1}} -> {:error, :file_limit}
      {:ok, _} -> {:error, :unsafe_path}
      {:error, :enoent} -> {:error, :not_found}
      _ -> {:error, :unavailable}
    end
  end

  defp identity(stat), do: {stat.type, stat.major_device, stat.minor_device, stat.inode}

  defp same_file?(a, b),
    do:
      identity(a) == identity(b) and a.links == b.links and a.size == b.size and
        a.mtime == b.mtime and a.ctime == b.ctime

  defp options(opts, allowed) do
    if Keyword.keyword?(opts) and Enum.all?(opts, fn {key, _} -> key in allowed end) and
         length(opts) == length(Enum.uniq(Keyword.keys(opts))),
       do: :ok,
       else: {:error, :invalid_input}
  end

  defp valid_id?(id), do: is_binary(id) and match?({:ok, _}, Ecto.UUID.cast(id))

  defp output(public), do: {:ok, public}

  defp deadline(opts) do
    now = System.monotonic_time(:millisecond)
    value = Keyword.get(opts, :deadline, now + @timeout)

    cond do
      not is_integer(value) -> {:error, :invalid_input}
      value <= now -> {:error, :timeout}
      true -> {:ok, min(value, now + @timeout)}
    end
  end

  defp bounded(opts, fun, join_cleanup? \\ false) do
    with {:ok, end_time} <- deadline(opts) do
      owner = self()
      ref = make_ref()

      {guardian, monitor} =
        spawn_monitor(fn -> guard(owner, ref, end_time, fun, join_cleanup?) end)

      receive do
        {^ref, result} ->
          Process.demonitor(monitor, [:flush])
          result

        {:DOWN, ^monitor, :process, ^guardian, _} ->
          {:error, :worker_limit}
      end
    end
  end

  defp guard(owner, ref, deadline, fun, join_cleanup?) do
    owner_monitor = Process.monitor(owner)
    guardian = self()
    token = make_ref()

    context = %{
      deadline: deadline,
      cancelled?: fn ->
        not Process.alive?(owner) or System.monotonic_time(:millisecond) >= deadline
      end
    }

    {worker, monitor} =
      :erlang.spawn_opt(
        fn ->
          result =
            try do
              fun.(context)
            rescue
              _ -> {:error, :unavailable}
            catch
              _, _ -> {:error, :unavailable}
            end

          send(guardian, {token, result})
        end,
        [:monitor, {:max_heap_size, %{size: 1_000_000, kill: true, error_logger: false}}]
      )

    receive do
      {^token, result} -> send(owner, {ref, result})
      {:DOWN, ^monitor, :process, ^worker, _} -> send(owner, {ref, {:error, :worker_limit}})
      {:DOWN, ^owner_monitor, :process, ^owner, _} -> unwind(worker, monitor)
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        if join_cleanup? do
          unwind(worker, monitor)
          send(owner, {ref, {:error, :timeout}})
        else
          send(owner, {ref, {:error, :timeout}})
          unwind(worker, monitor)
        end
    end
  end

  # Let the protocol's cancellation checks unwind its try/after blocks. This
  # grace period is bounded; forced termination cannot promise artifact cleanup.
  defp unwind(worker, monitor) do
    receive do
      {:DOWN, ^monitor, :process, ^worker, _} -> :ok
    after
      11_000 ->
        Process.exit(worker, :kill)
        receive do: ({:DOWN, ^monitor, :process, ^worker, _} -> :ok)
    end
  end

  @doc false
  def load(%Entry{loader: %{type: :inline}, body: body}, _context) when is_binary(body),
    do: {:ok, body}

  def load(%Entry{loader: %{type: :local, root: root}} = entry, _context) when is_binary(root) do
    with {:ok, descriptors} <-
           Local.discover([%{source_id: entry.source_id, path: root, precedence: 0}]),
         descriptor when not is_nil(descriptor) <-
           Enum.find(descriptors, fn descriptor ->
             descriptor.ref.source_id == entry.source_id and
               descriptor.ref.skill_id == entry.skill_id
           end),
         {:ok, content} <- File.read(descriptor.path) do
      {:ok, content}
    else
      nil -> {:error, "Local skill is no longer available"}
      {:error, reason} -> {:error, format_error(reason)}
    end
  end

  def load(%Entry{loader: %{type: :backplane}} = entry, context) do
    case context[:skill_loader] do
      loader when is_function(loader, 2) -> loader.(entry, context)
      _ -> {:error, "Backplane Skill source is unavailable"}
    end
  end

  def load(_entry, _context), do: {:error, "Skill source is unavailable"}

  @doc false
  def validate_content(%Entry{loader: %{type: :inline, canonical?: false}}, content),
    do: {:ok, content}

  def validate_content(_entry, content) do
    with {:ok, document} <- Parser.parse(content),
         {:ok, document} <- Validator.validate(document, profile: :legacy) do
      {:ok, document.raw}
    else
      {:error, reason} -> {:error, format_error(reason)}
    end
  end

  defp format_error(%{message: message}) when is_binary(message), do: message
  defp format_error(reason), do: inspect(reason)
end
