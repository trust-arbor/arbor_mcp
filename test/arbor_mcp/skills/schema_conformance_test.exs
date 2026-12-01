defmodule Arbor.MCP.Skills.SchemaConformanceTest do
  @moduledoc """
  The Skills messages an ArborMCP server sends, validated against the JSON
  schema the extension publishes (see `test/fixtures/schema/ext-skills`).
  """

  use ExUnit.Case, async: true

  alias Arbor.MCP.{Client, Server, Skills}
  alias Arbor.MCP.Client.Internal.Request, as: ClientRequest

  @schema "test/fixtures/schema/ext-skills/schema.json" |> File.read!() |> Jason.decode!()
  @external_resource "test/fixtures/schema/ext-skills/schema.json"

  defmodule Plain do
    @moduledoc false
    use Arbor.MCP.Server.Handler
  end

  defmodule Dynamic do
    @moduledoc false
    use Arbor.MCP.Server.Handler

    @impl true
    def handle_get_skill(uri, state) do
      {:ok,
       %{
         "uri" => uri,
         "frontmatter" => %{"name" => "daily", "description" => "Today's report."},
         "resources" => "dynamic"
       }, state}
    end
  end

  defp root(definition) do
    @schema
    |> Map.put("$ref", "#/$defs/#{definition}")
    |> JSV.build!(warnings: :silence)
  end

  defp assert_valid(message, definition) do
    message = message |> Jason.encode!() |> Jason.decode!()

    case JSV.validate(message, root(definition), cast: false, cast_formats: false) do
      {:ok, _data} ->
        :ok

      {:error, error} ->
        flunk("#{definition}: #{inspect(JSV.normalize_error(error), pretty: true)}")
    end
  end

  defp refute_valid(message, definition) do
    assert {:error, _error} =
             JSV.validate(message, root(definition), cast: false, cast_formats: false)
  end

  defp response(result), do: %{"jsonrpc" => "2.0", "id" => 1, "result" => result}

  defp request(client, method, params) do
    ClientRequest.make_request(client, method, params, [format: :map], 5_000)
  end

  defp start(handler, skills \\ []) do
    {:ok, server} = Server.start_link(transport: :test, handler: handler)
    for skill <- skills, do: :ok = Server.add_skill(server, skill)

    {:ok, client} =
      Client.start_link(
        transport: :test,
        server: server,
        protocol_mode: :modern_only,
        health_check_interval: nil,
        reconnect: false
      )

    client
  end

  defp skill do
    {:ok, skill} =
      Skills.new(
        %{
          "SKILL.md" =>
            "---\nname: pdf-processing\ndescription: Work with PDFs.\nlicense: MIT\n---\n",
          "templates/invoice.md" => "# Invoice\n",
          "templates/regional/eu.md" => "# EU\n",
          "assets/logo.bin" => <<0, 255>>
        },
        meta: %{"io.modelcontextprotocol.skills/example" => true}
      )

    skill
  end

  test "the fixture is the schema this test was written against" do
    assert @schema["$id"] == "https://modelcontextprotocol.io/ext-skills/beta/schema.json"

    for definition <- ~w(Skill ListSkillsResultResponse GetSkillResultResponse
          ReadResourceDirectoryResultResponse ReadResourceResultResponse JSONRPCErrorResponse) do
      assert is_map(@schema["$defs"][definition]), definition
    end
  end

  test "results for skills added to the server are valid" do
    client = start(Plain, [skill()])
    uri = "skill://pdf-processing/SKILL.md"

    assert {:ok, list} = request(client, "skills/list", %{})
    assert_valid(response(list), "ListSkillsResultResponse")
    assert [entry] = list["skills"]
    assert_valid(entry, "Skill")

    assert {:ok, get} = request(client, "skills/get", %{"uri" => uri})
    assert_valid(response(get), "GetSkillResultResponse")

    for directory <- ["skill://pdf-processing", "skill://pdf-processing/templates"] do
      assert {:ok, listing} = request(client, "resources/directory/read", %{"uri" => directory})
      assert_valid(response(listing), "ReadResourceDirectoryResultResponse")
    end

    for file <- [uri, "skill://pdf-processing/assets/logo.bin"] do
      assert {:ok, read} = request(client, "resources/read", %{"uri" => file})
      assert_valid(response(read), "ReadResourceResultResponse")
    end
  end

  test "a dynamic skill's entry is valid" do
    client = start(Dynamic)

    assert {:ok, get} =
             request(client, "skills/get", %{"uri" => "skill://reports/daily/SKILL.md"})

    assert %{"skill" => %{"resources" => "dynamic"}} = get
    assert_valid(response(get), "GetSkillResultResponse")
  end

  test "errors are valid JSON-RPC error responses" do
    client = start(Plain, [skill()])

    for {method, uri} <- [
          {"skills/get", "skill://missing/SKILL.md"},
          {"resources/directory/read", "skill://pdf-processing/SKILL.md"}
        ] do
      assert {:error, %{"code" => -32602} = error} = request(client, method, %{"uri" => uri})
      assert_valid(%{"jsonrpc" => "2.0", "id" => 1, "error" => error}, "JSONRPCErrorResponse")
    end
  end

  test "the schema refuses what the specification forbids" do
    entry = Skills.entry(skill())

    refute_valid(Map.delete(entry, "resources"), "Skill")
    refute_valid(%{entry | "resources" => "static"}, "Skill")
    refute_valid(%{entry | "frontmatter" => %{"name" => "pdf-processing"}}, "Skill")

    refute_valid(
      response(%{"resultType" => "complete", "skills" => [entry], "cacheScope" => "public"}),
      "ListSkillsResultResponse"
    )
  end
end
