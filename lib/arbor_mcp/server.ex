defmodule Arbor.MCP.Server do
  @moduledoc """
  Public server-side helpers for running MCP servers.

  Server implementations should use `Arbor.MCP.Server.Handler` directly. For a
  declarative handler DSL, combine it with `Arbor.MCP.Server.DSL`:

      defmodule MyServer do
        use Arbor.MCP.Server.Handler
        use Arbor.MCP.Server.DSL

        tool "echo", "Echo input" do
          param :message, :string, required: true

          run fn %{message: message}, state ->
            {:ok, %{text: message}, state}
          end
        end
      end

  Use `Arbor.MCP.Server.start_link/1` with `handler: MyServer` for startup,
  or supervise `{Arbor.MCP.Server, handler: MyServer, transport: :beam}`.
  The constructor returns a runtime supervisor; these helpers
  accept that supervisor, its registered name or its opaque runtime reference.
  Runtime-backed helpers return `{:error, :server_busy}` when their admission
  lane is full. Controls issued inside a callback carry its invocation scope,
  so cancelled callbacks cannot send controls to a replacement peer.

  Inside an HTTP callback, notification helpers address that invocation's
  request-owned SSE response or its exact live legacy session stream. Legacy
  session acceptance appends a durable replay event; it is not a receipt for
  client bytes. Pressure or cancellation after an accepted append does not
  roll the event back or retry it. Modern topic notifications use the runtime's
  scoped subscription service and its publication authorization rules.

  Static definitions use `Arbor.MCP.Server.DSL`, including compile-time components.
  To change what a running server offers, `add_tool/3`, `add_resource/3`,
  `add_resource_template/3` and `add_prompt/3` register a definition with a
  function, the `remove_*` functions take it away, and each change notifies
  clients that the list changed, like `registerTool` in the TypeScript SDK and
  `AddTool` in Go. Handlers can also keep their own catalog in a process or ETS
  table and call `notify_tools_changed/1` and its siblings. The former
  `Server.Tools` family was removed in v2.

  > #### Protocol-deprecated features {: .warning}
  >
  > MCP 2026-07-28 deprecated Roots, Sampling, and protocol Logging. ArborMCP
  > retains their public APIs in ArborMCP 2.x for pinned legacy protocol
  > revisions and 2026-07-28 compatibility. New implementations should pass directories through tool
  > parameters, resource URIs, or server configuration; call LLM provider APIs
  > directly; and use stderr or OpenTelemetry for operational logs.
  """

  alias Arbor.MCP.Server.{HandlerServer, Registry, Runtime, StdioServer}

  alias Arbor.MCP.Server.Runtime.{
    Admission,
    CallbackContext,
    Diagnostics,
    HTTPNotifications,
    HTTPReverse,
    Ref
  }

  @type server :: Runtime.server()

  @doc """
  Starts a linked MCP runtime using a handler and an explicit transport.

  `handler: MyHandler` is required. `:transport` defaults to `:beam`; supported
  transports are `:beam`, `:test`, `:stdio` and `:http`. Plain Handler and DSL
  modules share this constructor; generated `MyHandler.start_link/1` delegates
  here. Every transport returns the runtime supervisor PID.

  Runtime startup/shutdown budgets and transport options are passed through.
  Standalone HTTP selects an installed backend and owns its listener. Mounting
  HttpPlug in a host uses a separate runtime and borrows the host's listener.
  Stdio borrows its IO devices. See the Runtime and HTTP listener guides.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    transport = Keyword.get(opts, :transport, :beam)
    opts = Keyword.put(opts, :transport, transport)

    case transport do
      type when type in [:beam, :test] -> HandlerServer.start_link(opts)
      :stdio -> StdioServer.start_link(opts)
      :http -> Runtime.start_link(opts)
      type -> {:error, {:unsupported_transport, type}}
    end
  end

  @doc "Returns the supervisor child specification for `start_link/1`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    Diagnostics.child_spec(%{
      id: Keyword.get(opts, :id, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor,
      restart: :permanent,
      shutdown: Keyword.get(opts, :shutdown_timeout_ms, 5_000)
    })
  end

  @doc """
  Stops a runtime through its bounded ownership cleanup.

  Accepts its supervisor PID, registered name or opaque Runtime reference.
  The configured overall shutdown budget is captured once by Runtime.stop/2;
  cleanup errors remain errors. Borrowed host listeners and IO devices survive.
  A parent supervisor still applies its restart policy: remove a managed child
  through its parent when the endpoint should remain stopped.
  """
  @spec stop(Arbor.MCP.Server.Runtime.server(), term()) :: :ok | {:error, term()}
  def stop(server, reason \\ :normal), do: Runtime.stop(server, reason)

  @doc "Returns tagged runtime statistics; the runtime reference stays opaque."
  @spec stats(Arbor.MCP.Server.Runtime.server()) :: {:ok, map()} | {:error, term()}
  def stats(server), do: Runtime.stats(server)

  @doc "Returns runtime statistics or raises when the runtime is unavailable."
  @spec stats!(Arbor.MCP.Server.Runtime.server()) :: map()
  def stats!(server), do: Runtime.stats!(server)

  @doc """
  Sends a log message through the server.

  MCP protocol Logging is deprecated as of 2026-07-28. This API remains
  available in ArborMCP 2.x for pinned legacy protocol revisions. Prefer stderr on stdio or
  OpenTelemetry for new observability integrations.
  """
  @spec send_log_message(server(), atom() | String.t(), String.t(), map()) ::
          :ok | {:error, atom()}
  def send_log_message(server, level, message, data) do
    cast_control(server, {:send_log_message, level, message, data})
  end

  @doc """
  Sends a ping request to the connected client.
  """
  @spec ping(server(), timeout()) :: {:ok, map()} | {:error, any()}
  def ping(server, timeout \\ 5000) do
    call_control(server, :ping, timeout)
  end

  @doc """
  Lists roots available from the connected client.

  MCP Roots is deprecated as of 2026-07-28. This API remains available
  in ArborMCP 2.x for pinned legacy protocol revisions. New implementations should pass
  directories or files via tool parameters, resource URIs, or server
  configuration.
  """
  @spec list_roots(server(), timeout()) :: {:ok, %{roots: [map()]}} | {:error, any()}
  def list_roots(server, timeout \\ 5000) do
    call_control(server, {:list_roots, timeout}, timeout)
  end

  @doc """
  Notifies the client that the server's roots have changed.

  MCP Roots is deprecated as of 2026-07-28 and retained in ArborMCP 2.x for pinned legacy protocol revisions.
  Prefer explicit tool parameters, resource URIs, or server configuration for
  new implementations.
  """
  @spec notify_roots_changed(server()) :: :ok | {:error, atom()}
  def notify_roots_changed(server) do
    cast_control(server, :notify_roots_changed)
  end

  @doc """
  Sends a progress notification to the client.
  """
  @spec notify_progress(server(), any(), number()) :: :ok | {:error, atom()}
  def notify_progress(server, progress_token, progress) do
    cast_control(server, {:notify_progress, progress_token, progress, nil})
  end

  @doc """
  Sends a progress notification with a total to the client.
  """
  @spec notify_progress(server(), any(), number(), number()) :: :ok | {:error, atom()}
  def notify_progress(server, progress_token, progress, total) do
    cast_control(server, {:notify_progress, progress_token, progress, total})
  end

  @doc """
  Sends a resource update notification for subscribed clients.
  """
  @spec notify_resource_update(server(), String.t()) :: :ok | {:error, atom()}
  def notify_resource_update(server, uri) do
    cast_control(server, {:notify_resource_update, uri})
  end

  @doc """
  Publishes an addressed HTTP resource update from the active handler callback.

  `delivered` counts acceptance for currently live session streams, not client
  byte delivery. Outside a callback, returns `{:error, :no_request_context}`.
  """
  @spec notify_resource_update(String.t()) ::
          %{
            subscribers: non_neg_integer(),
            delivered: non_neg_integer()
          }
          | {:error, term()}
  def notify_resource_update(uri) when is_binary(uri) do
    Arbor.MCP.HttpPlug.broadcast_resource_update(uri)
  end

  @doc """
  Notifies subscribed clients that the resource list has changed.

  On an HTTP runtime, outside a callback, the change goes to every matching
  `subscriptions/listen` stream and to every legacy Streamable HTTP session
  with an open GET stream; a session without one misses it. It returns `:ok`
  when all of them took it, and `{:error, :partially_delivered}` when some
  didn't. `notify_tools_changed/1` and `notify_prompts_changed/1` work the
  same way.
  """
  @spec notify_resources_changed(server()) :: :ok | {:error, atom()}
  def notify_resources_changed(server) do
    cast_control(server, {:notify_resources_changed})
  end

  @doc """
  Notifies subscribed clients that the tools list has changed.
  """
  @spec notify_tools_changed(server()) :: :ok | {:error, atom()}
  def notify_tools_changed(server) do
    cast_control(server, {:notify_tools_changed})
  end

  @doc """
  Notifies subscribed clients that the prompts list has changed.
  """
  @spec notify_prompts_changed(server()) :: :ok | {:error, atom()}
  def notify_prompts_changed(server) do
    cast_control(server, {:notify_prompts_changed})
  end

  @doc """
  Adds a tool to a running server, or replaces the one with the same name,
  and notifies clients that the tool list changed.

  `tool` is the definition as `tools/list` shows it, with atom or string keys.
  `name` is required, `inputSchema` defaults to `%{"type" => "object"}`, and
  `outputSchema` is optional. Both schemas are checked now. `fun` gets the
  arguments as a string-keyed map, after they are validated against
  `inputSchema`; as for DSL tools, arguments or a structured result that
  fail their schema come back as an `isError` tool result. `fun` returns
  what `handle_call_tool/3` would without the state: a result such as `Arbor.MCP.Server.Result.text/1` or a map,
  `{:ok, result}` or `{:error, reason}`. It runs in the request's callback
  worker, inside `Arbor.MCP.Server.Context`.

      :ok =
        Arbor.MCP.Server.add_tool(server, %{name: "greet", inputSchema: schema}, fn args ->
          Arbor.MCP.Server.Result.text("Hello, \#{args["name"]}")
        end)

  Registered tools are listed after the handler's own and take precedence
  over a handler tool with the same name. Once a kind has entries, the server
  advertises it with `listChanged: true`; declare the capability yourself if
  clients connect before you add the first one. Entries last as long as the
  runtime supervisor.
  """
  @spec add_tool(server(), map(), (map() -> term())) :: :ok | {:error, term()}
  def add_tool(server, tool, fun), do: register(server, :tool, tool, fun)

  @doc "Removes a tool added with `add_tool/3` and notifies clients."
  @spec remove_tool(server(), String.t()) :: :ok | {:error, :not_found | term()}
  def remove_tool(server, name), do: unregister(server, :tool, name)

  @doc """
  Adds a resource to a running server, or replaces the one with the same URI,
  and notifies clients that the resource list changed.

  `resource` needs `uri` and `name`. `fun` gets the URI and returns its
  contents: a string (text with the resource's `mimeType`), a contents map or
  list of them, `{:ok, contents}` or `{:error, reason}`. See `add_tool/3` for
  how registered entries are listed and advertised.
  """
  @spec add_resource(server(), map(), (String.t() -> term())) :: :ok | {:error, term()}
  def add_resource(server, resource, fun), do: register(server, :resource, resource, fun)

  @doc "Removes a resource added with `add_resource/3` and notifies clients."
  @spec remove_resource(server(), String.t()) :: :ok | {:error, :not_found | term()}
  def remove_resource(server, uri), do: unregister(server, :resource, uri)

  @doc """
  Adds a resource template to a running server, or replaces the one with the
  same `uriTemplate`, and notifies clients that the resource list changed.

  `template` needs `uriTemplate` (RFC 6570) and `name`. `fun` gets the URI
  being read and the template's variables, string-keyed and percent-decoded,
  and returns contents as for `add_resource/3`. Exact resources are matched
  before templates, and templates in the order they were added.
  """
  @spec add_resource_template(server(), map(), (String.t(), map() -> term())) ::
          :ok | {:error, term()}
  def add_resource_template(server, template, fun),
    do: register(server, :resource_template, template, fun)

  @doc "Removes a resource template added with `add_resource_template/3`."
  @spec remove_resource_template(server(), String.t()) :: :ok | {:error, :not_found | term()}
  def remove_resource_template(server, uri_template),
    do: unregister(server, :resource_template, uri_template)

  @doc """
  Adds a prompt to a running server, or replaces the one with the same name,
  and notifies clients that the prompt list changed.

  `prompt` needs `name`, and may list `arguments`. `fun` gets the arguments
  map and returns a string (one user message), a result with `messages`,
  `{:ok, result}` or `{:error, reason}`.
  """
  @spec add_prompt(server(), map(), (map() -> term())) :: :ok | {:error, term()}
  def add_prompt(server, prompt, fun), do: register(server, :prompt, prompt, fun)

  @doc "Removes a prompt added with `add_prompt/3` and notifies clients."
  @spec remove_prompt(server(), String.t()) :: :ok | {:error, :not_found | term()}
  def remove_prompt(server, name), do: unregister(server, :prompt, name)

  @doc """
  Adds a skill to a running server, or replaces the one with the same URI.

  `skill` comes from `Arbor.MCP.Skills.load/2`, `load_all/2` or `new/2`. The
  server then declares the Skills extension (`io.modelcontextprotocol/skills`)
  with `directoryRead`, lists the skill in `skills/list`, answers `skills/get`
  for it, serves its files through `resources/read` and lists its directories
  through `resources/directory/read`. The extension's methods exist only in
  MCP 2026-07-28; a legacy client can still read the files as resources.

  The exception is a handler that serves skills of its own through
  `c:Arbor.MCP.Server.Handler.handle_get_skill/2` without the directory
  callback: `directoryRead` promises every skill directory the server serves,
  so that server declares the extension without it and does not answer
  `resources/directory/read`.

  The skill's files are kept in memory as loaded, and a skill whose manifest
  does not match its files is refused, so the digests the server publishes
  match what it serves. Add the skill again to publish a change. The
  extension has no change notification: clients see the new manifest when
  they next call `skills/list` or `skills/get`.

  A file URI has one content. Skills can share a file, as a nested skill
  shares its files with the skill around it, but adding a skill that would
  change a file another skill still publishes returns
  `{:error, {:uri_conflict, uri}}`. Replace such skills together with
  `add_skills/3`.

  A skill's file and a resource added with `add_resource/3` cannot share a
  URI: whichever is added second is refused with
  `{:error, {:uri_conflict, uri}}`.

  ## Options

    * `:listed` - include the skill in `skills/list` (default `true`). An
      unlisted skill is still served by URI.
    * `:list_resource` - also list the skill's `SKILL.md` in `resources/list`,
      with the frontmatter's `name` and `description` (default `false`).
      Clients without the extension can then find it. Clients are notified
      when this changes what the resource list shows, including when a later
      call without the option removes the entry. The entry is removed with
      the skill, not with `remove_resource/2`.
  """
  @spec add_skill(server(), Arbor.MCP.Skills.Skill.t(), keyword()) :: :ok | {:error, term()}
  def add_skill(server, %Arbor.MCP.Skills.Skill{} = skill, opts \\ []),
    do: add_skills(server, [skill], opts)

  @doc """
  Adds or replaces several skills at once, such as everything
  `Arbor.MCP.Skills.load_all/2` returned.

  Either all are added or none is. Skills that share files, such as a skill
  and the skills nested in it, must be replaced together when a shared file
  changes; see `add_skill/3`, whose options this takes.
  """
  @spec add_skills(server(), [Arbor.MCP.Skills.Skill.t()], keyword()) :: :ok | {:error, term()}
  def add_skills(server, skills, opts \\ []) when is_list(skills) do
    with {:ok, registry} <- registry(server),
         {:ok, resources_changed?} <- Registry.put_skills(registry, skills, opts) do
      if resources_changed?, do: notify_changed(server, :resource)
      :ok
    end
  end

  @doc "Removes a skill added with `add_skill/3`, by the URI of its `SKILL.md`."
  @spec remove_skill(server(), String.t()) :: :ok | {:error, :not_found | term()}
  def remove_skill(server, uri) when is_binary(uri) do
    with {:ok, registry} <- registry(server),
         {:ok, unlisted?} <- Registry.delete_skill(registry, uri) do
      if unlisted?, do: notify_changed(server, :resource)
      :ok
    end
  end

  defp register(server, kind, definition, fun) do
    with {:ok, registry} <- registry(server),
         :ok <- Registry.put(registry, kind, definition, fun),
         do: notify_changed(server, kind)
  end

  defp unregister(server, kind, id) do
    with {:ok, registry} <- registry(server),
         :ok <- Registry.delete(registry, kind, id),
         do: notify_changed(server, kind)
  end

  defp registry(server) do
    with {:ok, runtime} <- Runtime.ref(server) do
      case Registry.of_table(Ref.table(runtime)) do
        nil -> {:error, :runtime_unavailable}
        registry -> {:ok, registry}
      end
    end
  end

  # The change is made whether or not a client is connected to hear about it.
  defp notify_changed(server, kind) do
    _result =
      case kind do
        :tool -> notify_tools_changed(server)
        :prompt -> notify_prompts_changed(server)
        _resource -> notify_resources_changed(server)
      end

    :ok
  end

  @doc """
  Gets the list of pending request IDs on the server.
  """
  @spec get_pending_requests(server()) :: [Arbor.MCP.Types.request_id()] | {:error, atom()}
  def get_pending_requests(server) do
    call_control(server, :get_pending_requests)
  end

  @doc """
  Sends a cancellation notification to the server.
  """
  @spec cancel_request(server(), Arbor.MCP.Types.request_id(), String.t() | nil) ::
          :ok | {:error, atom()}
  def cancel_request(server, request_id, reason \\ nil) do
    params = %{"requestId" => request_id}
    params = if reason, do: Map.put(params, "reason", reason), else: params
    cast_control(server, {:notification, "notifications/cancelled", params})
  end

  @doc """
  Sends a `sampling/createMessage` request to the connected client.

  MCP Sampling is deprecated as of 2026-07-28. This API remains available
  in ArborMCP 2.x for pinned legacy protocol revisions. New implementations should integrate
  directly with an LLM provider API.
  """
  @spec create_message(server(), map()) :: {:ok, map()} | {:error, term()}
  def create_message(server, params) do
    case call_control(server, {:create_message, params}) do
      {:error, {:unknown_call, _request}} -> {:error, :not_implemented}
      result -> result
    end
  end

  @doc false
  # Sends one of a handler's MRTR input requests to a legacy client as the
  # server-to-client request it stands for, from inside the callback (see
  # Arbor.MCP.Server.Dispatch).
  @spec legacy_input(String.t(), map(), pos_integer()) :: {:ok, map()} | {:error, term()}
  # The edge checks that the connection's negotiated revision and the
  # client's declared capabilities allow the request before sending it.
  def legacy_input(method, params, timeout),
    do: call_control(self(), {:legacy_input, method, params, timeout}, timeout)

  @doc """
  Calls a custom handler callback through the runtime's bounded scheduler.

  The callback returns `{:reply, reply, next_state}`. Deferred `GenServer.reply/2`,
  continuation and process-stop return forms are unsupported. A finite caller
  timeout ends the wait without cancelling accepted work or leaking late replies.
  Its `from` retains the original caller PID with a callback-owned proxy reply
  tag. Treat that tag as opaque; a direct reply to it cannot settle the caller's
  request or bypass the scheduler's state commit.
  """
  def call(server, request, timeout \\ 5_000) do
    case Runtime.ref(server) do
      {:ok, runtime} ->
        case Runtime.request(runtime, %{"payload" => request},
               kind: :call,
               via_edge: true,
               await_timeout: timeout
             ) do
          {:ok, reply} -> reply
          error -> error
        end

      {:error, _reason} ->
        case without_edge(server) do
          {:ok, address} -> GenServer.call(address, request, timeout)
          {:error, _reason} -> {:error, :runtime_unavailable}
        end
    end
  end

  @doc """
  Queues a custom handler cast through the runtime's bounded scheduler.

  The callback returns `{:noreply, next_state}`; its state commits in the same
  order as accepted RPC and custom-call work.
  """
  def cast(server, request) do
    case Runtime.edge(server) do
      {:ok, edge} ->
        case Runtime.submit(server, %{"payload" => request},
               kind: :cast,
               via_edge: true,
               owner: edge,
               reply_to: edge
             ) do
          {:ok, _token} -> :ok
          error -> error
        end

      {:error, _reason} ->
        case without_edge(server) do
          {:ok, address} -> GenServer.cast(address, request)
          {:error, _reason} -> {:error, :runtime_unavailable}
        end
    end
  end

  defp call_control(server, request, timeout \\ 5_000) do
    with {:ok, server} <- control_server(server) do
      case HTTPReverse.call(server, request, timeout) do
        :not_http_request -> call_native_control(server, request, timeout)
        result -> result
      end
    end
  end

  defp call_native_control(server, request, timeout) do
    case Runtime.ref(server) do
      {:ok, runtime} ->
        payload = {:edge_call, request, control_origin()}

        case Runtime.request(runtime, %{"payload" => payload},
               kind: :edge_control,
               origin: control_origin(),
               via_edge: true,
               await_timeout: timeout
             ) do
          {:ok, reply} -> reply
          error -> error
        end

      {:error, _reason} ->
        case without_edge(server) do
          {:ok, address} -> GenServer.call(address, request, timeout)
          {:error, _reason} -> {:error, :runtime_unavailable}
        end
    end
  end

  defp cast_control(server, request) do
    with {:ok, server} <- control_server(server) do
      case HTTPNotifications.cast(server, request) do
        :not_http_request -> cast_native_control(server, request)
        result -> result
      end
    end
  end

  # A runtime without an edge process (HTTP) takes no custom calls, casts or
  # native controls; messaging its supervisor would crash it. Anything else
  # is addressed directly.
  defp without_edge(server) do
    case Runtime.ref(server) do
      {:ok, _runtime} -> {:error, :runtime_unavailable}
      {:error, _reason} -> Ref.address(server)
    end
  end

  defp cast_native_control(server, request) do
    case Runtime.edge(server) do
      {:ok, edge} ->
        payload = {:edge_cast, request, control_origin()}

        case Runtime.submit(server, %{"payload" => payload},
               kind: :edge_control,
               origin: control_origin(),
               via_edge: true,
               reply_to: edge
             ) do
          {:ok, _token} -> :ok
          error -> error
        end

      {:error, _reason} ->
        # An HTTP runtime has no edge; its list changes go to listeners.
        case Runtime.ref(server) do
          {:ok, runtime} ->
            HTTPNotifications.publish(runtime, request)

          {:error, _reason} ->
            case Ref.address(server) do
              {:ok, address} -> GenServer.cast(address, request)
              {:error, _reason} -> {:error, :runtime_unavailable}
            end
        end
    end
  end

  # Legacy inline stdio callbacks used self() as the server. Only the exact
  # active worker self target resolves through its original invocation.
  defp control_server(server) do
    case if(server == self(), do: CallbackContext.current()) do
      nil ->
        {:ok, server}

      %{runtime: runtime} = invocation ->
        with {:ok, runtime} <- Runtime.ref(runtime),
             true <- Admission.origin_active?(Ref.table(runtime), invocation) do
          {:ok, runtime}
        else
          _ -> {:error, :request_cancelled}
        end
    end
  end

  defp control_origin do
    case CallbackContext.current() do
      nil -> nil
      invocation -> Map.take(invocation, [:scope, :token, :generation])
    end
  end

  @doc """
  Builds an `elicitation/create` entry for a modern MRTR `input_required` result.

  This is a builder, not a server-to-client POST. Return it from a tool,
  resource, or prompt handler inside `{:input_required, requests, state}`.
  On a modern connection the client satisfies the request through MRTR; you
  do not POST `elicitation/create` yourself.

  Form mode uses `message` plus `requested_schema` (or `requestedSchema`).
  URL mode uses `mode: "url"` and `url`. `elicitationId` is generated when
  omitted.

  Keys may be atoms or strings, in snake_case or camelCase.

  ## Examples

      requests = %{
        "profile" =>
          Arbor.MCP.Server.elicit(%{
            message: "Choose a display name",
            requested_schema: %{
              "type" => "object",
              "properties" => %{"name" => %{"type" => "string"}}
            }
          })
      }

      {:input_required, requests, state}

      requests = %{
        "login" =>
          Arbor.MCP.Server.elicit(%{
            message: "Sign in to continue",
            mode: "url",
            url: "https://auth.example.com/login"
          })
      }

  The raw `%{"method" => "elicitation/create", "params" => ...}` map is
  equivalent.
  """
  @spec elicit(map()) :: %{String.t() => term()}
  def elicit(params) when is_map(params) do
    %{
      "method" => "elicitation/create",
      "params" => elicit_params(params)
    }
  end

  @doc """
  Sends a legacy `elicitation/create` request to the current scoped client.

  This waits under the original invocation deadline. An HTTP callback requires
  its exact live legacy session stream; modern handlers use `elicit/1` inside
  an MRTR `input_required` result. Accepted durable requests are never retried.

  Returns `{:ok, result}` with the client's answer, or `{:error, reason}`.
  `:invalid_elicitation_params` means the params break the protocol's
  ElicitRequest schema and were never sent. `:timeout` means time ran out
  before the client answered, including while the params were still being
  validated, so it says nothing about the params.
  """
  @spec elicit(server(), map(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def elicit(server, params, timeout \\ 5_000)

  def elicit(server, params, timeout)
      when is_map(params) and is_integer(timeout) and timeout > 0 and timeout <= 4_294_967_295 do
    call_control(server, {:elicit, elicit_params(params), timeout}, timeout)
  end

  def elicit(_server, _params, timeout)
      when not is_integer(timeout) or timeout <= 0 or timeout > 4_294_967_295,
      do: {:error, :invalid_reverse_timeout}

  def elicit(_server, _params, _timeout), do: {:error, :invalid_elicitation_params}

  defp elicit_params(params) do
    message = elicit_get(params, :message) || ""

    if elicit_url_mode?(params) do
      elicit_url_params(params, message)
    else
      schema = elicit_get(params, :requested_schema) || %{}
      %{"message" => message, "requestedSchema" => schema}
    end
  end

  defp elicit_url_mode?(params) do
    case elicit_get(params, :mode) do
      mode when mode in ["url", :url] -> true
      mode when mode in ["form", :form] -> false
      _other -> is_binary(elicit_get(params, :url))
    end
  end

  defp elicit_url_params(params, message) do
    url = elicit_get(params, :url) || ""
    id = elicit_get(params, :elicitation_id)

    %{
      "message" => message,
      "mode" => "url",
      "url" => url,
      "elicitationId" => elicit_id(id)
    }
  end

  defp elicit_id(id) when is_binary(id) and id != "", do: id

  defp elicit_id(_id) do
    "elicit-#{System.unique_integer([:positive, :monotonic])}"
  end

  @elicit_aliases %{
    message: ["message", :message],
    requested_schema: [
      "requestedSchema",
      :requestedSchema,
      "requested_schema",
      :requested_schema
    ],
    mode: ["mode", :mode],
    url: ["url", :url],
    elicitation_id: [
      "elicitationId",
      :elicitationId,
      "elicitation_id",
      :elicitation_id
    ]
  }

  defp elicit_get(map, key) do
    Enum.find_value(@elicit_aliases[key], fn alias_key ->
      if Map.has_key?(map, alias_key), do: Map.get(map, alias_key)
    end)
  end
end
