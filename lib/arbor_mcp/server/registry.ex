defmodule Arbor.MCP.Server.Registry do
  @moduledoc false

  # Tools, resources, resource templates and prompts added to a running
  # server with Arbor.MCP.Server.add_tool/3 and its siblings. Each runtime
  # owns one table, so entries survive restarts of the runtime's children.
  # Dispatch lists entries after the handler's own, routes calls to them
  # first, and advertises their capabilities.

  alias Arbor.MCP.Content.SchemaPolicy
  alias Arbor.MCP.Server.ResultNormalizer
  alias Arbor.MCP.Server.Runtime.CallbackContext

  @kinds [:tool, :resource, :resource_template, :prompt]

  @type kind :: :tool | :resource | :resource_template | :prompt | :skill
  @type entry :: %{
          required(:kind) => kind(),
          required(:id) => String.t(),
          required(:definition) => map(),
          required(:seq) => integer(),
          optional(:fun) => function(),
          optional(:input_schema) => term(),
          optional(:output_schema) => term(),
          optional(:root) => String.t(),
          optional(:files) => [{String.t(), String.t()}],
          optional(:listed) => boolean(),
          optional(:skill) => boolean()
        }

  @doc false
  def new, do: :ets.new(__MODULE__, [:set, :public, read_concurrency: true])

  @doc false
  # The registry of the runtime running the current callback, if any.
  def current do
    case CallbackContext.current() do
      %{table: table} -> of_table(table)
      _outside -> nil
    end
  end

  @doc false
  def of_table(table) do
    case :ets.lookup(table, :registry) do
      [{:registry, registry}] -> registry
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc false
  @spec put(:ets.tid(), kind(), map(), function()) :: :ok | {:error, term()}
  def put(registry, kind, definition, fun) when kind in @kinds and is_map(definition) do
    definition = ResultNormalizer.stringify_keys(definition)

    with :ok <- check_fun(kind, fun),
         {:ok, id} <- identifier(kind, definition),
         {:ok, definition, input, output} <- schemas(kind, definition) do
      entry = %{
        kind: kind,
        id: id,
        definition: definition,
        fun: fun,
        input_schema: input,
        output_schema: output,
        seq: System.unique_integer([:monotonic])
      }

      insert(registry, kind, id, entry)
    end
  end

  def put(_registry, kind, _definition, _fun), do: {:error, {:invalid_definition, kind}}

  # A resource is checked against the skills' files and inserted under the
  # skills' write lock, so neither can slip in between the other's check and
  # its write.
  defp insert(registry, :resource, uri, entry) do
    locked(registry, fn ->
      with :ok <- not_a_skill_file(registry, uri) do
        :ets.insert(registry, {{:resource, uri}, entry})
        :ok
      end
    end)
  end

  defp insert(registry, kind, id, entry) do
    :ets.insert(registry, {{kind, id}, entry})
    :ok
  end

  # A URI is a skill's file or a resource added by hand, never both: the
  # list entry and the bytes read would otherwise have different owners.
  defp not_a_skill_file(registry, uri) do
    if match?({:ok, _file}, skill_file(registry, uri)),
      do: {:error, {:uri_conflict, uri}},
      else: :ok
  end

  @doc false
  @spec delete(:ets.tid(), kind(), String.t()) :: :ok | {:error, :not_found}
  # A resource a skill listed is the skill's to remove, with remove_skill/2.
  def delete(registry, :resource, uri) do
    locked(registry, fn ->
      case :ets.lookup(registry, {:resource, uri}) do
        [{_key, %{skill: true}}] ->
          {:error, :not_found}

        [{key, _entry}] ->
          :ets.delete(registry, key)
          :ok

        [] ->
          {:error, :not_found}
      end
    end)
  end

  def delete(registry, kind, id) do
    case :ets.take(registry, {kind, id}) do
      [_entry] -> :ok
      [] -> {:error, :not_found}
    end
  end

  @doc false
  @spec entries(:ets.tid() | nil, kind()) :: [entry()]
  def entries(nil, _kind), do: []

  def entries(registry, kind) do
    registry
    |> :ets.match_object({{kind, :_}, :_})
    |> Enum.map(fn {_key, entry} -> entry end)
    |> Enum.sort_by(& &1.seq)
  end

  @doc false
  @spec lookup(:ets.tid() | nil, kind(), term()) :: {:ok, entry()} | :error
  def lookup(nil, _kind, _id), do: :error

  def lookup(registry, kind, id) when is_binary(id) do
    case :ets.lookup(registry, {kind, id}) do
      [{_key, entry}] -> {:ok, entry}
      [] -> :error
    end
  end

  def lookup(_registry, _kind, _id), do: :error

  @doc false
  @spec any?(:ets.tid() | nil, kind()) :: boolean()
  def any?(nil, _kind), do: false

  def any?(registry, kind),
    do: :ets.match_object(registry, {{kind, :_}, :_}, 1) != :"$end_of_table"

  # Skills (io.modelcontextprotocol/skills).
  #
  # A skill's entry is one row, {:skill, SKILL.md URI}, and each file is one
  # row, {:skill_file, file URI}, so listing skills never copies file
  # contents out of the table and a file URI has exactly one content. Skills
  # can share a file (a nested skill's files also belong to the enclosing
  # skill), so a file row records which skills own it. Writers take a lock:
  # two concurrent updates would otherwise each delete the other's files.

  @doc false
  # Returns whether the update changed what resources/list shows.
  @spec put_skills(:ets.tid(), [Arbor.MCP.Skills.Skill.t()], keyword()) ::
          {:ok, boolean()} | {:error, term()}
  def put_skills(registry, skills, opts) when is_list(skills) do
    locked(registry, fn ->
      with :ok <- each(skills, &check_skill/1),
           :ok <- distinct(skills),
           {:ok, contents} <- batch_contents(skills),
           :ok <- check_paths(registry, skills, contents),
           :ok <- check_other_skills(registry, skills, contents),
           :ok <- check_resources(registry, contents) do
        write_skills(registry, skills, opts)
      end
    end)
  end

  @doc false
  # Returns whether the skill's SKILL.md was listed in resources/list.
  @spec delete_skill(:ets.tid(), String.t()) :: {:ok, boolean()} | {:error, :not_found}
  def delete_skill(registry, uri) do
    locked(registry, fn ->
      case :ets.lookup(registry, {:skill, uri}) do
        [{_key, entry}] ->
          {kept, emptied} = released(registry, for({file, _mime} <- entry.files, do: file), [uri])
          # The entries go first: a file may outlive them for a moment, but
          # neither skills/get nor resources/list advertises a file that is
          # already gone.
          :ets.delete(registry, {:skill, uri})
          unlisted? = unlist_resource(registry, uri)
          :ets.insert(registry, kept)
          Enum.each(emptied, &:ets.delete(registry, &1))
          {:ok, unlisted?}

        [] ->
          {:error, :not_found}
      end
    end)
  end

  defp locked(registry, fun) do
    :global.trans({{__MODULE__, registry}, self()}, fun, [node()])
  end

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # The manifest must describe exactly the files held, byte for byte: it is
  # what clients verify against.
  defp check_skill(%Arbor.MCP.Skills.Skill{resources: resources, files: files} = skill)
       when is_list(resources) and is_map(files) do
    described = Map.new(resources, &{&1.uri, {&1.digest, &1.size}})

    held =
      Map.new(files, fn {uri, %{content: content, mime_type: mime}} when is_binary(mime) ->
        {uri, {Arbor.MCP.Skills.digest(content), byte_size(content)}}
      end)

    if described == held and is_map_key(held, skill.uri) and map_size(held) == length(resources),
      do: :ok,
      else: {:error, {:invalid_definition, :skill}}
  rescue
    _error -> {:error, {:invalid_definition, :skill}}
  end

  defp check_skill(_skill), do: {:error, {:invalid_definition, :skill}}

  # A skill appears once in an update.
  defp distinct(skills) do
    case skills |> Enum.map(& &1.uri) |> Enum.frequencies() |> Enum.find(&(elem(&1, 1) > 1)) do
      {uri, _count} -> {:error, {:duplicate_skill, uri}}
      nil -> :ok
    end
  end

  # No file may sit where another skill has a directory, in the update or
  # among the files of the skills that stay.
  defp check_paths(registry, skills, contents) do
    replaced = Enum.map(skills, & &1.uri)

    staying =
      :ets.select(registry, [{{{:skill_file, :"$1"}, %{owners: :"$2"}}, [], [{{:"$1", :"$2"}}]}])
      |> Enum.reject(fn {uri, owners} ->
        owners -- replaced == [] or is_map_key(contents, uri)
      end)
      |> Enum.map(&elem(&1, 0))

    files = Map.keys(contents) ++ staying
    all = MapSet.new(files)

    each(files, fn uri ->
      if Enum.any?(ancestors(uri), &MapSet.member?(all, &1)),
        do: {:error, {:uri_conflict, uri}},
        else: :ok
    end)
  end

  defp ancestors(uri) do
    case enclosing_roots(uri) do
      [_self | above] -> above
      [] -> []
    end
  end

  # One content and one media type per file URI across the skills being
  # added together.
  defp batch_contents(skills) do
    skills
    |> Enum.flat_map(fn skill ->
      for %{uri: uri, digest: digest} <- skill.resources,
          do: {uri, {digest, skill.files[uri].mime_type}}
    end)
    |> Enum.reduce_while({:ok, %{}}, fn {uri, content}, {:ok, acc} ->
      case acc do
        %{^uri => other} when other != content -> {:halt, {:error, {:uri_conflict, uri}}}
        _unseen_or_same -> {:cont, {:ok, Map.put(acc, uri, content)}}
      end
    end)
  end

  # A file shared with a skill that is not being replaced must keep the
  # content that skill's manifest publishes.
  defp check_other_skills(registry, skills, contents) do
    replaced = MapSet.new(skills, & &1.uri)

    contents
    |> Map.keys()
    |> each(fn uri ->
      case :ets.lookup(registry, {:skill_file, uri}) do
        [{_key, %{digest: digest, mime_type: mime, owners: owners}}] ->
          if {digest, mime} == contents[uri] or Enum.all?(owners, &MapSet.member?(replaced, &1)),
            do: :ok,
            else: {:error, {:uri_conflict, uri}}

        [] ->
          :ok
      end
    end)
  end

  # Every row of the update goes in with one insert, so a reader sees all of
  # the skills as they were or all of them as they are now, never a manifest
  # beside another skill's version of a shared file.
  defp write_skills(registry, skills, opts) do
    resource? = Keyword.get(opts, :list_resource, false) == true
    replaced = Enum.map(skills, & &1.uri)

    previous =
      for uri <- replaced, {_key, entry} <- :ets.lookup(registry, {:skill, uri}), into: %{} do
        {uri, entry}
      end

    # Unset or nil is the default: listed.
    listed? = Keyword.get(opts, :listed, true) != false
    entries = Enum.map(skills, &skill_row(&1, previous, listed?))
    files = file_rows(registry, skills, replaced)
    written = MapSet.new(files, fn {{:skill_file, uri}, _row} -> uri end)

    dropped =
      for {_uri, entry} <- previous,
          {file, _mime} <- entry.files,
          not MapSet.member?(written, file),
          uniq: true,
          do: file

    resources = if resource?, do: Enum.map(skills, &skill_resource(registry, &1)), else: []

    # What resources/list shows changes when a listed entry is new or
    # described differently, or when one is dropped.
    listed_changed? =
      Enum.any?(resources, fn {key, entry} ->
        case :ets.lookup(registry, key) do
          [{^key, %{definition: definition}}] -> definition != entry.definition
          [] -> true
        end
      end)

    {kept, emptied} = released(registry, dropped, replaced)
    :ets.insert(registry, entries ++ files ++ kept ++ resources)
    Enum.each(emptied, &:ets.delete(registry, &1))

    unlisted? =
      not resource? and
        replaced |> Enum.map(&unlist_resource(registry, &1)) |> Enum.any?()

    {:ok, listed_changed? or unlisted?}
  end

  # A resource added by hand may not sit at the URI of a skill's file.
  defp check_resources(registry, contents) do
    contents
    |> Map.keys()
    |> each(fn uri ->
      case :ets.lookup(registry, {:resource, uri}) do
        [{_key, %{skill: true}}] -> :ok
        [{_key, _by_hand}] -> {:error, {:uri_conflict, uri}}
        [] -> :ok
      end
    end)
  end

  defp skill_row(skill, previous, listed) do
    entry = %{
      kind: :skill,
      id: skill.uri,
      root: skill.root,
      definition: Arbor.MCP.Skills.entry(skill),
      files: for({uri, file} <- skill.files, do: {uri, file.mime_type}),
      listed: listed,
      # A replaced skill keeps its place in the listing, so a client paging
      # through it does not see the skill twice.
      seq:
        case Map.fetch(previous, skill.uri) do
          {:ok, %{seq: seq}} -> seq
          :error -> System.unique_integer([:monotonic])
        end
    }

    {{:skill, skill.uri}, entry}
  end

  # One row per file URI, owned by every skill of the update that lists it
  # and by the skills outside the update that already did.
  defp file_rows(registry, skills, replaced) do
    for skill <- skills, {uri, file} <- skill.files, uniq: true do
      others =
        case :ets.lookup(registry, {:skill_file, uri}) do
          [{_key, %{owners: owners}}] -> owners -- replaced
          [] -> []
        end

      owners = for(owner <- skills, is_map_key(owner.files, uri), do: owner.uri) ++ others

      row = %{
        uri: uri,
        mime_type: file.mime_type,
        content: file.content,
        digest: Arbor.MCP.Skills.digest(file.content),
        owners: Enum.uniq(owners)
      }

      {{:skill_file, uri}, row}
    end
  end

  # With :list_resource, a skill's SKILL.md is also an entry of
  # resources/list, described by its frontmatter as the Skills specification
  # recommends. Reads never reach the function: dispatch serves a skill's
  # files from their own rows first.
  defp skill_resource(registry, skill) do
    # A skill listed again keeps its place in resources/list.
    seq =
      case :ets.lookup(registry, {:resource, skill.uri}) do
        [{_key, %{skill: true, seq: seq}}] -> seq
        _new -> System.unique_integer([:monotonic])
      end

    entry = %{
      kind: :resource,
      id: skill.uri,
      definition: %{
        "uri" => skill.uri,
        "name" => skill.frontmatter["name"],
        "description" => skill.frontmatter["description"],
        "mimeType" => skill.files[skill.uri].mime_type
      },
      fun: fn uri ->
        {:error,
         Arbor.MCP.Error.protocol_error(
           Arbor.MCP.Protocol.ErrorCodes.invalid_params(),
           "Resource not found: #{uri}"
         )}
      end,
      input_schema: nil,
      output_schema: nil,
      seq: seq,
      skill: true
    }

    {{:resource, skill.uri}, entry}
  end

  # Removes a resource entry a skill listed, and says whether there was one.
  defp unlist_resource(registry, uri) do
    case :ets.lookup(registry, {:resource, uri}) do
      [{key, %{skill: true}}] -> :ets.delete(registry, key)
      _other -> false
    end
  end

  # The file rows that lose `owners`: those another skill still owns, with
  # their new owner lists, and the keys of those nobody owns any more.
  defp released(registry, files, owners) do
    Enum.reduce(files, {[], []}, fn file, {kept, emptied} ->
      case :ets.lookup(registry, {:skill_file, file}) do
        [{key, row}] ->
          case row.owners -- owners do
            [] -> {kept, [key | emptied]}
            rest -> {[{key, %{row | owners: rest}} | kept], emptied}
          end

        [] ->
          {kept, emptied}
      end
    end)
  end

  @doc false
  # One page of listed skills in the order they were first added, and the
  # position of the last one when more follow.
  @spec skills_page(:ets.tid() | nil, integer() | nil, pos_integer()) ::
          {[map()], integer() | nil}
  def skills_page(nil, _after_seq, _limit), do: {[], nil}

  def skills_page(registry, after_seq, limit) do
    listed =
      registry
      |> entries(:skill)
      |> Enum.filter(&(&1.listed and (is_nil(after_seq) or &1.seq > after_seq)))

    case Enum.split(listed, limit) do
      {page, []} -> {page, nil}
      {page, _more} -> {page, List.last(page).seq}
    end
  end

  @doc false
  @spec skill_file(:ets.tid() | nil, term()) :: {:ok, map()} | :error
  def skill_file(nil, _uri), do: :error

  def skill_file(registry, uri) when is_binary(uri) do
    case :ets.lookup(registry, {:skill_file, uri}) do
      [{_key, file}] -> {:ok, file}
      [] -> :error
    end
  end

  def skill_file(_registry, _uri), do: :error

  @doc false
  # The direct children of a directory at or below a registered skill's root:
  # {uri, mime_type} for a file, {uri, :directory} for a subdirectory. Only
  # the skills that contain the directory contribute, so a skill nested
  # below it shows only as far as an enclosing skill's manifest includes it.
  @spec skill_directory(:ets.tid() | nil, term()) ::
          {:ok, [{String.t(), String.t() | :directory}]} | :not_a_directory | :error
  def skill_directory(nil, _uri), do: :error

  def skill_directory(registry, uri) when is_binary(uri) do
    files =
      for root <- enclosing_roots(uri),
          {:ok, entry} <- [lookup(registry, :skill, root <> "/SKILL.md")],
          file <- entry.files,
          do: file

    files = Enum.uniq_by(files, &elem(&1, 0))

    cond do
      files == [] -> :error
      Enum.any?(files, fn {file, _mime} -> file == uri end) -> :not_a_directory
      true -> directory_children(files, uri <> "/")
    end
  end

  def skill_directory(_registry, _uri), do: :error

  # `uri` and each of its ancestors, down to scheme://first-segment.
  defp enclosing_roots(uri) do
    case String.split(uri, "://", parts: 2) do
      [scheme, path] when path != "" ->
        segments = String.split(path, "/")

        if "" in segments do
          []
        else
          for count <- length(segments)..1//-1,
              do: scheme <> "://" <> Enum.join(Enum.take(segments, count), "/")
        end

      _other ->
        []
    end
  end

  defp directory_children(files, prefix) do
    children =
      for {file, mime} <- files, String.starts_with?(file, prefix), uniq: true do
        rest = binary_part(file, byte_size(prefix), byte_size(file) - byte_size(prefix))

        case String.split(rest, "/", parts: 2) do
          [_name] -> {file, mime}
          [name, _below] -> {prefix <> name, :directory}
        end
      end

    if children == [], do: :error, else: {:ok, Enum.sort(children)}
  end

  defp check_fun(:resource_template, fun) when is_function(fun, 2), do: :ok
  defp check_fun(kind, fun) when kind != :resource_template and is_function(fun, 1), do: :ok
  defp check_fun(kind, _fun), do: {:error, {:invalid_function, kind}}

  defp identifier(:tool, %{"name" => name}), do: non_empty(name, :tool)
  defp identifier(:prompt, %{"name" => name}), do: non_empty(name, :prompt)

  defp identifier(:resource, %{"uri" => uri, "name" => name}) when is_binary(name),
    do: non_empty(uri, :resource)

  defp identifier(:resource_template, %{"uriTemplate" => template, "name" => name})
       when is_binary(name),
       do: non_empty(template, :resource_template)

  defp identifier(kind, _definition), do: {:error, {:invalid_definition, kind}}

  defp non_empty(id, kind) do
    if is_binary(id) and String.trim(id) != "",
      do: {:ok, id},
      else: {:error, {:invalid_definition, kind}}
  end

  # A tool's input schema defaults to an object. Both schemas are checked when
  # the tool is added, as the TypeScript and Java SDKs do.
  defp schemas(:tool, definition) do
    definition = Map.put_new(definition, "inputSchema", %{"type" => "object"})

    with {:ok, input} <- compile(definition["inputSchema"]),
         {:ok, output} <- compile(definition["outputSchema"]) do
      {:ok, definition, input, output}
    end
  end

  defp schemas(_kind, definition), do: {:ok, definition, nil, nil}

  defp compile(nil), do: {:ok, nil}

  defp compile(schema) do
    case SchemaPolicy.compile(schema) do
      {:ok, compiled} -> {:ok, compiled}
      {:error, reason} -> {:error, {:invalid_schema, SchemaPolicy.format_error(reason)}}
    end
  end
end
