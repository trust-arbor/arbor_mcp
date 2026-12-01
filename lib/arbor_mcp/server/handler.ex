defmodule Arbor.MCP.Server.Handler do
  @moduledoc """
  This module implements the standard MCP specification.

  Behaviour for implementing MCP server handlers.

  This behaviour defines callbacks for handling MCP protocol operations,
  including tools, resources, prompts, and retained compatibility features.

  > #### Protocol-deprecated callbacks {: .warning}
  >
  > MCP 2026-07-28 deprecated Roots, Sampling, and protocol Logging. ArborMCP
  > retains `handle_list_roots/1`, `handle_create_message/2`, and
  > `handle_set_log_level/2` in
  > ArborMCP 2.x for pinned legacy protocol revisions. For new implementations, pass
  > directories explicitly, call LLM provider APIs directly, and use stderr or
  > OpenTelemetry for logging.

  The handler behaviour pattern is an implementation detail but all callbacks
  correspond to official MCP protocol methods.

  ## Metadata (_meta) Support

  Handlers receive metadata passed by clients through the `_meta` field:

  - For `handle_call_tool/3`: The `_meta` field is included in the arguments map
  - For list operations: The cursor parameter may be a map containing `_meta`
  - For other operations: Check the params for `_meta` field

  Modern handlers can inspect the validated callback context and report
  progress on the originating request's response stream:

      def handle_call_tool("my_tool", arguments, state) do
        if Arbor.MCP.Server.Context.progress_token() do
          :ok = Arbor.MCP.Server.Context.report_progress(25, 100, "Working")
        end

        # Process arguments and return the final response...
      end

  ## Required client capabilities

  A modern handler that cannot continue without a capability declared in the
  request may return the standard `-32021` error reason:

      {:error,
       Arbor.MCP.Error.missing_required_client_capability(%{"sampling" => %{}}),
       state}

  ArborMCP preserves that protocol error, including its
  `data.requiredCapabilities` field, across every server transport.

  ## Tool definitions for the `Mcp-Param` check

  A modern `tools/call` over Streamable HTTP is checked against the
  `x-mcp-header` annotations of the tool's definition before
  `c:handle_call_tool/3` runs. The server gets that definition from
  `c:handle_get_tool/2` when the handler defines it, and otherwise by walking
  `c:handle_list_tools/2` from the first page until the tool turns up.

  On a Runtime, which serves every `Arbor.MCP.HttpPlug` mount, that walk
  calls `c:handle_list_tools/2` in the `tools/call` request's context. A list
  callback that must tell the two apart can read
  `Arbor.MCP.Server.Context.current().method`: `"tools/list"` for a client's
  listing and `"tools/call"` for the check. Leaving the tool out of the
  list for `"tools/call"` skips the check, so define `c:handle_get_tool/2`
  instead.

  The server trusts the definition `c:handle_get_tool/2` returns and doesn't
  compare it with the list. It must be the definition `tools/list`
  advertises for that name, with the same `inputSchema` and every
  `x-mcp-header` annotation; one without an annotation lets through
  requests the walk would reject. Return `nil` when unsure: the server then
  walks the list. The DSL's generated callback reads the same definitions
  as its `tools/list`, and the DSL leaves it out for a module that
  overrides `c:handle_list_tools/2`.

  ## Basic Example

  > #### Tip
  > For most servers, prefer the declarative DSL instead of implementing
  > these callbacks by hand:
  >
  > ```elixir
  > defmodule MyServer do
  >   use Arbor.MCP.Server.Handler
  >   use Arbor.MCP.Server.DSL, name: "my-server", version: "1.0.0"
  >
  >   tool "calculate", "Perform calculations" do
  >     param :expression, :string, required: true
  >     run fn %{expression: expr}, state ->
  >       # ... compute ...
  >       {:ok, %{content: [%{type: "text", text: "Result: ..."}]}, state}
  >     end
  >   end
  > end
  > ```
  >
  > Raw callbacks are useful when capabilities are fully dynamic.

      defmodule MyServer do
        use Arbor.MCP.Server.Handler

        @impl true
        def handle_initialize(params, state) do
          # Check client's protocol version
          client_version = params["protocolVersion"]

          # Accept 2025-03-26 or propose 2024-11-05 as fallback
          negotiated_version = case client_version do
            "2025-03-26" -> "2025-03-26"
            "2024-11-05" -> "2024-11-05"
            _ -> "2025-03-26"  # Propose latest as default
          end

          {:ok, %{
            protocolVersion: negotiated_version,
            serverInfo: %{
              name: "my-server",
              version: "1.0.0"
            },
            capabilities: %{
              tools: %{},
              resources: %{},
              prompts: %{},
              sampling: %{}  # Enable LLM features
            }
          }, state}
        end

        @impl true
        def handle_list_tools(_cursor, state) do
          tools = [
            %{
              name: "calculate",
              description: "Perform calculations",
              inputSchema: %{
                type: "object",
                properties: %{
                  expression: %{type: "string"}
                },
                required: ["expression"]
              }
            }
          ]
          {:ok, tools, nil, state}
        end

        @impl true
        def handle_call_tool("calculate", params, state) do
          # Your tool implementation
          case eval_expression(params["expression"]) do
            {:ok, result} ->
              # Send progress updates if token provided
              if Arbor.MCP.Server.Context.progress_token() do
                :ok = Arbor.MCP.Server.Context.report_progress(100, 100, "Complete")
              end

              {:ok, %{content: [%{type: "text", text: "Result: \#{result}"}]}, state}

            {:error, reason} ->
              # Return tool execution error with isError flag
              error_result = %{
                content: [%{type: "text", text: "Calculation failed: \#{reason}"}],
                isError: true
              }
              {:ok, error_result, state}
          end
        end
      end

  ## Advanced Features

  ### Structured Tool Output (Draft Feature)

  > #### Draft Feature {: .info}
  > This implements the MCP specification feature from version 2025-06-18.

  Example implementation:

      defmodule WeatherServer do
        use Arbor.MCP.Server.Handler

        @impl true
        def handle_list_tools(_cursor, state) do
          tools = [
            %{
              name: "get_weather",
              description: "Get current weather data",
              inputSchema: %{
                type: "object",
                properties: %{
                  location: %{type: "string", description: "City name"}
                },
                required: ["location"]
              },
              # Draft feature: declare expected output structure
              outputSchema: %{
                type: "object",
                properties: %{
                  temperature: %{type: "number", description: "Temperature in Celsius"},
                  conditions: %{type: "string", description: "Weather conditions"},
                  humidity: %{type: "number", description: "Humidity percentage"}
                },
                required: ["temperature", "conditions"]
              }
            }
          ]
          {:ok, tools, nil, state}
        end

        @impl true
        def handle_call_tool("get_weather", %{"location" => location}, state) do
          # Fetch weather data (example implementation)
          # In real code, this would call an actual weather API
          temp = 22.5
          conditions = "Partly cloudy"
          humidity = 65

          # Return both unstructured and structured content
          result = %{
            content: [%{
              type: "text",
              text: "Current weather in \#{location}: \#{temp}°C, \#{conditions}"
            }],
            # Draft feature: structured content matching outputSchema
            structuredContent: %{
              "temperature" => temp,
              "conditions" => conditions,
              "humidity" => humidity
            }
          }

          {:ok, result, state}
        end

        # ... other callbacks ...
      end

  ### Sampling/LLM Integration

      @impl Arbor.MCP.Server.Handler
      def handle_create_message(params, state) do
        messages = params["messages"]
        model_prefs = params["modelPreferences"]

        # Integrate with your LLM provider
        response = call_llm_api(messages, model_prefs)

        result = %{
          content: %{type: "text", text: response.text},
          model: response.model,
          stopReason: "stop"
        }

        {:ok, result, state}
      end

  ### Progress Notifications

  For a modern streamable-HTTP request, report progress synchronously from the
  callback. Each notification is written to that request's SSE response before
  the final JSON-RPC response. The callback context is intentionally not
  inherited by detached processes, because they could outlive or lose the
  association with the originating request.

      @impl true
      def handle_call_tool("process_file", params, state) do
        file_path = params["path"]

        if Arbor.MCP.Server.Context.progress_token() do
          :ok = Arbor.MCP.Server.Context.report_progress(10, 100, "Starting")
        end

        result = process_file(file_path)

        if Arbor.MCP.Server.Context.progress_token() do
          :ok = Arbor.MCP.Server.Context.report_progress(100, 100, "Complete")
        end

        {:ok, %{content: [%{type: "text", text: result}]}, state}
      end

  Transport-aware legacy servers may continue to use
  `Arbor.MCP.Server.notify_progress/4` with their server process and explicit
  progress token.

  ### Dynamic Content Notifications

  Notify clients when your server's content changes:

      def add_new_tool(server, tool_def) do
        # Add tool to your server state
        # Then notify clients
        Arbor.MCP.Server.notify_tools_changed(server)
      end

      def update_resource(server, uri) do
        # Update the resource
        # Then notify clients
        Arbor.MCP.Server.notify_resource_update(server, uri)
      end

  ## Callback Reference

  The `use` macro provides default implementations for optional callbacks.
  You only need to implement the callbacks for features your server supports.

  A default answers its method with the JSON-RPC error `-32601` (Method not
  found), as the MCP specification asks for a method behind a capability the
  server did not advertise. Over modern Streamable HTTP that error is sent
  with HTTP status `404`. The defaults for `logging/setLevel` and
  `notifications/elicitation/complete` succeed instead, and with
  `tasks: :store` the task defaults serve the task store.

  A server that does serve the method's capability answers the part a
  handler leaves out as the TypeScript SDK does, not with `-32601`:
  `resources/list`, `resources/templates/list` and `prompts/list` with an
  empty list (plus any entries added with `Arbor.MCP.Server.add_tool/3` and
  its siblings), `completion/complete` with no values, and `resources/read`
  or `prompts/get` for an unknown name as not found. The server serves a
  capability when it advertises it in `server/discover`: through the DSL,
  through such added entries, or through the handler's own
  `__server_capabilities__/0`. A DSL prompt argument without `complete:`
  therefore completes to nothing.
  """

  @type state :: any()
  @type initialize_result :: Arbor.MCP.Types.initialize_result()
  @type tool :: Arbor.MCP.Types.tool()
  @type resource :: Arbor.MCP.Types.resource()
  @type prompt :: Arbor.MCP.Types.prompt()
  @type input_required_return ::
          {:input_required, %{String.t() => map()}, state()}
          | {:input_required, %{String.t() => map()}, request_state :: term(), state()}

  @typedoc """
  A map with string keys, as decoded JSON has. The server stringifies atom
  keys before it sends a result, so a callback may answer with either form.
  A typespec cannot name a string key, so Dialyzer checks this form only as
  a map with string keys.
  """
  @type string_keyed :: %{optional(String.t()) => term()}

  @typedoc """
  A `resource_link` content block, which a prompt message may carry (MCP
  2025-06-18 and later). `t:Arbor.MCP.Types.content/0` does not include it.
  """
  @type resource_link :: %{
          required(:type) => :resource_link | String.t(),
          required(:uri) => String.t(),
          required(:name) => String.t(),
          optional(:title) => String.t(),
          optional(:description) => String.t(),
          optional(:mimeType) => String.t(),
          optional(:annotations) => Arbor.MCP.Types.annotations(),
          optional(:size) => non_neg_integer(),
          optional(:icons) => [Arbor.MCP.Types.icon()],
          optional(:_meta) => map()
        }

  @typedoc "One message of a GetPromptResult. `role` may be an atom or a string."
  @type prompt_message ::
          %{
            required(:role) => Arbor.MCP.Types.role() | String.t(),
            required(:content) => Arbor.MCP.Types.content() | resource_link() | string_keyed()
          }
          | string_keyed()

  @typedoc "The `c:handle_get_prompt/3` success value: a whole GetPromptResult."
  @type get_prompt_result ::
          %{
            required(:messages) => [prompt_message()],
            optional(:description) => String.t(),
            optional(:_meta) => map()
          }
          | string_keyed()

  @typedoc "One item of a ReadResourceResult's `contents`."
  @type resource_contents :: Arbor.MCP.Types.resource_contents() | string_keyed()

  @typedoc """
  The `c:handle_read_resource/2` success value: one content item, a list of
  them, or a whole ReadResourceResult, which may also carry the cache hints
  `ttlMs` and `cacheScope`.
  """
  @type read_resource_result ::
          resource_contents()
          | [resource_contents()]
          | %{
              required(:contents) => [resource_contents()],
              optional(:ttlMs) => non_neg_integer(),
              optional(:cacheScope) => :public | :private | String.t(),
              optional(:_meta) => map()
            }

  @typedoc "The `c:handle_complete/3` and `c:handle_complete/4` success value: a CompleteResult."
  @type complete_result ::
          %{
            required(:completion) =>
              %{
                required(:values) => [String.t()],
                optional(:total) => non_neg_integer(),
                optional(:hasMore) => boolean()
              }
              | string_keyed(),
            optional(:_meta) => map()
          }
          | string_keyed()

  @doc """
  Handles the initialize request from a client.

  The params map contains:
  - `"protocolVersion"` - The client's requested protocol version
  - `"capabilities"` - The client's declared capabilities
  - `"clientInfo"` - Information about the client implementation

  ## Version Negotiation

  The server should check the client's protocol version and either:
  1. Accept it by returning the same version
  2. Propose an alternative supported version
  3. Return an error if no compatible version exists

  ## Example

      def handle_initialize(params, state) do
        client_version = params["protocolVersion"]

        # Accept supported versions or propose latest
        negotiated_version = case client_version do
          "2025-03-26" -> "2025-03-26"
          "2024-11-05" -> "2024-11-05"
          _ -> "2025-03-26"  # Propose latest for unknown versions
        end

        # Use version-aware capabilities
        capabilities = Arbor.MCP.Server.Capabilities.build_capabilities(__MODULE__, negotiated_version)

        {:ok, %{
          protocolVersion: negotiated_version,
          serverInfo: %{name: "my-server", version: "1.0.0"},
          capabilities: capabilities
        }, state}
      end
  """
  @callback handle_initialize(params :: map(), state()) ::
              {:ok, initialize_result(), state()} | {:error, any(), state()}

  @doc """
  Handles listing available tools.

  Supports pagination via optional cursor parameter.
  Should return tools and optional nextCursor for pagination.
  """
  @callback handle_list_tools(cursor :: String.t() | nil, state()) ::
              {:ok, tools :: [tool()], next_cursor :: String.t() | nil, state()}
              | {:error, any(), state()}

  @doc """
  Looks up one tool definition by name for the `Mcp-Param` header check.

  Before a modern (2026-07-28) `tools/call` over Streamable HTTP reaches
  `c:handle_call_tool/3`, the server checks the request's `Mcp-Param-*`
  headers against the `x-mcp-header` annotations of the tool's
  `inputSchema`. It rejects a mismatched, missing or malformed header with
  `-32020`, so it needs the definition even when the request has no such
  header. Without this callback the server finds the definition by calling
  `c:handle_list_tools/2` from the first page and following its cursors
  until the tool turns up, on every call. Define this callback when listing
  is costly or dynamic, as in a gateway that asks upstream servers, and the
  server asks it for the one definition instead.

  Return:

    * `{:ok, tool, state}` with the definition. Its `name` must be `name`.
    * `{:ok, nil, state}` when this callback doesn't know the tool. The
      server then walks `c:handle_list_tools/2`, as it does without this
      callback, so `nil` never skips the check.
    * `{:error, reason, state}` when the definition can't be had.

  > #### The server trusts the definition {: .warning}
  >
  > The definition must be the one `c:handle_list_tools/2` lists for that
  > name, with the same `inputSchema` and every `x-mcp-header` annotation in
  > it. The server checks the headers against it as given, and can't compare
  > it with the list without the walk this callback saves. A definition that
  > leaves out an annotation the list has lets a request through without
  > that header, or with a wrong one, which the walk would reject with
  > `-32020`. Only the handler can make that mistake, not a client.
  > Returning `nil` is always safe.

  An error, an invalid reply, or a definition with another name fails the
  request closed with "Tool schema unavailable", the error a failed
  `tools/list` page gives (`-32020` on a Runtime). A raise or a timeout is
  handled as in the walk too. The callback runs under the walk's deadline:
  the request's `:request_timeout_ms` on a Runtime, or one
  `:handler_call_timeout` for the lookup and any walk after it when
  `Arbor.MCP.MessageProcessor` calls a handler process. It runs in the
  `tools/call` request's context, so `Arbor.MCP.Server.Context.current/0`
  gives its `method`, `auth_info` and `request_headers`. Under the default
  `execution: :stateless` it must return the state unchanged.

  Tools added with `Arbor.MCP.Server.add_tool/3` are checked against their
  own definition, without this callback. `use Arbor.MCP.Server.DSL` defines
  it for the tools the module declares, from the definitions its
  `tools/list` pages through. It leaves it out when the module defines it
  itself, or overrides `c:handle_list_tools/2`, even through `super`: the
  declared definitions might not be the ones that list advertises, so the
  check walks it. It can't see a `c:handle_list_tools/2` defined by a later
  `@before_compile` hook, such as one from a library `use`d after the DSL; a
  module whose list is changed that way must define this callback itself.
  `use Arbor.MCP.Server.Handler` defines no default, so a handler without it
  keeps the walk.

      @impl true
      def handle_get_tool(name, state) do
        {:ok, MyApp.Gateway.tool_definition(name), state}
      end

  @doc api: :public
  """
  @callback handle_get_tool(name :: String.t(), state()) ::
              {:ok, tool() | string_keyed() | nil, state()} | {:error, any(), state()}

  @doc """
  Handles a tool call.

  The result can be returned in multiple formats:

  1. Simple format (array of content items):
      {:ok, [%{type: "text", text: "Success"}], state}

  2. Extended format (with isError flag):
      {:ok, %{content: [%{type: "text", text: "Error occurred"}], isError: true}, state}

  3. Structured output format (2025-06-18 feature):
      {:ok, %{
        content: [%{type: "text", text: "Weather data"}],
        structuredContent: %{
          "temperature" => 22.5,
          "conditions" => "Partly cloudy",
          "humidity" => 65
        }
      }, state}

  > #### Draft Feature {: .info}
  > Structured tool output is available in MCP specification 2025-06-18.

  Use the extended format with `isError: true` to indicate tool execution errors
  that should be reported to the client as part of the result (not protocol errors).

  When returning structured content, tools should provide both unstructured content
  (for backwards compatibility) and structured content that conforms to the tool's
  declared outputSchema.
  """
  @callback handle_call_tool(name :: String.t(), arguments :: map(), state()) ::
              {:ok,
               Arbor.MCP.Types.tool_result()
               | list(map())
               | Arbor.MCP.Server.MRTR.InputRequired.t(), state()}
              | {:error, any(), state()}
              | input_required_return()

  @doc """
  Handles listing available resources.

  Supports pagination via optional cursor parameter.
  Should return resources and optional nextCursor for pagination.
  """
  @callback handle_list_resources(cursor :: String.t() | nil, state()) ::
              {:ok, resources :: [resource()], next_cursor :: String.t() | nil, state()}
              | {:error, any(), state()}

  @doc """
  Handles a `resources/read` request.

  The success value is one content item (`%{uri, text}` or `%{uri, blob}`),
  a list of those items, or the whole read result `%{contents: [...]}` when
  the handler also sets fields such as cache hints. Keys may be atoms or
  strings. The server wraps an item or a list as `%{"contents" => [...]}`;
  a map with `text` or `blob` is always an item. Any other map whose
  `contents` is a list is sent as the whole result, with any other keys it
  has. The modern era adds `resultType`, and `ttlMs` and
  `cacheScope` when the result leaves them off.
  """
  @callback handle_read_resource(uri :: String.t(), state()) ::
              {:ok, read_resource_result() | Arbor.MCP.Server.MRTR.InputRequired.t(), state()}
              | {:error, any(), state()}
              | input_required_return()

  @doc """
  Handles listing available prompts.

  Supports pagination via optional cursor parameter.
  Should return prompts and optional nextCursor for pagination.
  """
  @callback handle_list_prompts(cursor :: String.t() | nil, state()) ::
              {:ok, prompts :: [prompt()], next_cursor :: String.t() | nil, state()}
              | {:error, any(), state()}

  @doc """
  Handles a `prompts/get` request.

  The success value is the whole GetPromptResult, `%{messages: [message]}`
  with an optional `description`. Each message is `%{role, content}`, and
  its content may be any content block, including a `resource_link`. Keys
  may be atoms or strings. The server sends that map as the JSON-RPC
  result. The modern era adds `resultType` after the callback returns.
  """
  @callback handle_get_prompt(name :: String.t(), arguments :: map(), state()) ::
              {:ok, get_prompt_result() | Arbor.MCP.Server.MRTR.InputRequired.t(), state()}
              | {:error, any(), state()}
              | input_required_return()

  @doc """
  Handles a `completion/complete` request: suggestions for a prompt argument
  or a resource template variable.

  ## Parameters
    - ref: what is being completed, `%{"type" => "ref/prompt", "name" => name}`
      or `%{"type" => "ref/resource", "uri" => uri_template}`
    - argument: `%{"name" => argument_name, "value" => partial_value}`

  ## Return Value
    `{:ok, %{completion: %{values: [String.t()], total: n, hasMore: boolean}}, state}`,
    with at most 100 values. Keys may be atoms or strings. Define
    `handle_complete/4` to also receive the values of the other arguments.

  ## Example

      def handle_complete(%{"type" => "ref/prompt", "name" => "code_review"},
                          %{"name" => "language", "value" => prefix}, state) do
        values = Enum.filter(["elixir", "erlang", "go"], &String.starts_with?(&1, prefix))
        {:ok, %{completion: %{values: values, total: length(values), hasMore: false}}, state}
      end

  Declare the `completions` capability to advertise support. DSL modules
  whose arguments declare `complete:` advertise it for you.
  """
  @callback handle_complete(ref :: map(), argument :: map(), state()) ::
              {:ok, complete_result(), state()} | {:error, any(), state()}

  @doc """
  Like `handle_complete/3`, and also receives the request's `context`
  (`%{"arguments" => %{...}}`: the values of the other arguments so far,
  since protocol 2025-06-18). When a handler defines this callback the
  server calls it instead of `handle_complete/3`. DSL modules whose prompt
  arguments or template variables declare `complete:` define it for you,
  and fall back to `handle_complete/3` for anything else.

  @doc api: :public
  """
  @callback handle_complete(ref :: map(), argument :: map(), context :: map(), state()) ::
              {:ok, complete_result(), state()} | {:error, any(), state()}

  @doc """
  Handles a sampling create message request.

  MCP Sampling is deprecated as of 2026-07-28 and available in
  ArborMCP 2.x for pinned legacy protocol revisions. New implementations should integrate directly with an LLM provider API.
  """
  @callback handle_create_message(params :: Arbor.MCP.Types.create_message_params(), state()) ::
              {:ok, Arbor.MCP.Types.create_message_result(), state()} | {:error, any(), state()}

  @doc """
  Handles listing available roots.

  MCP Roots is deprecated as of 2026-07-28 and available in
  ArborMCP 2.x for pinned legacy protocol revisions.
  Prefer tool parameters, resource URIs, or server configuration for new
  implementations.
  """
  @callback handle_list_roots(state()) ::
              {:ok, [Arbor.MCP.Types.root()], state()} | {:error, any(), state()}

  @doc """
  Handles resource subscription.
  """
  @callback handle_subscribe_resource(uri :: String.t(), state()) ::
              {:ok, map(), state()} | {:error, any(), state()}

  @doc """
  Handles resource unsubscription.

  > #### ArborMCP Extension {: .info}
  > This callback handles the resources/unsubscribe method which is an ArborMCP extension.
  > The MCP specification does not define this method.
  """
  @callback handle_unsubscribe_resource(uri :: String.t(), state()) ::
              {:ok, map(), state()} | {:error, any(), state()}

  @doc """
  Handles listing resource templates.

  Supports pagination via optional cursor parameter.
  Should return resource templates and optional nextCursor for pagination.
  """
  @callback handle_list_resource_templates(cursor :: String.t() | nil, state()) ::
              {:ok, resource_templates :: [Arbor.MCP.Types.resource_template()],
               next_cursor :: String.t() | nil, state()}
              | {:error, any(), state()}

  # init/1 and terminate/2 are inherited from GenServer (injected by `use GenServer`
  # in __using__). Not declared here to avoid "conflicting behaviours" warnings
  # in Elixir 1.19+.

  @doc """
  Handles setting the log level for the server.

  This callback is called when the client sends a logging/setLevel request,
  with one of the RFC 5424 levels from "debug" to "emergency".

  The level applies to that client's connection: the server then sends it only
  `notifications/message` at that level or above, as the other MCP SDKs do. The
  default implementation accepts any valid level and changes nothing else; in
  particular it never changes the host's Logger configuration. Over legacy
  Streamable HTTP, sessions don't yet apply the level to log messages.

  > #### Protocol-deprecated feature {: .warning}
  >
  > MCP protocol Logging is deprecated as of 2026-07-28 and retained
  > in ArborMCP 2.x for pinned legacy protocol revisions. `logging/setLevel` remains applicable to legacy
  > connections. Prefer stderr for stdio or OpenTelemetry for new
  > observability integrations.

  @doc api: :public
  """
  @callback handle_set_log_level(level :: String.t(), state()) ::
              {:ok, state()} | {:error, any(), state()}

  # Task callbacks (new in 2025-11-25)

  @doc """
  Handles a tasks/get request.

  Returns the current state of a task by ID.
  """
  @callback handle_task_get(task_id :: String.t(), state()) ::
              {:ok, map(), state()} | {:error, any(), state()}

  @doc """
  Handles a tasks/result request.

  Returns the result of a completed task.
  """
  @callback handle_task_result(task_id :: String.t(), state()) ::
              {:ok, map(), state()} | {:error, any(), state()}

  @doc """
  Handles a tasks/list request.

  Returns a list of known tasks.
  """
  @callback handle_task_list(cursor :: String.t() | nil, state()) ::
              {:ok, tasks :: [map()], next_cursor :: String.t() | nil, state()}
              | {:error, any(), state()}

  @doc """
  Handles a tasks/cancel request.

  Cancels a running task.
  """
  @callback handle_task_cancel(task_id :: String.t(), state()) ::
              {:ok, map(), state()} | {:error, any(), state()}

  @doc """
  Handles a modern tasks/update request.

  Accepts client responses to the task's currently outstanding input requests.
  A successful update is acknowledged with an empty modern result.
  """
  @callback handle_task_update(task_id :: String.t(), input_responses :: map(), state()) ::
              {:ok, map(), state()} | {:error, any(), state()}

  @doc """
  Handles a notifications/elicitation/complete notification.

  Called when the client notifies that a URL-mode elicitation has completed.
  """
  @callback handle_elicitation_complete(elicitation_id :: String.t(), state()) ::
              {:ok, state()} | {:error, any(), state()}

  @doc """
  Handles a `skills/list` request of the Skills extension
  (`io.modelcontextprotocol/skills`, MCP 2026-07-28).

  Returns one page of the skills the handler serves, as
  `Arbor.MCP.Skills.Skill` structs or entry maps. An entry is atomic: a
  skill's `resources` are never split across pages. The listing may be empty
  or partial, since `c:handle_get_skill/2` answers for every skill by URI.

  A handler needs this callback only for skills it serves itself, such as
  generated ones whose `resources` is `"dynamic"`. Skills added with
  `Arbor.MCP.Server.add_skill/3` are listed without it, after the handler's
  last page. Exporting `c:handle_get_skill/2` declares the extension, and
  this callback is ignored without it;
  `use Arbor.MCP.Server.Handler` defines no default for these callbacks.
  """
  @callback handle_list_skills(cursor :: String.t() | nil, state()) ::
              {:ok, skills :: [Arbor.MCP.Skills.Skill.t() | map()],
               next_cursor :: String.t() | nil, state()}
              | {:ok, skills :: [Arbor.MCP.Skills.Skill.t() | map()], state()}
              | {:error, any(), state()}

  @doc """
  Handles a `skills/get` request of the Skills extension: returns the entry
  for the skill whose `SKILL.md` has `uri`.

  The server answers for skills added with `Arbor.MCP.Server.add_skill/3`
  before calling this. For a URI the handler does not serve, return
  `{:error, Arbor.MCP.Error.protocol_error(-32602, "No skill is served at " <> uri), state}`.
  The handler serves the files of its skills from `c:handle_read_resource/2`.
  """
  @callback handle_get_skill(uri :: String.t(), state()) ::
              {:ok, Arbor.MCP.Skills.Skill.t() | map(), state()} | {:error, any(), state()}

  @doc """
  Handles a `resources/directory/read` request of the Skills extension:
  returns the direct children of the directory resource at `uri`.

  Files carry their resource metadata; a subdirectory is a resource whose
  `mimeType` is `inode/directory`. A handler that exports
  `c:handle_get_skill/2` declares `directoryRead` by exporting this callback
  too, and must then list every directory of the skills it serves. The server
  lists the directories of skills added with `Arbor.MCP.Server.add_skill/3`
  before calling it. For a URI that is not a directory, return a `-32602`
  protocol error.
  """
  @callback handle_read_resource_directory(
              uri :: String.t(),
              cursor :: String.t() | nil,
              state()
            ) ::
              {:ok, resources :: [map()], next_cursor :: String.t() | nil, state()}
              | {:ok, resources :: [map()], state()}
              | {:error, any(), state()}

  # `init/1` and `terminate/2` are intentionally NOT declared as callbacks here.
  # Handlers run inside a GenServer, so those names belong to `GenServer`;
  # declaring them on this behaviour too makes every module that implements both
  # behaviours emit a "conflicting behaviours" warning. Modules that declare only
  # `@behaviour Arbor.MCP.Server.Handler` should annotate their GenServer callbacks
  # with `@impl GenServer` (or omit `@impl`), not `@impl true`.

  # Optional callbacks. __using__ provides defaults for all of them except
  # handle_get_tool/2, whose absence keeps the tools/list walk, and the three
  # Skills callbacks, whose presence declares the extension.
  @optional_callbacks [
    handle_get_tool: 2,
    handle_list_resources: 2,
    handle_read_resource: 2,
    handle_list_prompts: 2,
    handle_get_prompt: 3,
    handle_complete: 3,
    handle_complete: 4,
    handle_create_message: 2,
    handle_list_roots: 1,
    handle_subscribe_resource: 2,
    handle_unsubscribe_resource: 2,
    handle_list_resource_templates: 2,
    handle_set_log_level: 2,
    handle_task_get: 2,
    handle_task_result: 2,
    handle_task_list: 2,
    handle_task_cancel: 2,
    handle_task_update: 3,
    handle_elicitation_complete: 2,
    handle_list_skills: 2,
    handle_get_skill: 2,
    handle_read_resource_directory: 3
  ]

  defmacro __using__(opts) do
    opts = Macro.prewalk(opts, &Macro.expand(&1, __CALLER__))
    task_store_opts = task_store_options!(opts)

    quote do
      @behaviour Arbor.MCP.Server.Handler
      use GenServer
      alias Arbor.MCP.Internal.Logging
      alias Arbor.MCP.Server.HandlerBridge
      alias Arbor.MCP.Tasks.Server, as: TaskServer

      @ex_mcp_task_store_opts unquote(Macro.escape(task_store_opts))

      # Required callback defaults live in @before_compile with
      # defoverridable so the Tool DSL's @before_compile can override them.
      @before_compile Arbor.MCP.Server.Handler

      @impl GenServer
      def init(_args), do: {:ok, %{}}

      # Defaults for optional callbacks — user inline overrides work
      # via defoverridable. A default answers its method with -32601 (Method
      # not found), which every server transport passes through, so clients
      # can tell a method the handler doesn't serve from a failure.
      @impl Arbor.MCP.Server.Handler
      def handle_list_resources(_cursor, state),
        do: {:error, HandlerBridge.method_not_found("resources/list"), state}

      @impl Arbor.MCP.Server.Handler
      def handle_read_resource(_uri, state),
        do: {:error, HandlerBridge.method_not_found("resources/read"), state}

      @impl Arbor.MCP.Server.Handler
      def handle_list_prompts(_cursor, state),
        do: {:error, HandlerBridge.method_not_found("prompts/list"), state}

      @impl Arbor.MCP.Server.Handler
      def handle_get_prompt(_name, _arguments, state),
        do: {:error, HandlerBridge.method_not_found("prompts/get"), state}

      @impl Arbor.MCP.Server.Handler
      def handle_complete(_ref, _params, state),
        do: {:error, HandlerBridge.method_not_found("completion/complete"), state}

      @impl Arbor.MCP.Server.Handler
      def handle_create_message(_params, state),
        do: {:error, HandlerBridge.method_not_found("sampling/createMessage"), state}

      @impl Arbor.MCP.Server.Handler
      def handle_list_roots(state),
        do: {:error, HandlerBridge.method_not_found("roots/list"), state}

      @impl Arbor.MCP.Server.Handler
      def handle_subscribe_resource(_uri, state),
        do: {:error, HandlerBridge.method_not_found("resources/subscribe"), state}

      @impl Arbor.MCP.Server.Handler
      def handle_unsubscribe_resource(_uri, state),
        do: {:error, HandlerBridge.method_not_found("resources/unsubscribe"), state}

      @impl Arbor.MCP.Server.Handler
      def handle_list_resource_templates(_cursor, state),
        do: {:error, HandlerBridge.method_not_found("resources/templates/list"), state}

      @impl Arbor.MCP.Server.Handler
      def handle_set_log_level(level, state) do
        if Logging.valid_level?(level),
          do: {:ok, state},
          else: {:error, "Invalid log level: #{inspect(level)}", state}
      end

      @impl Arbor.MCP.Server.Handler
      def handle_task_get(task_id, state) do
        if @ex_mcp_task_store_opts do
          TaskServer.get(task_id, state, @ex_mcp_task_store_opts)
        else
          {:error, HandlerBridge.method_not_found("tasks/get"), state}
        end
      end

      @impl Arbor.MCP.Server.Handler
      def handle_task_result(_task_id, state),
        do: {:error, HandlerBridge.method_not_found("tasks/result"), state}

      @impl Arbor.MCP.Server.Handler
      def handle_task_list(_cursor, state),
        do: {:error, HandlerBridge.method_not_found("tasks/list"), state}

      @impl Arbor.MCP.Server.Handler
      def handle_task_cancel(task_id, state) do
        if @ex_mcp_task_store_opts do
          TaskServer.cancel(task_id, state, @ex_mcp_task_store_opts)
        else
          {:error, HandlerBridge.method_not_found("tasks/cancel"), state}
        end
      end

      @impl Arbor.MCP.Server.Handler
      def handle_task_update(task_id, input_responses, state) do
        if @ex_mcp_task_store_opts do
          TaskServer.update(task_id, input_responses, state, @ex_mcp_task_store_opts)
        else
          {:error, HandlerBridge.method_not_found("tasks/update"), state}
        end
      end

      @doc false
      def __task_store_options__, do: @ex_mcp_task_store_opts || []

      @doc false
      def __task_store_enabled__, do: not is_nil(@ex_mcp_task_store_opts)

      @impl Arbor.MCP.Server.Handler
      def handle_elicitation_complete(_elicitation_id, state) do
        {:ok, state}
      end

      @impl GenServer
      def terminate(_reason, _state), do: :ok

      defoverridable init: 1,
                     handle_list_resources: 2,
                     handle_read_resource: 2,
                     handle_list_prompts: 2,
                     handle_get_prompt: 3,
                     handle_complete: 3,
                     handle_create_message: 2,
                     handle_list_roots: 1,
                     handle_subscribe_resource: 2,
                     handle_unsubscribe_resource: 2,
                     handle_list_resource_templates: 2,
                     handle_set_log_level: 2,
                     handle_task_get: 2,
                     handle_task_result: 2,
                     handle_task_list: 2,
                     handle_task_cancel: 2,
                     handle_task_update: 3,
                     __task_store_options__: 0,
                     __task_store_enabled__: 0,
                     handle_elicitation_complete: 2,
                     terminate: 2

      # GenServer bridge (inline — must beat GenServer's @before_compile
      # catch-all). Each clause delegates to Arbor.MCP.Server.HandlerBridge, which
      # normalizes the handler's return value into a single reply shape.

      @impl GenServer
      def handle_call({:mcp_context, context, request}, from, state) do
        Arbor.MCP.Server.Context.with_context(context, fn -> handle_call(request, from, state) end)
      end

      def handle_call({:initialize, params}, _from, state),
        do: HandlerBridge.call(__MODULE__, :handle_initialize, [params], state)

      def handle_call({:list_tools, cursor}, _from, state),
        do: HandlerBridge.list(__MODULE__, :handle_list_tools, [cursor], state)

      # Sent only when the module exports handle_get_tool/2.
      def handle_call({:get_tool, name}, _from, state),
        do: HandlerBridge.call(__MODULE__, :handle_get_tool, [name], state)

      def handle_call({:call_tool, name, args}, _from, state),
        do: HandlerBridge.call(__MODULE__, :handle_call_tool, [name, args], state)

      def handle_call({:execute_tool, name, args}, _from, state),
        do: HandlerBridge.call(__MODULE__, :handle_call_tool, [name, args], state)

      def handle_call({:list_resources, cursor}, _from, state),
        do: HandlerBridge.list(__MODULE__, :handle_list_resources, [cursor], state)

      def handle_call({:list_resource_templates, cursor}, _from, state),
        do: HandlerBridge.list(__MODULE__, :handle_list_resource_templates, [cursor], state)

      def handle_call({:read_resource, uri}, _from, state),
        do: HandlerBridge.call(__MODULE__, :handle_read_resource, [uri], state)

      def handle_call({:subscribe_resource, uri}, _from, state),
        do: HandlerBridge.ack(__MODULE__, :handle_subscribe_resource, [uri], state)

      def handle_call({:unsubscribe_resource, uri}, _from, state),
        do: HandlerBridge.ack(__MODULE__, :handle_unsubscribe_resource, [uri], state)

      def handle_call({:list_prompts, cursor}, _from, state),
        do: HandlerBridge.list(__MODULE__, :handle_list_prompts, [cursor], state)

      def handle_call({:get_prompt, name, args}, _from, state),
        do: HandlerBridge.call(__MODULE__, :handle_get_prompt, [name, args], state)

      def handle_call({:complete, ref, argument}, _from, state),
        do: HandlerBridge.call(__MODULE__, :handle_complete, [ref, argument], state)

      def handle_call({:set_log_level, level}, _from, state),
        do: HandlerBridge.ack(__MODULE__, :handle_set_log_level, [level], state)

      def handle_call({:list_roots}, _from, state),
        do: HandlerBridge.call(__MODULE__, :handle_list_roots, [], state)

      def handle_call({:task_get, task_id}, _from, state),
        do: HandlerBridge.call(__MODULE__, :handle_task_get, [task_id], state)

      def handle_call({:task_result, task_id}, _from, state),
        do: HandlerBridge.call(__MODULE__, :handle_task_result, [task_id], state)

      def handle_call({:task_cancel, task_id}, _from, state),
        do: HandlerBridge.call(__MODULE__, :handle_task_cancel, [task_id], state)

      def handle_call({:task_update, task_id, input_responses}, _from, state),
        do:
          HandlerBridge.call(
            __MODULE__,
            :handle_task_update,
            [task_id, input_responses],
            state
          )

      def handle_call({:task_list, cursor}, _from, state),
        do: HandlerBridge.list(__MODULE__, :handle_task_list, [cursor], state)

      def handle_call({:request, method, _params}, _from, state),
        do: {:reply, {:error, "Unknown method: #{method}"}, state}

      def handle_call(_msg, _from, state),
        do: {:reply, {:error, "Unknown message"}, state}
    end
  end

  defp task_store_options!(opts) do
    case Keyword.get(opts, :tasks, false) do
      false ->
        nil

      :store ->
        store_opts = Keyword.get(opts, :task_store_opts, [])

        case Keyword.fetch(opts, :task_store) do
          {:ok, store} -> Keyword.put_new(store_opts, :store, store)
          :error -> store_opts
        end

      invalid ->
        raise ArgumentError,
              "expected :tasks to be false or :store, got: #{inspect(invalid)}"
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    defaults =
      [
        unless Module.defines?(env.module, {:handle_initialize, 2}, :def) do
          quote do
            @impl Arbor.MCP.Server.Handler
            def handle_initialize(params, state) do
              # Default negotiated version comes from the single source of
              # truth so every entry point agrees (audit M8).
              {:ok,
               Arbor.MCP.Protocol.Initialize.build_initialize_result(params, %{
                 serverInfo: %{name: "ex_mcp", version: "0.1.0"},
                 capabilities: %{}
               }), state}
            end
          end
        end,
        unless Module.defines?(env.module, {:handle_list_tools, 2}, :def) do
          quote do
            @impl Arbor.MCP.Server.Handler
            def handle_list_tools(_cursor, state) do
              {:ok, [], nil, state}
            end
          end
        end,
        unless Module.defines?(env.module, {:handle_call_tool, 3}, :def) do
          quote do
            @impl Arbor.MCP.Server.Handler
            def handle_call_tool(name, _arguments, state) do
              {:error, Arbor.MCP.Error.protocol_error(-32602, "Unknown tool: #{name}"), state}
            end
          end
        end
      ]
      |> Enum.reject(&is_nil/1)

    overridable =
      [
        unless(Module.defines?(env.module, {:handle_initialize, 2}, :def),
          do: {:handle_initialize, 2}
        ),
        unless(Module.defines?(env.module, {:handle_list_tools, 2}, :def),
          do: {:handle_list_tools, 2}
        ),
        unless(Module.defines?(env.module, {:handle_call_tool, 3}, :def),
          do: {:handle_call_tool, 3}
        )
      ]
      |> Enum.reject(&is_nil/1)

    quote do
      # =================================================================
      # Required callback defaults (injected via @before_compile)
      #
      # These use defoverridable so the Tool DSL's @before_compile
      # (which runs after this one) can override them. User inline
      # defs also override these since inline defs beat @before_compile.
      # =================================================================

      unquote_splicing(defaults)
      defoverridable unquote(overridable)
    end
  end

  @doc """
  Builds server capabilities based on which callbacks are implemented.

  This is a convenience function that can be used in your handle_initialize/2
  callback to automatically generate capabilities based on your handler's
  implemented functions.

  ## Example

      def handle_initialize(params, state) do
        capabilities = Arbor.MCP.Server.Handler.build_capabilities(__MODULE__)

        {:ok, %{
          protocolVersion: "2025-03-26",
          serverInfo: %{name: "my-server", version: "1.0.0"},
          capabilities: capabilities
        }, state}
      end
  """
  alias Arbor.MCP.Server.Capabilities

  @spec build_capabilities(module()) :: map()
  def build_capabilities(handler_module) do
    Capabilities.build_capabilities(handler_module)
  end
end
