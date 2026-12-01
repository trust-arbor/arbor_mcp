defmodule Arbor.MCP.Skills.ServerClientTest do
  @moduledoc """
  The Skills extension (`io.modelcontextprotocol/skills`) between
  `Arbor.MCP.Server` and `Arbor.MCP.Client`: skills added to a running server,
  skills a handler serves itself, and the client's verified reads.
  """

  use ExUnit.Case, async: true

  alias Arbor.MCP.{Client, Server, Skills}
  alias Arbor.MCP.Server.Dispatch
  alias Arbor.MCP.Skills.Skill

  @modern "2026-07-28"
  @extension "io.modelcontextprotocol/skills"

  @review """
  ---
  name: code-review
  description: Review code using the team's checklist.
  ---

  Read `references/checklist.md`.
  """

  @refunds "---\nname: refunds\ndescription: Process refunds.\nlicense: MIT\n---\nBody\n"

  defmodule Plain do
    @moduledoc false
    use Arbor.MCP.Server.Handler

    @impl true
    def handle_list_tools(_cursor, state), do: {:ok, [], nil, state}
  end

  defmodule Generated do
    @moduledoc false
    use Arbor.MCP.Server.Handler

    @daily "---\nname: daily\ndescription: Today's report.\n---\nGenerated\n"
    @uri "skill://reports/daily/SKILL.md"

    def uri, do: @uri
    def skill_md, do: @daily

    defp entry do
      %{
        "uri" => @uri,
        "frontmatter" => %{"name" => "daily", "description" => "Today's report."},
        "resources" => "dynamic"
      }
    end

    @impl true
    def handle_list_skills(nil, state), do: {:ok, [entry()], "page-2", state}
    def handle_list_skills("page-2", state), do: {:ok, [], state}

    @impl true
    def handle_get_skill(@uri, state), do: {:ok, entry(), state}

    def handle_get_skill(uri, state),
      do: {:error, Arbor.MCP.Error.protocol_error(-32602, "No skill is served at #{uri}"), state}

    @impl true
    def handle_read_resource(@uri, state),
      do: {:ok, %{uri: @uri, mimeType: "text/markdown", text: @daily}, state}

    def handle_read_resource(uri, state),
      do: {:error, Arbor.MCP.Error.protocol_error(-32602, "Resource not found: #{uri}"), state}

    @impl true
    def handle_read_resource_directory("skill://reports/daily", _cursor, state) do
      {:ok, [%{uri: @uri, name: "SKILL.md", mimeType: "text/markdown"}], state}
    end

    def handle_read_resource_directory(uri, _cursor, state) do
      {:error, Arbor.MCP.Error.protocol_error(-32602, "#{uri} is not a directory resource"),
       state}
    end
  end

  defp start(handler, mode \\ :modern_only) do
    {:ok, server} = Server.start_link(transport: :test, handler: handler)

    {:ok, client} =
      Client.start_link(
        transport: :test,
        server: server,
        protocol_mode: mode,
        health_check_interval: nil,
        reconnect: false
      )

    {server, client}
  end

  # The client reads capabilities when it connects, so skills are added
  # before it does.
  defp start_with(skills, opts \\ []) do
    {:ok, server} = Server.start_link(transport: :test, handler: Plain)
    for skill <- skills, do: :ok = Server.add_skill(server, skill, opts)

    {:ok, client} =
      Client.start_link(
        transport: :test,
        server: server,
        protocol_mode: Keyword.get(opts, :mode, :modern_only),
        health_check_interval: nil,
        reconnect: false
      )

    {server, client}
  end

  defp review do
    {:ok, skill} =
      Skills.new(%{
        "SKILL.md" => @review,
        "references/checklist.md" => "- tests\n",
        "assets/logo.bin" => <<0, 255, 1, 254>>
      })

    skill
  end

  defp refunds do
    {:ok, skill} = Skills.new(%{"SKILL.md" => @refunds}, prefix: "acme/billing")
    skill
  end

  describe "a server with added skills" do
    test "declares the extension with directoryRead and the resources capability" do
      {_server, client} = start_with([review()])

      assert {:ok, capabilities} = Client.server_capabilities(client)
      assert %{"directoryRead" => true} = capabilities["extensions"][@extension]
      assert is_map(capabilities["resources"])
    end

    test "does not declare it before any skill is added" do
      {_server, client} = start(Plain)

      assert {:ok, capabilities} = Client.server_capabilities(client)
      refute get_in(capabilities, ["extensions", @extension])

      assert {:error, :skills_not_supported} = Client.list_skills(client)
      assert {:error, :skills_not_supported} = Client.get_skill(client, "skill://a/SKILL.md")
      assert {:error, :skills_not_supported} = Client.read_resource_directory(client, "skill://a")

      # A client that asks anyway is told the method does not exist.
      response = dispatch(server_request("skills/list", %{}), Plain)
      assert %{"error" => %{"code" => -32601}} = response
    end

    test "lists complete manifests with cache hints" do
      {_server, client} = start_with([review(), refunds()])

      assert {:ok, listing} = Client.list_skills(client)
      assert %{invalid: [], next_cursor: nil, ttl_ms: 0, cache_scope: "private"} = listing

      assert [%Skill{} = first, %Skill{} = second] = listing.skills
      assert first == %{review() | files: %{}}
      assert second.uri == "skill://acme/billing/refunds/SKILL.md"
      assert second.frontmatter["license"] == "MIT"
    end

    test "gets a skill by URI, listed or not" do
      {:ok, server} = Server.start_link(transport: :test, handler: Plain)
      :ok = Server.add_skill(server, review())
      :ok = Server.add_skill(server, refunds(), listed: false)

      {:ok, client} =
        Client.start_link(
          transport: :test,
          server: server,
          protocol_mode: :modern_only,
          health_check_interval: nil,
          reconnect: false
        )

      assert {:ok, %{skills: [%Skill{uri: "skill://code-review/SKILL.md"}]}} =
               Client.list_skills(client)

      assert {:ok, %Skill{uri: "skill://acme/billing/refunds/SKILL.md"} = skill} =
               Client.get_skill(client, "skill://acme/billing/refunds/SKILL.md")

      assert {:ok, @refunds} = Client.read_skill_file(client, skill, skill.uri)
    end

    test "answers -32602 for a skill it does not serve" do
      {_server, client} = start_with([review()])

      assert {:error, %{"code" => -32602, "message" => message}} =
               Client.get_skill(client, "skill://acme/billing/chargebacks/SKILL.md")

      assert message == "No skill is served at skill://acme/billing/chargebacks/SKILL.md"
    end

    test "serves text files as text and other bytes as a blob, both verified" do
      {_server, client} = start_with([review()])
      {:ok, skill} = Client.get_skill(client, "skill://code-review/SKILL.md")

      assert {:ok, @review} = Client.read_skill_file(client, skill, skill.uri)

      assert {:ok, "- tests\n"} =
               Client.read_skill_file(
                 client,
                 skill,
                 "skill://code-review/references/checklist.md"
               )

      assert {:ok, <<0, 255, 1, 254>>} =
               Client.read_skill_file(client, skill, "skill://code-review/assets/logo.bin")

      assert {:ok, %{"contents" => [%{"mimeType" => "text/markdown", "text" => @review}]}} =
               Client.read_resource(client, skill.uri, format: :map)

      assert {:ok, %{"contents" => [%{"mimeType" => "application/octet-stream", "blob" => blob}]}} =
               Client.read_resource(client, "skill://code-review/assets/logo.bin", format: :map)

      assert Base.decode64!(blob) == <<0, 255, 1, 254>>
    end

    test "a file outside the manifest is refused without a request" do
      {_server, client} = start_with([review()])
      {:ok, skill} = Client.get_skill(client, "skill://code-review/SKILL.md")

      assert {:error, {:not_in_manifest, "skill://code-review/new.md"}} =
               Client.read_skill_file(client, skill, "skill://code-review/new.md")

      assert {:error, %{"code" => -32602, "message" => "Resource not found: " <> _}} =
               Client.read_resource(client, "skill://code-review/new.md", format: :map)
    end

    test "a skill replaced on the server fails verification until refreshed" do
      {server, client} = start_with([review()])
      {:ok, held} = Client.get_skill(client, "skill://code-review/SKILL.md")

      {:ok, changed} =
        Skills.new(%{"SKILL.md" => @review, "references/checklist.md" => "- tests\n- docs\n"})

      :ok = Server.add_skill(server, changed)
      checklist = "skill://code-review/references/checklist.md"

      assert {:error, {:size_mismatch, ^checklist, 8, 15}} =
               Client.read_skill_file(client, held, checklist)

      # The file the new version dropped is gone from the server too.
      assert {:error, %{"code" => -32602}} =
               Client.read_resource(client, "skill://code-review/assets/logo.bin", format: :map)

      assert {:ok, fresh} = Client.get_skill(client, held.uri)
      assert fresh.resources != held.resources
      assert {:ok, "- tests\n- docs\n"} = Client.read_skill_file(client, fresh, checklist)
    end

    test "lists directories one level at a time" do
      {_server, client} = start_with([review(), refunds()])

      assert {:ok, %{resources: resources, next_cursor: nil, cache_scope: "private"}} =
               Client.read_resource_directory(client, "skill://code-review")

      assert resources == [
               %{
                 "uri" => "skill://code-review/SKILL.md",
                 "name" => "SKILL.md",
                 "mimeType" => "text/markdown"
               },
               %{
                 "uri" => "skill://code-review/assets",
                 "name" => "assets",
                 "mimeType" => "inode/directory"
               },
               %{
                 "uri" => "skill://code-review/references",
                 "name" => "references",
                 "mimeType" => "inode/directory"
               }
             ]

      assert {:ok, %{resources: [%{"name" => "checklist.md", "mimeType" => "text/markdown"}]}} =
               Client.read_resource_directory(client, "skill://code-review/references")
    end

    test "answers -32602 for a file, an unknown path and a path above a skill" do
      {_server, client} = start_with([review(), refunds()])

      for uri <- [
            "skill://code-review/SKILL.md",
            "skill://code-review/missing",
            "skill://acme/billing",
            "skill://acme",
            "skill://code-review/"
          ] do
        assert {:error, %{"code" => -32602, "message" => message}} =
                 Client.read_resource_directory(client, uri),
               uri

        assert message == "#{uri} is not a directory resource"
      end
    end

    test "a removed skill is no longer served" do
      {server, client} = start_with([review(), refunds()])

      assert :ok = Server.remove_skill(server, "skill://code-review/SKILL.md")
      assert {:error, :not_found} = Server.remove_skill(server, "skill://code-review/SKILL.md")

      assert {:ok, %{skills: [%Skill{uri: "skill://acme/billing/refunds/SKILL.md"}]}} =
               Client.list_skills(client)

      assert {:error, %{"code" => -32602}} =
               Client.get_skill(client, "skill://code-review/SKILL.md")

      assert {:error, %{"code" => -32602}} =
               Client.read_resource(client, "skill://code-review/SKILL.md", format: :map)

      assert {:error, %{"code" => -32602}} =
               Client.read_resource_directory(client, "skill://code-review")
    end

    test "refuses a skill without files" do
      {:ok, server} = Server.start_link(transport: :test, handler: Plain)
      skill = review()

      assert {:error, {:invalid_definition, :skill}} =
               Server.add_skill(server, %{skill | files: %{}})

      assert {:error, {:invalid_definition, :skill}} =
               Server.add_skill(server, %{skill | resources: :dynamic})
    end

    test "pages through a long listing without splitting an entry" do
      skills =
        for n <- 1..205 do
          name = "skill-#{n}"
          {:ok, skill} = Skills.new(%{"SKILL.md" => "---\nname: #{name}\ndescription: d\n---\n"})
          skill
        end

      {_server, client} = start_with(skills)

      assert {:ok, %{skills: first, next_cursor: cursor}} = Client.list_skills(client)
      assert length(first) == 100 and is_binary(cursor)

      assert {:ok, %{skills: second, next_cursor: cursor}} =
               Client.list_skills(client, cursor: cursor)

      assert {:ok, %{skills: third, next_cursor: nil}} =
               Client.list_skills(client, cursor: cursor)

      assert Enum.map(first ++ second ++ third, &Skill.name/1) ==
               Enum.map(1..205, &"skill-#{&1}")

      assert {:error, %{"code" => -32602, "message" => "Invalid cursor"}} =
               Client.list_skills(client, cursor: "not-a-cursor")
    end
  end

  describe "legacy protocol revisions" do
    test "serve skill files as resources but not the extension's methods" do
      {_server, client} = start_with([review()], mode: :legacy_only)

      assert {:ok, capabilities} = Client.server_capabilities(client)
      assert is_map(capabilities["resources"])
      refute get_in(capabilities, ["extensions", @extension])

      assert {:ok, %{"contents" => [%{"text" => @review}]}} =
               Client.read_resource(client, "skill://code-review/SKILL.md", format: :map)

      assert {:error, :skills_not_supported} = Client.list_skills(client)

      for {method, params} <- [
            {"skills/list", %{}},
            {"skills/get", %{"uri" => "skill://code-review/SKILL.md"}},
            {"resources/directory/read", %{"uri" => "skill://code-review"}}
          ] do
        request = %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}
        assert %{"error" => %{"code" => -32601}} = dispatch(request, Plain), method
      end
    end
  end

  describe "a handler that serves its own skills" do
    test "declares the extension from its callbacks" do
      {_server, client} = start(Generated)

      assert {:ok, capabilities} = Client.server_capabilities(client)
      assert %{"directoryRead" => true} = capabilities["extensions"][@extension]
    end

    test "lists, gets and reads a dynamic skill" do
      {_server, client} = start(Generated)
      uri = Generated.uri()

      assert {:ok, %{skills: [%Skill{resources: :dynamic}], next_cursor: "page-2"}} =
               Client.list_skills(client)

      assert {:ok, %{skills: [], next_cursor: nil}} = Client.list_skills(client, cursor: "page-2")

      assert {:ok, %Skill{uri: ^uri} = skill} = Client.get_skill(client, uri)
      assert Skill.dynamic?(skill)
      assert {:ok, content} = Client.read_skill_file(client, skill, uri)
      assert content == Generated.skill_md()

      assert {:error,
              %{"code" => -32602, "message" => "No skill is served at skill://x/SKILL.md"}} =
               Client.get_skill(client, "skill://x/SKILL.md")

      assert {:ok, %{resources: [%{"name" => "SKILL.md"}]}} =
               Client.read_resource_directory(client, "skill://reports/daily")

      assert {:error, %{"code" => -32602}} =
               Client.read_resource_directory(client, "skill://reports")
    end

    test "added skills are listed after the handler's last page and served first" do
      {:ok, server} = Server.start_link(transport: :test, handler: Generated)
      :ok = Server.add_skill(server, review())

      {:ok, client} =
        Client.start_link(
          transport: :test,
          server: server,
          protocol_mode: :modern_only,
          health_check_interval: nil,
          reconnect: false
        )

      assert {:ok, %{skills: [%Skill{resources: :dynamic}], next_cursor: "page-2"}} =
               Client.list_skills(client)

      assert {:ok, %{skills: [%Skill{uri: "skill://code-review/SKILL.md"}], next_cursor: nil}} =
               Client.list_skills(client, cursor: "page-2")

      assert {:ok, %Skill{}} = Client.get_skill(client, "skill://code-review/SKILL.md")
      assert {:ok, %Skill{}} = Client.get_skill(client, Generated.uri())

      assert {:ok, %{resources: [_, _, _]}} =
               Client.read_resource_directory(client, "skill://code-review")
    end
  end

  describe "over Streamable HTTP" do
    alias Arbor.MCP.HttpPlug
    alias Arbor.MCP.Test.RuntimeHTTPFixture

    test "a modern client lists, gets, reads and browses skills" do
      runtime = RuntimeHTTPFixture.start(Plain)
      :ok = Server.add_skill(runtime, review())
      opts = [runtime: runtime, path: "/mcp", protocol_mode: :modern_only]

      listener =
        start_supervised!(
          {Bandit, plug: {HttpPlug, opts}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)

      {:ok, client} =
        Client.start_link(
          transport: :http,
          url: "http://127.0.0.1:#{port}/mcp",
          protocol_mode: :modern_only,
          use_sse: false,
          security: %{origin: nil},
          health_check_interval: nil,
          reconnect: false
        )

      assert {:ok, %{skills: [%Skill{} = skill], invalid: []}} = Client.list_skills(client)
      assert {:ok, ^skill} = Client.get_skill(client, skill.uri)

      for %{uri: uri} <- skill.resources do
        assert {:ok, content} = Client.read_skill_file(client, skill, uri)
        assert Skills.digest(content) == Enum.find(skill.resources, &(&1.uri == uri)).digest
      end

      assert {:ok, %{resources: [_md, _assets, _references]}} =
               Client.read_resource_directory(client, skill.root)

      assert {:error, %{"code" => -32602}} =
               Client.get_skill(client, "skill://missing/SKILL.md")
    end
  end

  describe "a server that misbehaves" do
    defmodule Wrong do
      @moduledoc false
      use Arbor.MCP.Server.Handler

      @impl true
      def handle_list_skills(_cursor, state) do
        good = %{
          "uri" => "skill://good/SKILL.md",
          "frontmatter" => %{"name" => "good", "description" => "d"},
          "resources" => "dynamic"
        }

        {:ok, [good, Map.delete(good, "resources"), %{good | "uri" => "skill://bad/SKILL.md"}],
         state}
      end

      @impl true
      def handle_get_skill(_uri, state) do
        {:ok,
         %{
           "uri" => "skill://other/SKILL.md",
           "frontmatter" => %{"name" => "other", "description" => "d"},
           "resources" => "dynamic"
         }, state}
      end

      @impl true
      def handle_read_resource(uri, state) do
        text = "---\nname: good\ndescription: something else\n---\n"
        {:ok, %{uri: uri, mimeType: "text/markdown", text: text}, state}
      end
    end

    test "invalid entries are set aside, not loaded" do
      {_server, client} = start(Wrong)

      assert {:ok, %{skills: [%Skill{uri: "skill://good/SKILL.md"}], invalid: invalid}} =
               Client.list_skills(client)

      assert [
               %{reason: {:invalid_entry, _}, entry: %{"uri" => "skill://good/SKILL.md"}},
               %{reason: {:name_mismatch, "good", "bad"}}
             ] = invalid
    end

    test "an entry for another URI is refused" do
      {_server, client} = start(Wrong)

      assert {:error, {:invalid_entry, "the server answered for skill://other/SKILL.md"}} =
               Client.get_skill(client, "skill://good/SKILL.md")
    end

    test "a SKILL.md whose frontmatter differs from the entry is refused" do
      {_server, client} = start(Wrong)
      {:ok, %{skills: [skill]}} = Client.list_skills(client)

      assert {:error, {:frontmatter_mismatch, ["description"]}} =
               Client.read_skill_file(client, skill, skill.uri)
    end

    test "directoryRead is required before a directory read is sent" do
      {_server, client} = start(Wrong)

      assert {:error, :directory_read_not_supported} =
               Client.read_resource_directory(client, "skill://good")
    end
  end

  defp server_request(method, params) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @modern,
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => method,
      "params" => Map.put(params, "_meta", meta)
    }
  end

  defp dispatch(request, handler) do
    {:ok, state} = handler.init([])
    assert {:response, response, ^state} = Dispatch.dispatch(request, handler, state, [])
    response |> Jason.encode!() |> Jason.decode!()
  end
end
