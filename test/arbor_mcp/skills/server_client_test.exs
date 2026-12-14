defmodule Arbor.MCP.Skills.ServerClientTest do
  @moduledoc """
  The Skills extension (`io.modelcontextprotocol/skills`) between
  `Arbor.MCP.Server` and `Arbor.MCP.Client`: skills added to a running server,
  skills a handler serves itself, and the client's verified reads.
  """

  use ExUnit.Case, async: true

  alias Arbor.MCP.{Client, Server, Skills}
  alias Arbor.MCP.Error.ProtocolError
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

  defp connect(server, mode \\ :modern_only) do
    {:ok, client} =
      Client.start_link(
        transport: :test,
        server: server,
        protocol_mode: mode,
        health_check_interval: nil,
        reconnect: false
      )

    client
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

      assert {:ok, %{skill: %Skill{uri: "skill://acme/billing/refunds/SKILL.md"} = skill}} =
               Client.get_skill(client, "skill://acme/billing/refunds/SKILL.md")

      assert {:ok, @refunds} = Client.read_skill_file(client, skill, skill.uri)
    end

    test "answers -32602 for a skill it does not serve" do
      {_server, client} = start_with([review()])

      assert {:error, %ProtocolError{code: -32602, message: message}} =
               Client.get_skill(client, "skill://acme/billing/chargebacks/SKILL.md")

      assert message == "No skill is served at skill://acme/billing/chargebacks/SKILL.md"
    end

    test "serves text files as text and other bytes as a blob, both verified" do
      {_server, client} = start_with([review()])

      {:ok, %{skill: skill, ttl_ms: 0, cache_scope: "private"}} =
        Client.get_skill(client, "skill://code-review/SKILL.md")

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
      {:ok, %{skill: skill}} = Client.get_skill(client, "skill://code-review/SKILL.md")

      assert {:error, {:not_in_manifest, "skill://code-review/new.md"}} =
               Client.read_skill_file(client, skill, "skill://code-review/new.md")

      assert {:error, %{"code" => -32602, "message" => "Resource not found: " <> _}} =
               Client.read_resource(client, "skill://code-review/new.md", format: :map)
    end

    test "a skill replaced on the server fails verification until refreshed" do
      {server, client} = start_with([review()])
      {:ok, %{skill: held}} = Client.get_skill(client, "skill://code-review/SKILL.md")

      {:ok, changed} =
        Skills.new(%{"SKILL.md" => @review, "references/checklist.md" => "- tests\n- docs\n"})

      :ok = Server.add_skill(server, changed)
      checklist = "skill://code-review/references/checklist.md"

      assert {:error, {:size_mismatch, ^checklist, 8, 15}} =
               Client.read_skill_file(client, held, checklist)

      # The file the new version dropped is gone from the server too.
      assert {:error, %{"code" => -32602}} =
               Client.read_resource(client, "skill://code-review/assets/logo.bin", format: :map)

      assert {:ok, %{skill: fresh}} = Client.get_skill(client, held.uri)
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
        assert {:error, %ProtocolError{code: -32602, message: message}} =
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

      assert {:error, %ProtocolError{code: -32602}} =
               Client.get_skill(client, "skill://code-review/SKILL.md")

      assert {:error, %{"code" => -32602}} =
               Client.read_resource(client, "skill://code-review/SKILL.md", format: :map)

      assert {:error, %ProtocolError{code: -32602}} =
               Client.read_resource_directory(client, "skill://code-review")
    end

    test "can list a skill's SKILL.md as a resource, described by its frontmatter" do
      {:ok, server} = Server.start_link(transport: :test, handler: Plain)
      :ok = Server.add_skill(server, review(), list_resource: true)
      :ok = Server.add_skill(server, refunds())
      client = connect(server)
      uri = "skill://code-review/SKILL.md"

      assert {:ok, %{"resources" => [resource]}} = Client.list_resources(client, format: :map)

      assert resource == %{
               "uri" => uri,
               "name" => "code-review",
               "description" => "Review code using the team's checklist.",
               "mimeType" => "text/markdown"
             }

      # The read still comes from the skill's own bytes.
      {:ok, %{skill: skill}} = Client.get_skill(client, uri)
      assert {:ok, @review} = Client.read_skill_file(client, skill, uri)

      # Adding it again without the option, or removing it, unlists it.
      :ok = Server.add_skill(server, review())
      assert {:ok, %{"resources" => []}} = Client.list_resources(client, format: :map)

      :ok = Server.add_skill(server, review(), list_resource: true)
      assert {:ok, %{"resources" => [_listed]}} = Client.list_resources(client, format: :map)
      :ok = Server.remove_skill(server, uri)
      assert {:ok, %{"resources" => []}} = Client.list_resources(client, format: :map)
    end

    test "a skill's file and a resource added by hand cannot share a URI" do
      {:ok, server} = Server.start_link(transport: :test, handler: Plain)
      uri = "skill://code-review/SKILL.md"
      mine = fn _uri -> "mine" end

      # The resource first: the skill is refused, with or without listing.
      :ok = Server.add_resource(server, %{uri: uri, name: "mine"}, mine)
      assert {:error, {:uri_conflict, ^uri}} = Server.add_skill(server, review())

      assert {:error, {:uri_conflict, ^uri}} =
               Server.add_skill(server, review(), list_resource: true)

      client = connect(server)

      assert {:ok, %{"resources" => [%{"name" => "mine"}]}} =
               Client.list_resources(client, format: :map)

      assert {:ok, %{"contents" => [%{"text" => "mine"}]}} =
               Client.read_resource(client, uri, format: :map)

      # The skill first: the resource is refused, for any of its files.
      :ok = Server.remove_resource(server, uri)
      :ok = Server.add_skill(server, review(), list_resource: true)
      checklist = "skill://code-review/references/checklist.md"

      for taken <- [uri, checklist] do
        assert {:error, {:uri_conflict, ^taken}} =
                 Server.add_resource(server, %{uri: taken, name: "mine"}, mine)
      end

      assert {:ok, %{"resources" => [%{"name" => "code-review"}]}} =
               Client.list_resources(client, format: :map)
    end

    test "a skill listed again keeps its place, and is the skill's to unlist" do
      {:ok, server} = Server.start_link(transport: :test, handler: Plain)
      :ok = Server.add_skill(server, review(), list_resource: true)
      :ok = Server.add_resource(server, %{uri: "mem://notes", name: "notes"}, fn _uri -> "n" end)
      client = connect(server)

      names = fn ->
        {:ok, %{"resources" => resources}} = Client.list_resources(client, format: :map)
        Enum.map(resources, & &1["name"])
      end

      assert names.() == ["code-review", "notes"]

      :ok = Server.add_skill(server, review(), list_resource: true)
      assert names.() == ["code-review", "notes"]

      # remove_resource/2 removes what add_resource/3 added, not a listing.
      assert {:error, :not_found} = Server.remove_resource(server, "skill://code-review/SKILL.md")
      assert names.() == ["code-review", "notes"]

      # An option passed through unset is the default.
      :ok = Server.add_skill(server, review(), list_resource: nil, listed: nil)
      assert names.() == ["notes"]

      assert {:ok, %{skills: [%Skill{uri: "skill://code-review/SKILL.md"}]}} =
               Client.list_skills(client)
    end

    test "clients are told when a skill's listing as a resource changes" do
      {:ok, server} = Server.start_link(transport: :test, handler: Plain)
      :ok = Server.add_skill(server, refunds())
      # A client of an earlier revision: it has no Skills methods, and finds
      # a skill only through the resource list.
      client = connect(server, :legacy_only)

      {:ok, _subscription} =
        Client.subscribe_notifications(client, %{"resourcesListChanged" => true})

      changed = "notifications/resources/list_changed"

      listed = fn ->
        {:ok, %{"resources" => resources}} = Client.list_resources(client, format: :map)
        Enum.map(resources, & &1["name"])
      end

      :ok = Server.add_skill(server, review(), list_resource: true)
      assert_receive {:ex_mcp_notification, _, ^changed, _}, 1_000
      assert listed.() == ["code-review"]

      # The same skill again changes nothing a client lists.
      :ok = Server.add_skill(server, review(), list_resource: true)
      refute_receive {:ex_mcp_notification, _, ^changed, _}

      # Nor does a skill that was never listed.
      :ok = Server.add_skill(server, refunds())
      refute_receive {:ex_mcp_notification, _, ^changed, _}

      # A call without the option unlists it, and says so.
      :ok = Server.add_skill(server, review())
      assert_receive {:ex_mcp_notification, _, ^changed, _}, 1_000
      assert listed.() == []

      :ok = Server.add_skill(server, review(), list_resource: true)
      assert_receive {:ex_mcp_notification, _, ^changed, _}, 1_000

      :ok = Server.remove_skill(server, "skill://code-review/SKILL.md")
      assert_receive {:ex_mcp_notification, _, ^changed, _}, 1_000
      assert listed.() == []

      :ok = Server.remove_skill(server, "skill://acme/billing/refunds/SKILL.md")
      refute_receive {:ex_mcp_notification, _, ^changed, _}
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

      assert {:error, %ProtocolError{code: -32602, message: "Invalid cursor"}} =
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
        # Generated serves all three methods to a modern client.
        assert %{"error" => %{"code" => -32601}} = dispatch(request, Generated), method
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

      assert {:ok, %{skill: %Skill{uri: ^uri} = skill}} = Client.get_skill(client, uri)
      assert Skill.dynamic?(skill)
      assert {:ok, content} = Client.read_skill_file(client, skill, uri)
      assert content == Generated.skill_md()

      assert {:error,
              %ProtocolError{code: -32602, message: "No skill is served at skill://x/SKILL.md"}} =
               Client.get_skill(client, "skill://x/SKILL.md")

      assert {:ok, %{resources: [%{"name" => "SKILL.md"}]}} =
               Client.read_resource_directory(client, "skill://reports/daily")

      assert {:error, %ProtocolError{code: -32602}} =
               Client.read_resource_directory(client, "skill://reports")
    end

    test "added skills follow the handler's last page on pages of their own" do
      {:ok, server} = Server.start_link(transport: :test, handler: Generated)
      :ok = Server.add_skill(server, review())
      client = connect(server)

      assert {:ok, %{skills: [%Skill{resources: :dynamic}], next_cursor: "page-2"}} =
               Client.list_skills(client)

      assert {:ok, %{skills: [], next_cursor: cursor}} =
               Client.list_skills(client, cursor: "page-2")

      assert is_binary(cursor)

      assert {:ok, %{skills: [%Skill{uri: "skill://code-review/SKILL.md"}], next_cursor: nil}} =
               Client.list_skills(client, cursor: cursor)

      assert {:ok, %{skill: %Skill{}}} = Client.get_skill(client, "skill://code-review/SKILL.md")
      assert {:ok, %{skill: %Skill{}}} = Client.get_skill(client, Generated.uri())

      assert {:ok, %{resources: [_, _, _]}} =
               Client.read_resource_directory(client, "skill://code-review")
    end

    test "an added skill replaces the handler's entry for the same URI, listed or not" do
      {:ok, server} = Server.start_link(transport: :test, handler: Generated)

      {:ok, override} =
        Skills.new(%{"SKILL.md" => Generated.skill_md()}, prefix: "reports")

      assert override.uri == Generated.uri()
      :ok = Server.add_skill(server, override, listed: false)
      client = connect(server)

      assert {:ok, %{skills: [], next_cursor: "page-2"}} = Client.list_skills(client)

      # Nothing listed follows the handler's last page, so no cursor does.
      assert {:ok, %{skills: [], next_cursor: nil}} = Client.list_skills(client, cursor: "page-2")

      # skills/get answers from the added skill, which has a manifest.
      assert {:ok, %{skill: %Skill{resources: [_skill_md]}}} =
               Client.get_skill(client, Generated.uri())

      # A cursor of this server's own never reaches the handler: with no
      # listed skill left behind it, it ends the listing.
      cursor = Base.url_encode64("arbor-skills:start", padding: false)
      assert {:ok, %{skills: [], next_cursor: nil}} = Client.list_skills(client, cursor: cursor)
    end

    test "a cursor issued before the added skills were removed ends the listing" do
      {:ok, server} = Server.start_link(transport: :test, handler: Generated)
      :ok = Server.add_skill(server, review())
      client = connect(server)

      assert {:ok, %{next_cursor: cursor}} = Client.list_skills(client, cursor: "page-2")
      assert is_binary(cursor)

      :ok = Server.remove_skill(server, "skill://code-review/SKILL.md")
      assert {:ok, %{skills: [], next_cursor: nil}} = Client.list_skills(client, cursor: cursor)
    end

    test "what the server answers decides directoryRead, not the handler's capabilities" do
      defmodule Overclaims do
        @moduledoc false
        use Arbor.MCP.Server.Handler

        def __server_capabilities__ do
          %{"extensions" => %{"io.modelcontextprotocol/skills" => %{"directoryRead" => true}}}
        end

        @impl true
        def handle_get_skill(uri, state),
          do:
            {:error, Arbor.MCP.Error.protocol_error(-32602, "No skill is served at #{uri}"),
             state}
      end

      {_server, client} = start(Overclaims)
      assert {:ok, capabilities} = Client.server_capabilities(client)
      assert capabilities["extensions"][@extension] == %{}
    end

    test "a handler that only lists skills does not serve the extension" do
      defmodule ListOnly do
        @moduledoc false
        use Arbor.MCP.Server.Handler

        @impl true
        def handle_list_skills(_cursor, state), do: {:ok, [], state}
      end

      {_server, client} = start(ListOnly)
      assert {:error, :skills_not_supported} = Client.list_skills(client)

      assert %{"error" => %{"code" => -32601}} =
               dispatch(server_request("skills/list", %{}), ListOnly)
    end

    test "directoryRead is declared only when the handler lists its own directories" do
      defmodule NoDirectories do
        @moduledoc false
        use Arbor.MCP.Server.Handler

        @impl true
        def handle_get_skill(uri, state),
          do:
            {:error, Arbor.MCP.Error.protocol_error(-32602, "No skill is served at #{uri}"),
             state}
      end

      {:ok, server} = Server.start_link(transport: :test, handler: NoDirectories)
      :ok = Server.add_skill(server, review())
      client = connect(server)

      # The registry could list its own directories, but not the handler's,
      # and directoryRead promises every skill directory the server serves.
      assert {:ok, capabilities} = Client.server_capabilities(client)
      assert capabilities["extensions"][@extension] == %{}

      assert {:error, :directory_read_not_supported} =
               Client.read_resource_directory(client, "skill://code-review")

      # A method the server did not declare does not exist, whoever asks.
      for uri <- ["skill://code-review", "skill://reports/daily"] do
        response = raw_request(server, "resources/directory/read", %{"uri" => uri})
        assert %{"error" => %{"code" => -32601}} = response, uri
      end
    end
  end

  describe "skills that share files" do
    @outer "---\nname: refunds\ndescription: Process refunds.\n---\n"
    @inner "---\nname: disputes\ndescription: Handle disputes.\n---\n"

    defp nested(inner \\ @inner) do
      {:ok, outer} =
        Skills.new(%{"SKILL.md" => @outer, "disputes/SKILL.md" => inner}, prefix: "acme")

      {:ok, inner} = Skills.new(%{"SKILL.md" => inner}, prefix: "acme/refunds")
      {outer, inner}
    end

    test "a file has one content, whichever skill it is read through" do
      {outer, inner} = nested()
      {:ok, server} = Server.start_link(transport: :test, handler: Plain)
      :ok = Server.add_skills(server, [outer, inner])
      client = connect(server)

      for uri <- [outer.uri, inner.uri] do
        {:ok, %{skill: skill}} = Client.get_skill(client, uri)

        for %{uri: file} <- skill.resources do
          assert {:ok, _content} = Client.read_skill_file(client, skill, file), file
        end
      end
    end

    test "changing a shared file through one skill alone is refused" do
      {outer, inner} = nested()
      {:ok, server} = Server.start_link(transport: :test, handler: Plain)
      :ok = Server.add_skills(server, [outer, inner])

      {changed_outer, changed_inner} = nested(@inner <> "More.\n")
      shared = inner.uri

      assert {:error, {:uri_conflict, ^shared}} = Server.add_skill(server, changed_inner)
      assert {:error, {:uri_conflict, ^shared}} = Server.add_skill(server, changed_outer)

      # Nothing was replaced, so both manifests still verify.
      client = connect(server)
      {:ok, %{skill: skill}} = Client.get_skill(client, outer.uri)
      assert {:ok, @inner} = Client.read_skill_file(client, skill, shared)

      # Together they replace cleanly.
      assert :ok = Server.add_skills(server, [changed_outer, changed_inner])
      {:ok, %{skill: skill}} = Client.get_skill(client, inner.uri)
      assert {:ok, @inner <> "More.\n"} = Client.read_skill_file(client, skill, shared)
    end

    test "a skill appears once in an update" do
      {:ok, wide} = Skills.new(%{"SKILL.md" => @outer, "extra.md" => "x"}, prefix: "acme")
      {:ok, narrow} = Skills.new(%{"SKILL.md" => @outer}, prefix: "acme")
      {:ok, server} = Server.start_link(transport: :test, handler: Plain)

      assert {:error, {:duplicate_skill, "skill://acme/refunds/SKILL.md"}} =
               Server.add_skills(server, [wide, narrow])
    end

    test "a file may not sit where another skill has a directory" do
      {:ok, outer} = Skills.new(%{"SKILL.md" => @outer, "disputes" => "a file"}, prefix: "acme")
      {:ok, inner} = Skills.new(%{"SKILL.md" => @inner}, prefix: "acme/refunds")
      {:ok, server} = Server.start_link(transport: :test, handler: Plain)

      assert {:error, {:uri_conflict, _uri}} = Server.add_skills(server, [outer, inner])

      :ok = Server.add_skill(server, outer)
      assert {:error, {:uri_conflict, _uri}} = Server.add_skill(server, inner)

      :ok = Server.remove_skill(server, outer.uri)
      :ok = Server.add_skill(server, inner)
      assert {:error, {:uri_conflict, _uri}} = Server.add_skill(server, outer)
    end

    test "a file one skill drops stays while another skill still publishes it" do
      {outer, inner} = nested()
      {:ok, server} = Server.start_link(transport: :test, handler: Plain)
      :ok = Server.add_skills(server, [outer, inner])
      client = connect(server)

      # The enclosing skill stops including the nested one's file.
      {:ok, slim} = Skills.new(%{"SKILL.md" => @outer}, prefix: "acme")
      :ok = Server.add_skill(server, slim)

      {:ok, %{skill: skill}} = Client.get_skill(client, inner.uri)
      assert {:ok, @inner} = Client.read_skill_file(client, skill, inner.uri)

      :ok = Server.remove_skill(server, inner.uri)

      assert {:error, %{"code" => -32602}} =
               Client.read_resource(client, inner.uri, format: :map)
    end

    test "a shared file has one media type" do
      files = %{"SKILL.md" => @outer, "disputes/SKILL.md" => @inner, "disputes/data.foo" => "x"}
      {:ok, outer} = Skills.new(files, prefix: "acme", mime_types: %{".foo" => "text/plain"})

      {:ok, inner} =
        Skills.new(%{"SKILL.md" => @inner, "data.foo" => "x"}, prefix: "acme/refunds")

      {:ok, server} = Server.start_link(transport: :test, handler: Plain)
      shared = "skill://acme/refunds/disputes/data.foo"

      assert {:error, {:uri_conflict, ^shared}} = Server.add_skills(server, [outer, inner])
      :ok = Server.add_skill(server, outer)
      assert {:error, {:uri_conflict, ^shared}} = Server.add_skill(server, inner)
    end

    test "skills added together must agree on a shared file" do
      {outer, _inner} = nested()
      {_other_outer, changed_inner} = nested(@inner <> "More.\n")
      {:ok, server} = Server.start_link(transport: :test, handler: Plain)

      assert {:error, {:uri_conflict, _uri}} = Server.add_skills(server, [outer, changed_inner])
      assert {:error, :skills_not_supported} = Client.list_skills(connect(server))
    end

    test "removing one owner keeps a shared file for the other" do
      {outer, inner} = nested()
      {:ok, server} = Server.start_link(transport: :test, handler: Plain)
      :ok = Server.add_skills(server, [outer, inner])
      client = connect(server)

      :ok = Server.remove_skill(server, inner.uri)
      {:ok, %{skill: skill}} = Client.get_skill(client, outer.uri)
      assert {:ok, @inner} = Client.read_skill_file(client, skill, inner.uri)

      :ok = Server.remove_skill(server, outer.uri)

      # With no skill left the server serves no resources at all.
      assert {:error, %{"code" => -32601}} =
               Client.read_resource(client, inner.uri, format: :map)
    end

    test "an unlisted skill below another does not show in its directories" do
      {:ok, outer} = Skills.new(%{"SKILL.md" => @outer, "email.md" => "hi"}, prefix: "acme")
      {:ok, hidden} = Skills.new(%{"SKILL.md" => @inner}, prefix: "acme/refunds")
      {:ok, server} = Server.start_link(transport: :test, handler: Plain)
      :ok = Server.add_skill(server, outer)
      :ok = Server.add_skill(server, hidden, listed: false)
      client = connect(server)

      assert {:ok, %{resources: resources}} =
               Client.read_resource_directory(client, "skill://acme/refunds")

      assert Enum.map(resources, & &1["name"]) == ["SKILL.md", "email.md"]

      # It is still served by URI, as an unlisted skill is.
      assert {:ok, %{resources: [%{"name" => "SKILL.md"}]}} =
               Client.read_resource_directory(client, "skill://acme/refunds/disputes")
    end

    test "a skill whose manifest does not describe its files is refused" do
      {:ok, server} = Server.start_link(transport: :test, handler: Plain)
      skill = review()
      [first | rest] = skill.resources
      forged = %{skill | resources: [%{first | digest: Skills.digest("other")} | rest]}

      assert {:error, {:invalid_definition, :skill}} = Server.add_skill(server, forged)
    end
  end

  describe "replacing skills while clients page and read" do
    test "a replaced skill keeps its place in the listing" do
      skills =
        for n <- 1..150 do
          {:ok, skill} =
            Skills.new(%{"SKILL.md" => "---\nname: skill-#{n}\ndescription: d\n---\n"})

          skill
        end

      {server, client} = start_with(skills)
      assert {:ok, %{skills: first, next_cursor: cursor}} = Client.list_skills(client)

      {:ok, changed} =
        Skills.new(%{"SKILL.md" => "---\nname: skill-1\ndescription: changed\n---\n"})

      :ok = Server.add_skill(server, changed)

      assert {:ok, %{skills: second, next_cursor: nil}} =
               Client.list_skills(client, cursor: cursor)

      names = Enum.map(first ++ second, &Skill.name/1)
      assert names == Enum.uniq(names)
      assert length(names) == 150
    end

    test "concurrent replacements leave every listed file readable" do
      {server, client} = start_with([review()])

      versions =
        for n <- 1..20 do
          {:ok, skill} =
            Skills.new(%{"SKILL.md" => @review, "references/v#{n}.md" => "version #{n}\n"})

          skill
        end

      versions
      |> Task.async_stream(&Server.add_skill(server, &1), max_concurrency: 20)
      |> Enum.each(fn {:ok, result} -> assert result == :ok end)

      {:ok, %{skill: skill}} = Client.get_skill(client, "skill://code-review/SKILL.md")
      assert [_skill_md, _version] = skill.resources

      for %{uri: uri} <- skill.resources do
        assert {:ok, _content} = Client.read_skill_file(client, skill, uri)
      end

      # Files of the versions that lost are gone.
      assert {:ok, %{resources: [_one]}} =
               Client.read_resource_directory(client, "skill://code-review/references")
    end

    test "a resource template that matches a skill file does not replace the skill's bytes" do
      {server, client} = start_with([review()])
      uri = "skill://code-review/SKILL.md"

      :ok =
        Server.add_resource_template(
          server,
          %{uriTemplate: "skill://{+path}", name: "any"},
          fn _uri, _variables -> "replaced" end
        )

      {:ok, %{skill: skill}} = Client.get_skill(client, uri)
      assert {:ok, @review} = Client.read_skill_file(client, skill, uri)

      # The template still serves what no skill does.
      assert {:ok, %{"contents" => [%{"text" => "replaced"}]}} =
               Client.read_resource(client, "skill://elsewhere/x.md", format: :map)
    end
  end

  describe "reading a skill's files" do
    test "needs the extension, like the other client functions" do
      {_server, client} = start(Plain)

      assert {:error, :skills_not_supported} =
               Client.read_skill_file(client, review(), "skill://code-review/SKILL.md")
    end

    test "accepts the client's progress options" do
      {_server, client} = start_with([review()])
      {:ok, %{skill: skill}} = Client.get_skill(client, "skill://code-review/SKILL.md")

      assert {:ok, @review} =
               Client.read_skill_file(client, skill, skill.uri, progress_to: self())

      assert {:ok, @review} =
               Client.read_skill_file(client, skill, skill.uri, reset_timeout_on_progress: true)

      # An option passed through unset stays unset.
      assert {:ok, @review} = Client.read_skill_file(client, skill, skill.uri, progress_to: nil)
    end
  end

  describe "a skill server that asks for input" do
    defmodule AsksForInput do
      @moduledoc false
      use Arbor.MCP.Server.Handler

      @uri "skill://good/SKILL.md"
      @ask %{
        "name" => %{
          "method" => "elicitation/create",
          "params" => %{
            "message" => "Who are you?",
            "requestedSchema" => %{
              "type" => "object",
              "properties" => %{"name" => %{"type" => "string"}}
            }
          }
        }
      }

      @impl true
      def handle_get_skill(@uri, state) do
        entry = %{
          "uri" => @uri,
          "frontmatter" => %{"name" => "good", "description" => "d"},
          "resources" => "dynamic"
        }

        {:ok, entry, state}
      end

      @impl true
      def handle_read_resource(_uri, state), do: {:input_required, @ask, state}
    end

    defmodule Elicits do
      @moduledoc false
      @behaviour Arbor.MCP.Client.Handler

      @impl true
      def init(opts), do: {:ok, %{owner: Keyword.fetch!(opts, :owner)}}

      @impl true
      def handle_ping(state), do: {:ok, %{}, state}

      @impl true
      def handle_list_roots(state), do: {:ok, [], state}

      @impl true
      def handle_create_message(_params, state), do: {:error, "not used", state}

      @impl true
      def handle_elicitation_create(message, _schema, state) do
        send(state.owner, {:elicited, message})
        {:ok, %{"action" => "accept", "content" => %{"name" => "Lin"}}, state}
      end
    end

    test "is refused, and the client's handlers are not run" do
      server =
        start_supervised!(
          {Arbor.MCP.Server.HandlerServer,
           handler: AsksForInput,
           transport: :test,
           protocol_mode: :modern_only,
           mrtr: true,
           request_state: [active_key_id: "k", keys: %{"k" => :binary.copy(<<7>>, 32)}]}
        )

      {:ok, client} =
        Client.start_link(
          transport: :test,
          server: server,
          protocol_mode: :modern_only,
          capabilities: %{"elicitation" => %{"form" => %{}}},
          handler: {Elicits, [owner: self()]},
          health_check_interval: nil,
          reconnect: false
        )

      uri = "skill://good/SKILL.md"
      {:ok, %{skill: skill}} = Client.get_skill(client, uri)

      # An ordinary read runs each round through the client's handler, until
      # the client gives up on a server that only ever asks again.
      assert {:error, _too_many_rounds} = Client.read_resource(client, uri, format: :map)
      assert_received {:elicited, "Who are you?"}
      flush_elicited()

      assert {:error, {:invalid_result, :input_required}} =
               Client.read_skill_file(client, skill, uri)

      refute_received {:elicited, _message}
    end
  end

  defp flush_elicited do
    receive do
      {:elicited, _message} -> flush_elicited()
    after
      0 -> :ok
    end
  end

  describe "directory cursors" do
    test "page a large directory and belong to the directory they were issued for" do
      files = for n <- 1..501, into: %{"SKILL.md" => @review}, do: {"d/#{n}.txt", "x"}
      {:ok, big} = Skills.new(files)
      {_server, client} = start_with([big])

      assert {:ok, %{resources: first, next_cursor: cursor}} =
               Client.read_resource_directory(client, "skill://code-review/d")

      assert length(first) == 500 and is_binary(cursor)

      assert {:ok, %{resources: [_last], next_cursor: nil}} =
               Client.read_resource_directory(client, "skill://code-review/d", cursor: cursor)

      forged = fn position ->
        Base.url_encode64("arbor-directory:" <> position, padding: false)
      end

      for {uri, bad} <- [
            {"skill://code-review", cursor},
            {"skill://code-review/d", "not-a-cursor"},
            {"skill://code-review/d", forged.("")},
            {"skill://code-review", forged.("skill://code-review/d/")},
            {"skill://code-review", forged.("skill://code-review//a")},
            {"skill://code-review", forged.("skill://code-review/..")}
          ] do
        assert {:error, %ProtocolError{code: -32602, message: "Invalid cursor"}} =
                 Client.read_resource_directory(client, uri, cursor: bad)
      end
    end
  end

  describe "the client's response cache" do
    defmodule CountingReads do
      @moduledoc false
      use Arbor.MCP.Server.Handler

      @uri "skill://good/SKILL.md"

      def reads, do: :counters.get(:persistent_term.get(__MODULE__), 1)

      @impl true
      def init(_args) do
        :persistent_term.put(__MODULE__, :counters.new(1, []))
        {:ok, %{}}
      end

      @impl true
      def handle_get_skill(@uri, state) do
        entry = %{
          "uri" => @uri,
          "frontmatter" => %{"name" => "good", "description" => "d"},
          "resources" => "dynamic"
        }

        {:ok, entry, state}
      end

      # Frontmatter that never matches the entry, with the default time to
      # live of zero.
      @impl true
      def handle_read_resource(uri, state) do
        :counters.add(:persistent_term.get(__MODULE__), 1, 1)
        text = "---\nname: good\ndescription: something else\n---\n"
        {:ok, %{uri: uri, mimeType: "text/markdown", text: text}, state}
      end
    end

    # Telemetry handlers run synchronously in the emitting process. Other
    # async tests can read resources while this handler is attached.
    defp cache_hits(client, fun) do
      hits = :counters.new(1, [])
      id = make_ref()

      :ok =
        :telemetry.attach(
          id,
          [:arbor_mcp, :client, :cache, :hit],
          fn _event, _measurements, metadata, _config ->
            if self() == client and metadata.method == "resources/read" do
              :counters.add(hits, 1, 1)
            end
          end,
          nil
        )

      try do
        result = fun.()
        {result, :counters.get(hits, 1)}
      after
        :telemetry.detach(id)
      end
    end

    test "serves a skill file read, and a copy that no longer verifies is fetched again" do
      {:ok, server} =
        Server.start_link(
          transport: :test,
          handler: Plain,
          cache_hints: %{"resources/read" => %{ttl_ms: 300_000, cache_scope: :public}}
        )

      :ok = Server.add_skill(server, review())
      client = connect(server)
      checklist = "skill://code-review/references/checklist.md"
      {:ok, %{skill: old}} = Client.get_skill(client, "skill://code-review/SKILL.md")

      assert {{:ok, "- tests\n"}, 0} =
               cache_hits(client, fn -> Client.read_skill_file(client, old, checklist) end)

      # The second read is answered from the cache.
      assert {{:ok, "- tests\n"}, 1} =
               cache_hits(client, fn -> Client.read_skill_file(client, old, checklist) end)

      {:ok, changed} =
        Skills.new(%{"SKILL.md" => @review, "references/checklist.md" => "- tests\n- docs\n"})

      :ok = Server.add_skill(server, changed)
      {:ok, %{skill: fresh}} = Client.get_skill(client, old.uri)

      # The cached copy fails the fresh manifest, so the file is fetched from
      # the server, and that copy replaces the stale one.
      assert {{:ok, "- tests\n- docs\n"}, 1} =
               cache_hits(client, fn -> Client.read_skill_file(client, fresh, checklist) end)

      assert {{:ok, "- tests\n- docs\n"}, 1} =
               cache_hits(client, fn -> Client.read_skill_file(client, fresh, checklist) end)

      # A caller that bypasses the cache gets the failure as it is.
      assert {:error, {:size_mismatch, ^checklist, 8, 15}} =
               Client.read_skill_file(client, old, checklist, cache_mode: :bypass)
    end

    test "a file that was not cacheable is not fetched twice when it fails" do
      {_server, client} = start(CountingReads)
      {:ok, %{skill: skill}} = Client.get_skill(client, "skill://good/SKILL.md")

      assert {:error, {:frontmatter_mismatch, ["description"]}} =
               Client.read_skill_file(client, skill, skill.uri)

      assert CountingReads.reads() == 1
    end

    test "only a copy that came from the cache is fetched again" do
      {:ok, server} =
        Server.start_link(
          transport: :test,
          handler: CountingReads,
          cache_hints: %{"resources/read" => %{ttl_ms: 300_000, cache_scope: :public}}
        )

      client = connect(server)
      {:ok, %{skill: skill}} = Client.get_skill(client, "skill://good/SKILL.md")
      mismatch = {:error, {:frontmatter_mismatch, ["description"]}}

      # A cacheable result straight from the server fails once: there is no
      # stale copy to suspect.
      assert Client.read_skill_file(client, skill, skill.uri) == mismatch
      assert CountingReads.reads() == 1

      # The same result from the cache is checked against the server, which
      # still sends the same thing.
      assert Client.read_skill_file(client, skill, skill.uri) == mismatch
      assert CountingReads.reads() == 2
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
      assert {:ok, %{skill: ^skill}} = Client.get_skill(client, skill.uri)

      for %{uri: uri} <- skill.resources do
        assert {:ok, content} = Client.read_skill_file(client, skill, uri)
        assert Skills.digest(content) == Enum.find(skill.resources, &(&1.uri == uri)).digest
      end

      assert {:ok, %{resources: [_md, _assets, _references]}} =
               Client.read_resource_directory(client, skill.root)

      assert {:error, %ProtocolError{code: -32602}} =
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

  # A request the client functions would not send, straight to a server.
  defp raw_request(server, method, params) do
    client = connect(server)

    case Arbor.MCP.Client.Internal.Request.make_request(
           client,
           method,
           params,
           [format: :map],
           5_000
         ) do
      {:ok, result} -> %{"result" => result}
      {:error, error} -> %{"error" => error}
    end
  end

  defp dispatch(request, handler) do
    {:ok, state} = handler.init([])
    assert {:response, response, ^state} = Dispatch.dispatch(request, handler, state, [])
    response |> Jason.encode!() |> Jason.decode!()
  end
end
