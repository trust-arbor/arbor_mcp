defmodule Arbor.MCP.Client.Operations.Skills do
  @moduledoc """
  Client operations for the Skills extension (`io.modelcontextprotocol/skills`).

  A request is sent only to a server that declared the extension, and
  `resources/directory/read` only to one that declared `directoryRead`, as
  the specification requires of clients.
  """

  alias Arbor.MCP.Client.Internal.Request, as: ClientRequest
  alias Arbor.MCP.Client.Types
  alias Arbor.MCP.Internal.RequestParams
  alias Arbor.MCP.Skills
  alias Arbor.MCP.Skills.{Extension, Skill}

  @type listing :: %{
          skills: [Skill.t()],
          invalid: [%{entry: term(), reason: term()}],
          next_cursor: String.t() | nil,
          ttl_ms: non_neg_integer() | nil,
          cache_scope: String.t() | nil
        }

  @type directory :: %{
          resources: [map()],
          next_cursor: String.t() | nil,
          ttl_ms: non_neg_integer() | nil,
          cache_scope: String.t() | nil
        }

  @doc "Requests one page of the skills a server lists."
  @spec list(Types.client(), Types.request_opts()) :: {:ok, listing()} | {:error, term()}
  def list(client, opts \\ []) do
    {params, opts} = RequestParams.take_cursor(opts)

    with :ok <- require_extension(client),
         {:ok, %{"skills" => entries} = result} when is_list(entries) <-
           request(client, "skills/list", params, opts, 10_000) do
      {skills, invalid} =
        Enum.reduce(entries, {[], []}, fn entry, {skills, invalid} ->
          case Skills.parse_entry(entry) do
            {:ok, skill} -> {[skill | skills], invalid}
            {:error, reason} -> {skills, [%{entry: entry, reason: reason} | invalid]}
          end
        end)

      {:ok,
       result
       |> page()
       |> Map.merge(%{skills: Enum.reverse(skills), invalid: Enum.reverse(invalid)})}
    else
      {:ok, other} -> {:error, {:invalid_result, other}}
      error -> error
    end
  end

  @doc "Requests the entry of the skill whose `SKILL.md` is at `uri`."
  @spec get(Types.client(), String.t(), Types.request_opts()) ::
          {:ok, Skill.t()} | {:error, term()}
  def get(client, uri, opts \\ []) when is_binary(uri) do
    with :ok <- require_extension(client),
         {:ok, %{"skill" => entry}} <-
           request(client, "skills/get", RequestParams.uri(uri), opts, 10_000),
         {:ok, %Skill{uri: ^uri} = skill} <- Skills.parse_entry(entry) do
      {:ok, skill}
    else
      {:ok, %Skill{uri: other}} ->
        {:error, {:invalid_entry, "the server answered for #{other}"}}

      {:ok, other} ->
        {:error, {:invalid_result, other}}

      error ->
        error
    end
  end

  @doc "Requests one page of the direct children of a directory resource."
  @spec read_directory(Types.client(), String.t(), Types.request_opts()) ::
          {:ok, directory()} | {:error, term()}
  def read_directory(client, uri, opts \\ []) when is_binary(uri) do
    {cursor, opts} = RequestParams.take_cursor(opts)
    params = Map.merge(RequestParams.uri(uri), cursor)

    with :ok <- require_directory_read(client),
         {:ok, %{"resources" => resources} = result} when is_list(resources) <-
           request(client, Extension.directory_method(), params, opts, 10_000) do
      {:ok, result |> page() |> Map.put(:resources, resources)}
    else
      {:ok, other} -> {:error, {:invalid_result, other}}
      error -> error
    end
  end

  @doc """
  Reads one file of a skill and verifies it against the skill's manifest.

  A file the manifest does not list is refused without a request.
  """
  @spec read_file(Types.client(), Skill.t(), String.t(), Types.request_opts()) ::
          {:ok, binary()} | {:error, term()}
  def read_file(client, %Skill{} = skill, uri, opts \\ []) when is_binary(uri) do
    with :ok <- listed(skill, uri),
         {:ok, %{"contents" => contents}} when is_list(contents) <-
           request(client, "resources/read", RequestParams.uri(uri), opts, 10_000),
         {:ok, content} <- content(contents, uri),
         :ok <- Skills.verify_file(skill, uri, content) do
      {:ok, content}
    else
      {:ok, other} -> {:error, {:invalid_result, other}}
      error -> error
    end
  end

  defp listed(%Skill{resources: :dynamic}, _uri), do: :ok

  defp listed(%Skill{resources: resources}, uri) do
    if Enum.any?(resources, &(&1.uri == uri)), do: :ok, else: {:error, {:not_in_manifest, uri}}
  end

  defp content(contents, uri) do
    case Enum.find(contents, &(is_map(&1) and &1["uri"] == uri)) do
      %{"text" => text} when is_binary(text) ->
        {:ok, text}

      %{"blob" => blob} when is_binary(blob) ->
        case Base.decode64(blob) do
          {:ok, bytes} -> {:ok, bytes}
          :error -> {:error, {:invalid_content, uri}}
        end

      _missing ->
        {:error, {:invalid_content, uri}}
    end
  end

  defp page(result) do
    %{
      next_cursor: result["nextCursor"],
      ttl_ms: result["ttlMs"],
      cache_scope: result["cacheScope"]
    }
  end

  defp request(client, method, params, opts, timeout) do
    ClientRequest.make_request(client, method, params, Keyword.put(opts, :format, :map), timeout)
  end

  defp require_extension(client) do
    with {:ok, capabilities} <- Arbor.MCP.Client.server_capabilities(client) do
      if Extension.declared?(capabilities), do: :ok, else: {:error, :skills_not_supported}
    end
  end

  defp require_directory_read(client) do
    with {:ok, capabilities} <- Arbor.MCP.Client.server_capabilities(client) do
      cond do
        Extension.directory_read?(capabilities) -> :ok
        Extension.declared?(capabilities) -> {:error, :directory_read_not_supported}
        true -> {:error, :skills_not_supported}
      end
    end
  end
end
