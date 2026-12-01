# Repo-only host for the official Skills extension scenarios (SEP-2640). It
# serves the skill fixtures under test/fixtures/skills with the published
# library: Arbor.MCP.Skills.load_all/2 and Arbor.MCP.Server.add_skills/3.
unless Code.ensure_loaded?(Arbor.MCP) do
  Mix.install([
    {:arbor_mcp, path: "."},
    {:plug_cowboy, "~> 2.7"},
    {:ranch, "== 1.8.1"},
    {:yamerl, "~> 0.10"}
  ])
end

{:ok, _started} = Application.ensure_all_started(:arbor_mcp)
{:ok, _started} = Application.ensure_all_started(:plug_cowboy)

defmodule SkillsConformanceHandler do
  use Arbor.MCP.Server.Handler

  def __server_info__, do: %{name: "arbor-skills-conformance", version: "1.0.0"}
end

defmodule SkillsConformanceRouter do
  @behaviour Plug

  @opts Arbor.MCP.HttpPlug.init(
          runtime: SkillsConformanceRuntime,
          protocol_mode: :modern_only,
          allowed_hosts: ["localhost", "127.0.0.1", "::1", "[::1]"],
          allowed_origins: :any
        )

  @impl true
  def init(_opts), do: []

  @impl true
  def call(conn, _opts), do: Arbor.MCP.HttpPlug.call(conn, @opts)
end

port = String.to_integer(List.first(System.argv(), "3099"))

{:ok, _supervisor} =
  Supervisor.start_link(
    [
      {Arbor.MCP.Server.Runtime,
       name: SkillsConformanceRuntime,
       handler: SkillsConformanceHandler,
       transport: :mounted_http,
       services: [replay_cache: []]},
      {Plug.Cowboy,
       scheme: :http, plug: SkillsConformanceRouter, options: [port: port, ip: {127, 0, 0, 1}]}
    ],
    strategy: :one_for_one
  )

{:ok, skills} = Arbor.MCP.Skills.load_all(Path.expand("../fixtures/skills", __DIR__))

# The harness exercises the first skill it is given, and its directory
# scenario needs one with a subdirectory, so pdf-processing is listed first.
skills = Enum.sort_by(skills, &(Arbor.MCP.Skills.Skill.name(&1) != "pdf-processing"))

# Listing each SKILL.md as a resource lets the harness observe the resource
# metadata the specification recommends for it.
for skill <- skills do
  :ok = Arbor.MCP.Server.add_skill(SkillsConformanceRuntime, skill, list_resource: true)
end

IO.puts("Server ready on http://localhost:#{port}/mcp")

receive do
  :stop -> :ok
end
