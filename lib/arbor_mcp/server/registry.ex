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
          optional(:listed) => boolean()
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

      :ets.insert(registry, {{kind, id}, entry})
      :ok
    end
  end

  def put(_registry, kind, _definition, _fun), do: {:error, {:invalid_definition, kind}}

  @doc false
  @spec delete(:ets.tid(), kind(), String.t()) :: :ok | {:error, :not_found}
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

  # Skills (io.modelcontextprotocol/skills). A skill's entry and each of its
  # files are separate rows, so listing skills never copies file contents out
  # of the table.

  @doc false
  @spec put_skill(:ets.tid(), Arbor.MCP.Skills.Skill.t(), keyword()) :: :ok | {:error, term()}
  def put_skill(registry, %Arbor.MCP.Skills.Skill{resources: resources} = skill, opts)
      when is_list(resources) and map_size(skill.files) == length(resources) do
    entry = %{
      kind: :skill,
      id: skill.uri,
      root: skill.root,
      definition: Arbor.MCP.Skills.entry(skill),
      listed: Keyword.get(opts, :listed, true),
      seq: System.unique_integer([:monotonic])
    }

    files =
      for {uri, file} <- skill.files,
          do: {{:skill_file, skill.uri, uri}, Map.take(file, [:uri, :mime_type, :content])}

    stale =
      for [uri] <- :ets.match(registry, {{:skill_file, skill.uri, :"$1"}, :_}),
          not is_map_key(skill.files, uri),
          do: uri

    :ets.insert(registry, [{{:skill, skill.uri}, entry} | files])
    Enum.each(stale, &:ets.delete(registry, {:skill_file, skill.uri, &1}))
    :ok
  end

  def put_skill(_registry, _skill, _opts), do: {:error, {:invalid_definition, :skill}}

  @doc false
  @spec delete_skill(:ets.tid(), String.t()) :: :ok | {:error, :not_found}
  def delete_skill(registry, uri) do
    case :ets.take(registry, {:skill, uri}) do
      [_entry] ->
        :ets.match_delete(registry, {{:skill_file, uri, :_}, :_})
        :ok

      [] ->
        {:error, :not_found}
    end
  end

  @doc false
  # One page of listed skills in the order they were added, and the cursor
  # for the next page.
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
    case :ets.match_object(registry, {{:skill_file, :_, uri}, :_}, 1) do
      {[{_key, file}], _continuation} -> {:ok, file}
      _none -> :error
    end
  end

  def skill_file(_registry, _uri), do: :error

  @doc false
  # The direct children of a directory at or below a registered skill's root:
  # {uri, mime_type} for a file, {uri, :directory} for a subdirectory.
  @spec skill_directory(:ets.tid() | nil, term()) ::
          {:ok, [{String.t(), String.t() | :directory}]} | :not_a_directory | :error
  def skill_directory(nil, _uri), do: :error

  def skill_directory(registry, uri) when is_binary(uri) do
    roots = for entry <- entries(registry, :skill), do: entry.root
    prefix = uri <> "/"

    files =
      :ets.select(registry, [
        {{{:skill_file, :_, :"$1"}, %{mime_type: :"$2"}}, [], [{{:"$1", :"$2"}}]}
      ])

    cond do
      not Enum.any?(roots, &(uri == &1 or String.starts_with?(uri, &1 <> "/"))) -> :error
      Enum.any?(files, fn {file, _mime} -> file == uri end) -> :not_a_directory
      true -> directory_children(files, prefix)
    end
  end

  def skill_directory(_registry, _uri), do: :error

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
