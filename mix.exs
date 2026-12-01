defmodule Arbor.MCP.MixProject do
  use Mix.Project

  @version "2.0.0-rc.8"
  @rpc_requirement "~> 1.0.0-rc.5"
  @github_url "https://github.com/trust-arbor/arbor_mcp"

  def project do
    [
      app: :arbor_mcp,
      name: "ArborMCP",
      version: @version,
      elixir: "~> 1.17",
      build_path: System.get_env("ARBOR_V2_BUILD") || "_build",
      lockfile: System.get_env("ARBOR_V2_LOCK") || "mix.lock",
      elixirc_paths: elixirc_paths(Mix.env()),
      # Runtime tests define encoders for private/unsafe payload fixtures.
      consolidate_protocols: Mix.env() != :test,
      test_ignore_filters: [~r"^test/conformance/(client|server|extensions_server)\.exs$"],
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: description(),
      package: package(),
      docs: docs(),
      source_url: @github_url,
      homepage_url: @github_url,
      test_coverage: [tool: ExCoveralls],
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit, :credo],
        ignore_warnings: ".dialyzer_ignore.exs",
        list_unused_filters: false,
        plt_local_path: "priv/plts",
        plt_core_path: "priv/plts"
      ],
      # No advisory exceptions. Cowlib 2.22.0 cleared EEF-CVE-2026-43966
      # (cow_http_struct_hd:escape_string/2), the last one, which had no fix
      # through 2.21.0. Plug still rejects the response-header bytes it covered;
      # dependency_advisory_mitigation_test.exs locks that and the lock floors.
      # Keep this list exact so `mix hex.audit` fails on every new advisory.
      hex: [
        ignore_advisories: []
      ],
      aliases: aliases()
    ]
  end

  defp aliases do
    [
      # Quick entry points for examples (see examples/README.md).
      # Individual .exs files do Mix.install and can be slow on first run.
      examples: [
        "run -e 'IO.puts(\"Arbor.MCP Examples — see examples/README.md\") ; IO.puts(\"Quick starts: elixir examples/utilities/*.exs or examples/getting_started/demo_client.exs\") ; IO.puts(\"Full demo: cd examples/getting_started && ./run_demo.sh\") ; IO.puts(\"Fast alias: mix examples.getting_started\")'"
      ],
      # Fast (no re-Mix.install) version of the getting-started patterns.
      # See examples/getting_started/README.md and the main examples/README.md.
      "examples.getting_started": ["run -r examples/support/getting_started.exs"]
    ]
  end

  def cli do
    [
      preferred_envs: [
        coveralls: :test,
        "coveralls.detail": :test,
        "coveralls.post": :test,
        "coveralls.html": :test,
        "coveralls.github": :test
      ]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :crypto, :ssl, :inets],
      mod: {Arbor.MCP.Application, []}
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      rpc_dep(),
      external_dep(:jason, "~> 1.4"),
      # Security floor: 1.10.2 fixes EEF-CVE-2026-94194 (HTTP/1 transfer
      # coding), EEF-CVE-2026-91043 (HTTP/2 header bounds), and
      # EEF-CVE-2026-92103 (HTTP/2 frame bounds), and includes the earlier
      # EEF-CVE-2026-82672 chunk-size fix from 1.10.1.
      external_dep(:mint, "~> 1.10 and >= 1.10.2"),
      external_dep(:mint_web_socket, "~> 1.0"),
      external_dep(:castore, "~> 1.0"),
      external_dep(:telemetry, "~> 1.2"),
      external_dep(:ex_doc, "~> 0.40", only: :dev, runtime: false),
      external_dep(:credo, "~> 1.7", only: [:dev, :test], runtime: false),
      external_dep(:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false),
      external_dep(:sobelow, "~> 0.13", only: [:dev, :test], runtime: false),
      external_dep(:excoveralls, "~> 0.18", only: :test),
      external_dep(:git_hooks, "~> 0.7", only: [:dev], runtime: false),
      external_dep(:plug_cowboy, "~> 2.7", optional: true),
      # Not used directly; declared so consumers who select Cowboy resolve
      # 2.21.0, which fixes EEF-CVE-2026-115701 (unbounded buffering of
      # pipelined HTTP/1.1 data). plug_cowboy's `~> 2.7` still allows 2.18-2.20.
      external_dep(:cowboy, "~> 2.21", optional: true),
      # Host-managed listeners may resolve compatible backend releases. Owned
      # startup separately checks its qualified Bandit/Thousand Island ABI.
      # 1.14.1 also fixes the HTTP/2 tiny-DATA body memory advisory; it
      # includes the HTTP/1, HTTP/2 and WebSocket fixes published
      # in 1.14.0 (EEF-CVE-2026-108525 and ten others), on top of 1.13.1's
      # HTTP/1 authority, HTTP/2 blocked-send and Phoenix error-response fixes.
      external_dep(:bandit, "~> 1.14 and >= 1.14.1", optional: true),
      external_dep(:thousand_island, "~> 1.6", optional: true),
      # Not used directly; declared so consumers resolve a cowlib that fixes
      # EEF-CVE-2026-43971 (Link header directive smuggling in cow_link) and
      # EEF-CVE-2026-113431 (unbounded decoded HTTP/2 header-list size, fixed
      # in 2.22.0), which plug_cowboy's own requirements still allow.
      external_dep(:cowlib, "~> 2.22", optional: true),
      # Match Cowboy's supported Ranch families without constraining host-owned
      # listeners to the separately qualified owned Ranch 1.8.1 constructor ABI.
      external_dep(:ranch, ">= 1.8.1 and < 3.0.0", optional: true),
      # 1.20.4 fixes EEF-CVE-2026-120287 (Plug.Parsers.MULTIPART did not
      # charge part and header framing against `:length`).
      external_dep(:plug, "~> 1.16 and >= 1.20.4"),
      external_dep(:fuse, "~> 2.4", optional: true),
      # MCP protocol support
      external_dep(:ex_json_schema, "~> 0.10"),
      # Security floor: 3.1.2 fixes EEF-CVE-2026-97853 (unbounded allocation
      # in Decimal.round/3 via places). Not used directly; declared so
      # consumers cannot resolve 3.1.1 through ex_json_schema's `~> 3.0`.
      # 3.1.2 requires Elixir ~> 1.12 and remains compatible with the OTP
      # 27.0 / Elixir 1.17.3 CI matrix entry.
      external_dep(:decimal, "~> 3.1 and >= 3.1.2"),
      # 0.28 is the first JSV line that allows idna 8.
      external_dep(:jsv, "~> 0.28.1"),
      # Security floor: 8.0.0 fixes EEF-CVE-2026-117678 (punycode labels were
      # decoded before the 63-octet length check). Not used directly; declared
      # so consumers cannot resolve 7.x through JSV's `~> 6.0 or ~> 7.0 or ~> 8.0`.
      external_dep(:idna, "~> 8.0"),
      # Parses SKILL.md frontmatter for the Skills extension (Arbor.MCP.Skills).
      # Optional: only servers that load skills and clients that verify them
      # need it.
      external_dep(:yaml_elixir, "~> 2.12", optional: true),
      external_dep(:html_entities, "~> 0.5", only: [:dev, :test]),
      external_dep(:propcheck, "~> 1.4", only: :test),
      external_dep(:benchee, "~> 1.0", only: [:dev, :test]),
      external_dep(:bypass, "~> 2.0", only: :test),
      # 1.11.13 fixes EEF-CVE-2026-65625 (AES-GCM tag length), -65626
      # (RSAES-PKCS1-v1_5 padding oracle), -65627 (JWE zip decompression),
      # -65628 (JWK.shared_secret recursion) and -65629 (weak PBKDF2 for
      # password-encrypted key export). This library only signs and verifies
      # JWS and reaches none of them; the floor keeps consumers' dependency
      # graphs off the vulnerable releases.
      external_dep(:jose, "~> 1.11 and >= 1.11.13")
    ]
  end

  # Published packages resolve Arbor.RPC from Hex. Local cutover testing opts in
  # to a checkout explicitly; no repository-relative staging path ships.
  defp rpc_dep do
    case System.get_env("ARBOR_RPC_PATH") do
      nil -> {:arbor_rpc, @rpc_requirement}
      path -> {:arbor_rpc, path: Path.expand(path), override: true}
    end
  end

  # Reuse an existing dependency source cache during isolated split QA.
  # Keep the declared versions and options when the override is absent.
  defp external_dep(app, version, opts \\ []) do
    case System.get_env("ARBOR_V2_DEPS") do
      nil ->
        {app, version, opts}

      path ->
        {app, version,
         Keyword.merge(opts,
           path: Path.join(Path.expand(path), Atom.to_string(app)),
           override: true
         )}
    end
  end

  defp description do
    """
    Elixir MCP clients and servers with tools, resources and prompts over stdio, HTTP and BEAM, with supervised per-server runtimes.
    """
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{
        "GitHub" => @github_url,
        "Changelog" => "#{@github_url}/blob/v#{@version}/CHANGELOG.md",
        "MCP Spec" => "https://modelcontextprotocol.io",
        "MCP Migration" => "#{@github_url}/blob/v#{@version}/docs/guides/MIGRATING_V1_TO_V2.md"
      },
      # NOTE: `dev/` (repo-only mix tasks + Arbor.MCP.SpecSync) is intentionally
      # not listed, so it never ships to Hex.
      files: ~w(
          lib
          .formatter.exs
          mix.exs
          README.md
          usage-rules.md
          LICENSE
          CHANGELOG.md
          docs/ARCHITECTURE.md
          docs/FEATURES.md
          docs/CONFIGURATION.md
          docs/HTTP_LISTENERS.md
          docs/DEVELOPMENT.md
          docs/DSL_GUIDE.md
          docs/PROTOCOL_GUIDE.md
          docs/SECURITY.md
          docs/TRANSPORT_GUIDE.md
          docs/TROUBLESHOOTING.md
          docs/getting-started
          docs/guides
          docs/RUNTIME_GUIDE.md
          docs/README.md
          docs/API_REFERENCE.md
          docs/SCHEMAS.md
          docs/DIAGNOSTICS.md
          docs/STORAGE.md
          docs/RELEASING.md
          docs/ROADMAP.md
          docs/MAINTENANCE_POLICY.md
          docs/MCP_REQUIREMENTS.md
          docs/MCP_APPS.md
          docs/MCP_SKILLS.md
          docs/MCP_ASSURANCE.md
          docs/MCP_SOURCE_REVIEW.md
        )
    ]
  end

  # Specifies which paths to compile per environment.
  #
  # `dev/` holds repo-only tooling (the `mix test.suite` / `mix mcp.sync_spec`
  # family and `Arbor.MCP.SpecSync.*`). It is compiled for local development and
  # tests but is deliberately absent from `package.files`, so it never reaches
  # consumers' `mix help` (audit L1). `Arbor.MCP.Testing.*` stays under `lib/` as a
  # documented, published test kit.
  defp elixirc_paths(:test),
    do: [
      "lib",
      "dev",
      "test/support",
      "test/arbor_mcp/compliance",
      "test/arbor_mcp/compliance/features",
      "test/arbor_mcp/compliance/handlers"
    ]

  defp elixirc_paths(:dev), do: ["lib", "dev"]

  defp elixirc_paths(_), do: ["lib"]

  defp docs do
    [
      main: "readme",
      canonical: "https://hexdocs.pm/arbor_mcp",
      warnings_as_errors: true,
      skip_undefined_reference_warnings_on: ["CHANGELOG.md"],
      extras: [
        "README.md",
        "docs/FEATURES.md",
        "docs/MCP_REQUIREMENTS.md",
        "docs/MCP_APPS.md",
        "docs/MCP_SKILLS.md",
        "docs/MCP_ASSURANCE.md",
        "docs/MCP_SOURCE_REVIEW.md",
        {"usage-rules.md", title: "Agent usage rules"},
        "docs/guides/MIGRATING_V1_TO_V2.md",
        "docs/guides/V2_RELEASE_CANDIDATE.md",
        "docs/getting-started/QUICKSTART.md",
        "docs/guides/USER_GUIDE.md",
        "docs/guides/PHOENIX_GUIDE.md",
        "docs/DSL_GUIDE.md",
        "docs/TRANSPORT_GUIDE.md",
        "docs/CONFIGURATION.md",
        "docs/HTTP_LISTENERS.md",
        "docs/RUNTIME_GUIDE.md",
        {"docs/README.md", filename: "documentation", title: "Documentation index"},
        "docs/API_REFERENCE.md",
        "docs/SCHEMAS.md",
        "docs/DIAGNOSTICS.md",
        "docs/STORAGE.md",
        "docs/RELEASING.md",
        "docs/ROADMAP.md",
        "docs/MAINTENANCE_POLICY.md",
        "docs/PROTOCOL_GUIDE.md",
        "docs/getting-started/MIGRATION.md",
        "docs/SECURITY.md",
        "docs/ARCHITECTURE.md",
        "docs/DEVELOPMENT.md",
        "docs/TROUBLESHOOTING.md",
        "CHANGELOG.md"
      ],
      extra_section: "GUIDES",
      source_ref: "v#{@version}",
      groups_for_extras: [
        Introduction: ~r/README/,
        Guides:
          ~r/FEATURES|QUICKSTART|RUNTIME_GUIDE|MIGRATING_V1_TO_V2|V2_RELEASE_CANDIDATE|USER_GUIDE|PHOENIX_GUIDE|DSL_GUIDE|SCHEMAS|STORAGE|DIAGNOSTICS|API_REFERENCE|TRANSPORT_GUIDE|HTTP_LISTENERS|PROTOCOL_GUIDE|CONFIGURATION|getting-started\/MIGRATION|SECURITY|ARCHITECTURE|TROUBLESHOOTING/,
        Maintainers: ~r/DEVELOPMENT|RELEASING|ROADMAP|MAINTENANCE_POLICY/,
        Changelog: ~r/CHANGELOG/
      ],
      groups_for_modules: [
        "MCP Core": [
          Arbor.MCP,
          Arbor.MCP.Client,
          Arbor.MCP.Server,
          Arbor.MCP.Server.Handler,
          Arbor.MCP.Server.DSL,
          Arbor.MCP.Server.DSL.Result,
          Arbor.MCP.Server.Result,
          Arbor.MCP.Server.MRTR.InputRequired,
          Arbor.MCP.HttpPlug,
          Arbor.MCP.Types,
          Arbor.MCP.Content,
          Arbor.MCP.Error,
          Arbor.MCP.Response
        ],
        "MCP Transports": [
          Arbor.MCP.Transport,
          Arbor.MCP.Transport.Stdio,
          Arbor.MCP.Transport.HTTP,
          Arbor.MCP.Transport.SSEClient,
          Arbor.MCP.Transport.Local
        ],
        Authorization: [
          Arbor.MCP.Authorization
        ],
        "MCP Extensions": [
          Arbor.MCP.Apps,
          Arbor.MCP.Skills,
          Arbor.MCP.Skills.Skill,
          Arbor.MCP.Skills.Frontmatter,
          Arbor.MCP.Skills.Extension,
          Arbor.MCP.Tasks,
          Arbor.MCP.Tasks.Extension
        ]
      ],
      filter_modules: fn mod, _ ->
        # Hide pure internals and repo-only tooling from the sidebar.
        # Public replacement APIs remain visible.
        name = inspect(mod)

        not String.starts_with?(name, "Arbor.MCP.Internal.") and
          not String.starts_with?(name, "Arbor.MCP.SpecSync.") and
          not String.starts_with?(name, "Mix.Tasks.") and
          not String.contains?(name, ".Test.")
      end,
      before_closing_body_tag: fn
        :html ->
          """
          <script>
            // Add copy button to code blocks
            document.addEventListener('DOMContentLoaded', function() {
              var blocks = document.querySelectorAll('pre code');
              blocks.forEach(function(block) {
                var button = document.createElement('button');
                button.className = 'copy-button';
                button.textContent = 'Copy';
                button.addEventListener('click', function() {
                  navigator.clipboard.writeText(block.textContent);
                  button.textContent = 'Copied!';
                  setTimeout(function() { button.textContent = 'Copy'; }, 2000);
                });
                block.parentNode.insertBefore(button, block);
              });
            });
          </script>
          <style>
            .copy-button {
              position: absolute;
              top: 5px;
              right: 5px;
              padding: 2px 8px;
              font-size: 12px;
              background: #f0f0f0;
              border: 1px solid #ccc;
              border-radius: 3px;
              cursor: pointer;
            }
            pre { position: relative; }
          </style>
          """

        _ ->
          ""
      end
    ]
  end
end
