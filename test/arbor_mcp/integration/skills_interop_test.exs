defmodule Arbor.MCP.Integration.SkillsInteropTest do
  @moduledoc """
  The Skills extension (`io.modelcontextprotocol/skills`) against the official
  TypeScript SDK's implementation of it, in both directions.

  Both sides serve the same skill directory, `test/fixtures/skills`, so the
  manifests they publish must be identical: the same URIs, frontmatter, sizes
  and digests.
  """

  use ExUnit.Case, async: false

  alias Arbor.MCP.{Client, HttpPlug, Server, Skills}
  alias Arbor.MCP.Error.ProtocolError
  alias Arbor.MCP.Skills.Skill
  alias Arbor.MCP.Test.RuntimeHTTPFixture

  @moduletag :interop
  @moduletag :interop_skills
  @moduletag timeout: 90_000

  @interop_dir Path.expand("../../interop", __DIR__)
  @project_dir Path.expand("../../..", __DIR__)
  @skills_dir Path.expand("../../fixtures/skills", __DIR__)
  @ts_server_script Path.join(@interop_dir, "skills_ts_server.mjs")
  @ts_client_script Path.join(@interop_dir, "skills_ts_client.mjs")
  @server_package Path.join(@interop_dir, "node_modules/@modelcontextprotocol/server")
  @client_package Path.join(@interop_dir, "node_modules/@modelcontextprotocol/client")

  defmodule Plain do
    @moduledoc false
    use Arbor.MCP.Server.Handler
  end

  setup_all do
    node_path = System.find_executable("node")

    if node_path && not (File.dir?(@server_package) and File.dir?(@client_package)) do
      {output, exit_code} =
        System.cmd("npm", ["install"], cd: @interop_dir, stderr_to_stdout: true)

      assert exit_code == 0, "failed to install TypeScript interop dependencies: #{output}"
    end

    {:ok, skills} = Skills.load_all(@skills_dir)
    {:ok, node_path: node_path, skills: skills}
  end

  defp require_node!(nil), do: flunk("Node.js 24 or later is required for Skills interop tests")
  defp require_node!(_node_path), do: :ok

  describe "Arbor.MCP client → TypeScript SDK server" do
    setup %{node_path: node_path} do
      require_node!(node_path)

      {:ok, client} =
        Client.start_link(
          transport: :stdio,
          command: [node_path, @ts_server_script, @skills_dir],
          cd: @interop_dir,
          protocol_mode: :modern_only,
          health_check_interval: nil
        )

      on_exit(fn ->
        try do
          Client.disconnect(client)
        catch
          :exit, _reason -> :ok
        end
      end)

      %{client: client}
    end

    test "both implementations publish the same manifests", %{client: client, skills: ours} do
      assert {:ok, %{"extensions" => extensions}} = Client.server_capabilities(client)
      assert %{"directoryRead" => true} = extensions["io.modelcontextprotocol/skills"]

      assert {:ok, %{skills: theirs, invalid: [], next_cursor: nil}} = Client.list_skills(client)

      # The order of a manifest's files is each implementation's own.
      comparable = fn skill -> %{skill | files: %{}, resources: Enum.sort(skill.resources)} end

      assert theirs |> Enum.sort_by(& &1.uri) |> Enum.map(comparable) ==
               Enum.map(ours, comparable)
    end

    test "every file the SDK serves verifies against its entry", %{client: client, skills: ours} do
      for %Skill{} = local <- ours do
        assert {:ok, %{skill: skill}} = Client.get_skill(client, local.uri)

        for %{uri: uri} <- skill.resources do
          assert {:ok, content} = Client.read_skill_file(client, skill, uri)
          assert content == local.files[uri].content, uri
        end
      end
    end

    test "directories and errors match the specification", %{client: client} do
      assert {:ok, %{resources: resources, next_cursor: nil}} =
               Client.read_resource_directory(client, "skill://pdf-processing")

      assert Enum.map(resources, &{&1["name"], &1["mimeType"]}) |> Enum.sort() == [
               {"SKILL.md", "text/markdown"},
               {"assets", "inode/directory"},
               {"references", "inode/directory"},
               {"templates", "inode/directory"}
             ]

      assert {:error, %ProtocolError{code: -32602}} =
               Client.get_skill(client, "skill://missing/SKILL.md")

      assert {:error, %ProtocolError{code: -32602}} =
               Client.read_resource_directory(client, "skill://pdf-processing/SKILL.md")
    end
  end

  describe "TypeScript SDK host → Arbor.MCP server" do
    test "the SDK's SkillsClient lists, verifies and browses every skill", context do
      %{node_path: node_path, skills: skills} = context
      require_node!(node_path)

      runtime = RuntimeHTTPFixture.start(Plain)
      :ok = Server.add_skills(runtime, skills)

      listener =
        start_supervised!(
          {Bandit,
           plug: {HttpPlug, [runtime: runtime, path: "/mcp", protocol_mode: :modern_only]},
           ip: {127, 0, 0, 1},
           port: 0,
           startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)

      # The client prints one JSON line on stdout. Anything Node writes to
      # stderr is kept apart from it and shown only on failure.
      stderr =
        Path.join(System.tmp_dir!(), "skills-interop-#{System.unique_integer([:positive])}.log")

      on_exit(fn -> File.rm(stderr) end)

      {output, exit_code} =
        System.cmd(
          "/bin/sh",
          [
            "-c",
            ~s(exec "$0" "$1" "$2" 2>"$3"),
            node_path,
            @ts_client_script,
            "http://127.0.0.1:#{port}/mcp",
            stderr
          ],
          cd: @project_dir
        )

      assert exit_code == 0,
             "TypeScript Skills client failed: #{output}\n#{File.read!(stderr)}"

      results = Jason.decode!(output)

      assert results["supported"] == true
      assert results["directoryRead"] == true
      assert results["invalid"] == []
      assert %{"ttlMs" => 0, "cacheScope" => "private"} = results["listing"]

      entries = Map.new(skills, &{&1.uri, Skills.entry(&1)})
      assert length(results["skills"]) == map_size(entries)

      for %{"listed" => listed, "fetched" => fetched, "files" => files} <- results["skills"] do
        # The SDK accepted our entry, and skills/get agrees with skills/list.
        assert listed == entries[listed["uri"]]
        assert fetched == listed

        manifest = Map.new(listed["resources"], &{&1["uri"], &1})
        assert length(files) == map_size(manifest)

        for file <- files do
          assert file["verified"] == true, file["uri"]
          assert file["digest"] == manifest[file["uri"]]["digest"]
          assert file["size"] == manifest[file["uri"]]["size"]
        end

        # For the SKILL.md the SDK also compared the frontmatter it parsed.
        skill_md = Enum.find(files, &(&1["uri"] == listed["uri"]))
        assert skill_md["frontmatter"] == listed["frontmatter"]
        assert skill_md["text"] == true
      end

      binary =
        results["skills"]
        |> Enum.flat_map(& &1["files"])
        |> Enum.find(&String.ends_with?(&1["uri"], "/assets/pixel.bin"))

      assert %{"text" => false, "mimeType" => "application/octet-stream"} = binary

      assert %{"children" => children, "cacheScope" => "private"} =
               results["directories"]["skill://pdf-processing/templates"]

      assert Enum.map(children, &{&1["name"], &1["mimeType"]}) == [
               {"invoice.md", "text/markdown"},
               {"regional", "inode/directory"}
             ]

      assert Map.has_key?(results["directories"], "skill://pdf-processing/templates/regional")
      assert Map.has_key?(results["directories"], "skill://acme/billing/refunds")

      assert %{"code" => -32602} = results["errors"]["missingSkill"]
      assert %{"code" => -32602} = results["errors"]["notADirectory"]
    end
  end
end
