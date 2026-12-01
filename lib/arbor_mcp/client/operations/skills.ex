defmodule Arbor.MCP.Client.Operations.Skills do
  @moduledoc """
  Client operations for the Skills extension (`io.modelcontextprotocol/skills`).

  A request is sent only to a server that declared the extension, and
  `resources/directory/read` only to one that declared `directoryRead`, as
  the specification requires of clients.
  """

  alias Arbor.MCP.Client.Internal.Request, as: ClientRequest
  alias Arbor.MCP.Client.Types
  alias Arbor.MCP.Error
  alias Arbor.MCP.Internal.{RequestParams, VersionRegistry}
  alias Arbor.MCP.Skills
  alias Arbor.MCP.Skills.{Extension, Skill}

  @type listing :: %{
          skills: [Skill.t()],
          invalid: [%{entry: term(), reason: term()}],
          next_cursor: String.t() | nil,
          ttl_ms: non_neg_integer(),
          cache_scope: String.t()
        }

  @type directory :: %{
          resources: [map()],
          next_cursor: String.t() | nil,
          ttl_ms: non_neg_integer(),
          cache_scope: String.t()
        }

  @type entry :: %{
          skill: Skill.t(),
          ttl_ms: non_neg_integer(),
          cache_scope: String.t()
        }

  @doc "Requests one page of the skills a server lists."
  @spec list(Types.client(), Types.request_opts()) :: {:ok, listing()} | {:error, term()}
  def list(client, opts \\ []) do
    {params, opts} = RequestParams.take_cursor(opts)

    with :ok <- require_extension(client),
         {:ok, result} <- request(client, "skills/list", params, opts),
         {:ok, entries} <- field(result, "skills", &is_list/1),
         {:ok, page} <- page(result) do
      {skills, invalid} =
        Enum.reduce(entries, {[], []}, fn entry, {skills, invalid} ->
          case Skills.parse_entry(entry) do
            {:ok, skill} -> {[skill | skills], invalid}
            {:error, reason} -> {skills, [%{entry: entry, reason: reason} | invalid]}
          end
        end)

      {:ok, Map.merge(page, %{skills: Enum.reverse(skills), invalid: Enum.reverse(invalid)})}
    end
  end

  @doc "Requests the entry of the skill whose `SKILL.md` is at `uri`."
  @spec get(Types.client(), String.t(), Types.request_opts()) :: {:ok, entry()} | {:error, term()}
  def get(client, uri, opts \\ []) when is_binary(uri) do
    with :ok <- require_extension(client),
         {:ok, result} <- request(client, "skills/get", RequestParams.uri(uri), opts),
         {:ok, entry} <- field(result, "skill", &is_map/1),
         {:ok, page} <- page(result),
         {:ok, skill} <- Skills.parse_entry(entry) do
      if skill.uri == uri,
        do: {:ok, %{skill: skill, ttl_ms: page.ttl_ms, cache_scope: page.cache_scope}},
        else: {:error, {:invalid_entry, "the server answered for #{skill.uri}"}}
    end
  end

  @doc "Requests one page of the direct children of a directory resource."
  @spec read_directory(Types.client(), String.t(), Types.request_opts()) ::
          {:ok, directory()} | {:error, term()}
  def read_directory(client, uri, opts \\ []) when is_binary(uri) do
    {cursor, opts} = RequestParams.take_cursor(opts)
    params = Map.merge(RequestParams.uri(uri), cursor)

    with :ok <- require_directory_read(client),
         {:ok, result} <- request(client, Extension.directory_method(), params, opts),
         {:ok, resources} <- field(result, "resources", &is_list/1),
         {:ok, page} <- page(result) do
      {:ok, Map.put(page, :resources, resources)}
    end
  end

  @doc """
  Reads one file of a skill and verifies it against the skill's manifest.

  A file the skill does not contain is refused without a request. The read
  may be answered from the client's response cache. A cached copy that fails
  verification may only be stale, so it is fetched once more from the
  server, within the caller's `:timeout`, before the failure is returned.
  """
  @spec read_file(Types.client(), Skill.t(), String.t(), Types.request_opts()) ::
          {:ok, binary()} | {:error, term()}
  def read_file(client, %Skill{} = skill, uri, opts \\ []) when is_binary(uri) do
    started = System.monotonic_time(:millisecond)

    with :ok <- require_extension(client),
         {:ok, listed} <- listed(skill, uri) do
      case fetch(client, skill, listed, opts) do
        {:failed, reason, true} -> refetch(client, skill, listed, opts, started, reason)
        {:failed, reason, false} -> {:error, reason}
        result -> result
      end
    end
  end

  # The cached copy failed. Only a copy the server now sends decides: if it
  # cannot be had in the time the caller allowed, the failure stands.
  defp refetch(client, skill, uri, opts, started, reason) do
    elapsed = System.monotonic_time(:millisecond) - started

    # The caller's total limit: :timeout, or :max_total_timeout when
    # :timeout only bounds the wait between progress notifications.
    limit = if opts[:reset_timeout_on_progress] == true, do: :max_total_timeout, else: :timeout

    opts =
      case Keyword.get(opts, limit) do
        total when is_integer(total) -> Keyword.put(opts, limit, total - elapsed)
        _default -> opts
      end

    if is_integer(opts[limit]) and opts[limit] <= 0 do
      {:error, reason}
    else
      case fetch(client, skill, uri, Keyword.put(opts, :cache_mode, :refresh)) do
        {:ok, content} -> {:ok, content}
        {:failed, fresh_reason, _cache_hit} -> {:error, fresh_reason}
        {:error, _not_fetched} -> {:error, reason}
      end
    end
  end

  # {:ok, content}; {:error, reason} when there is no result to check; or
  # {:failed, reason, cache_hit?} when the result does not hold the file the
  # manifest describes.
  defp fetch(client, skill, uri, opts) do
    opts = Keyword.put(opts, :mark_cache_hit, true)

    with {:ok, result} <- request(client, "resources/read", RequestParams.uri(uri), opts) do
      # The mark is this module's own; it is not part of the result.
      {cache_hit, result} = Map.pop(result, :cache_hit)
      cache_hit? = cache_hit == true

      with {:ok, contents} <- field(result, "contents", &is_list/1),
           {:ok, content} <- content(contents, uri),
           :ok <- Skills.verify_file(skill, uri, content) do
        {:ok, content}
      else
        {:error, reason} -> {:failed, reason, cache_hit?}
      end
    end
  end

  defp listed(skill, uri) do
    case Skills.manifest_uri(skill, uri) do
      {:ok, listed} -> {:ok, listed}
      :error -> {:error, {:not_in_manifest, uri}}
    end
  end

  defp content(contents, uri) do
    case Enum.find(contents, &(is_map(&1) and &1["uri"] == uri)) do
      %{"text" => text} when is_binary(text) ->
        {:ok, text}

      %{"blob" => blob} when is_binary(blob) ->
        case Base.decode64(blob, ignore: :whitespace) do
          {:ok, bytes} -> {:ok, bytes}
          :error -> {:error, {:invalid_content, uri}}
        end

      _missing ->
        {:error, {:invalid_content, uri}}
    end
  end

  defp field(result, key, valid?) do
    case result do
      %{^key => value} -> if valid?.(value), do: {:ok, value}, else: invalid(result)
      _missing -> invalid(result)
    end
  end

  defp invalid(result), do: {:error, {:invalid_result, result}}

  # nextCursor and the cache hints of one of the extension's own results.
  defp page(result) do
    cursor = result["nextCursor"]
    ttl = result["ttlMs"]
    scope = result["cacheScope"]

    if (is_nil(cursor) or is_binary(cursor)) and is_integer(ttl) and ttl >= 0 and
         scope in ["public", "private"],
       do: {:ok, %{next_cursor: cursor, ttl_ms: ttl, cache_scope: scope}},
       else: invalid(result)
  end

  # Results come back as maps, and errors as the structs every other client
  # operation returns. The extension's results are always complete: a server
  # that asks for input instead is refused, so the client's elicitation,
  # sampling and roots handlers are never run for a skill server.
  defp request(client, method, params, opts) do
    opts =
      opts
      |> Keyword.drop([:input_responses, :request_state])
      |> Keyword.merge(format: :map, mrtr: :refuse)

    case ClientRequest.make_request(client, method, params, opts, 10_000) do
      {:ok, %{"resultType" => type} = result} when type != "complete" -> invalid(result)
      {:ok, %{resultType: type} = result} when type != "complete" -> invalid(result)
      {:ok, %{} = result} -> {:ok, result}
      {:ok, other} -> invalid(other)
      {:input_required, _round} -> {:error, {:invalid_result, :input_required}}
      {:error, reason} -> {:error, error(reason)}
    end
  end

  defp error(%{"code" => code} = error) when is_integer(code) do
    %Error.ProtocolError{
      code: code,
      message: Map.get(error, "message", "Unknown error"),
      data: Map.get(error, "data")
    }
  end

  defp error(%{type: :transport_error, reason: reason} = error) do
    Error.transport_error(Map.get(error, :transport), reason, %{
      message: Map.get(error, :message)
    })
  end

  # A result the client itself refused: one that asked for input, or one
  # without its cache hints.
  defp error(%Error.ProtocolError{data: %{"reason" => "input_required_refused"}}),
    do: {:invalid_result, :input_required}

  defp error(%{type: :protocol_error, reason: reason} = error) when not is_struct(error),
    do: {:invalid_result, reason}

  defp error(reason), do: reason

  # The extension exists only from MCP 2026-07-28, whatever an earlier
  # revision's server puts in its capabilities.
  defp require_extension(client) do
    with {:ok, capabilities} <- Arbor.MCP.Client.server_capabilities(client),
         {:ok, version} <- Arbor.MCP.Client.negotiated_version(client) do
      if Extension.declared?(capabilities) and is_binary(version) and
           VersionRegistry.modern?(version),
         do: :ok,
         else: {:error, :skills_not_supported}
    end
  end

  defp require_directory_read(client) do
    with :ok <- require_extension(client),
         {:ok, capabilities} <- Arbor.MCP.Client.server_capabilities(client) do
      if Extension.directory_read?(capabilities),
        do: :ok,
        else: {:error, :directory_read_not_supported}
    end
  end
end
