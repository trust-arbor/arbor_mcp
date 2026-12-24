defmodule Arbor.MCP.Security.DependencyAdvisoryMitigationTest do
  @moduledoc false

  use ExUnit.Case, async: true

  import Plug.Test

  alias Mix.Dep.Lock
  alias Mix.Project

  test "Mint requirement and lock exclude versions affected by December 2026 advisories" do
    mint_dep = List.keyfind(Project.config()[:deps], :mint, 0)
    requirement = elem(mint_dep, 1)

    assert Version.match?("1.12.0", requirement)
    refute Version.match?("1.11.0", requirement)

    locked_version = Lock.read()[:mint] |> elem(2)
    assert Version.compare(locked_version, "1.12.0") in [:eq, :gt]
  end

  test "JOSE requirement and lock exclude versions affected by EEF-CVE-2026-65625 through 65629" do
    jose_dep = List.keyfind(Project.config()[:deps], :jose, 0)
    requirement = elem(jose_dep, 1)

    assert Version.match?("1.11.13", requirement)
    refute Version.match?("1.11.12", requirement)

    locked_version = Lock.read()[:jose] |> elem(2)
    assert Version.compare(locked_version, "1.11.13") in [:eq, :gt]
  end

  test "Decimal requirement and lock exclude versions affected by EEF-CVE-2026-137152" do
    decimal_dep = List.keyfind(Project.config()[:deps], :decimal, 0)
    requirement = elem(decimal_dep, 1)

    assert Version.match?("3.2.1", requirement)
    refute Version.match?("3.2.0", requirement)

    locked_version = Lock.read()[:decimal] |> elem(2)
    assert Version.compare(locked_version, "3.2.1") in [:eq, :gt]
  end

  test "Bandit requirement and lock include the October 28 HTTP/2 body memory fix" do
    requirement = Project.config()[:deps] |> List.keyfind(:bandit, 0) |> elem(1)
    assert Version.match?("1.14.1", requirement)
    refute Version.match?("1.14.0", requirement)
    refute Version.match?("1.13.1", requirement)
    refute Version.match?("1.13.0", requirement)

    lock = Lock.read()
    assert elem(lock[:bandit], 2) == "1.14.1"
    assert elem(lock[:thousand_island], 2) == "1.6.0"
    assert Version.compare(elem(lock[:hpax], 2), "1.1.1") in [:eq, :gt]
  end

  test "Cowlib and Plug.Crypto locks include the October 2026 advisory fixes" do
    lock = Lock.read()
    assert Version.compare(elem(lock[:cowlib], 2), "2.21.0") in [:eq, :gt]
    assert Version.compare(elem(lock[:plug_crypto], 2), "2.2.1") in [:eq, :gt]
  end

  test "requirements and locks exclude versions affected by the November and December 2026 advisories" do
    deps = Project.config()[:deps]
    lock = Lock.read()

    # {package, first fixed version, last affected version}
    for {app, fixed, affected} <- [
          # EEF-CVE-2026-115701
          {:cowboy, "2.21.0", "2.20.0"},
          # EEF-CVE-2026-113431
          {:cowlib, "2.22.0", "2.21.0"},
          # EEF-CVE-2026-130409, -135639 and -155471
          {:plug, "1.21.0", "1.20.6"},
          # EEF-CVE-2026-117678
          {:idna, "8.0.0", "7.1.0"}
        ] do
      requirement = deps |> List.keyfind(app, 0) |> elem(1)

      assert Version.match?(fixed, requirement), "#{app} requirement rejects #{fixed}"
      refute Version.match?(affected, requirement), "#{app} requirement allows #{affected}"
      assert Version.compare(elem(lock[app], 2), fixed) in [:eq, :gt]
    end

    # JSV 0.28 is the first line whose idna requirement allows 8.x.
    jsv_requirement = deps |> List.keyfind(:jsv, 0) |> elem(1)
    refute Version.match?("0.27.0", jsv_requirement)
  end

  test "no advisory is excepted" do
    assert Project.config()[:hex][:ignore_advisories] == []
  end

  test "Plug rejects response-header bytes covered by EEF-CVE-2026-43966" do
    conn = conn(:get, "/")

    for invalid <- ["safe\r\nx-injected: true", "safe\n", <<"safe", 0>>] do
      assert_raise Plug.Conn.InvalidHeaderError, fn ->
        Plug.Conn.put_resp_header(conn, "x-test", invalid)
      end
    end
  end

  test "Arbor.MCP modules do not import cow_cookie:cookie/1 (EEF-CVE-2026-43969, fixed in Cowlib 2.21.0)" do
    refute {:cow_cookie, :cookie, 1} in application_imports([:arbor_mcp])
  end

  test "the Arbor.MCP server stack does not import cow_link:link/1 from EEF-CVE-2026-43971" do
    refute {:cow_link, :link, 1} in application_imports([
             :arbor_mcp,
             :plug,
             :plug_cowboy,
             :cowboy
           ])
  end

  defp application_imports(applications) do
    Enum.flat_map(applications, fn application ->
      {:ok, modules} = :application.get_key(application, :modules)

      Enum.flat_map(modules, fn module ->
        {:module, ^module} = Code.ensure_loaded(module)

        case :code.which(module) do
          path when is_list(path) ->
            case :beam_lib.chunks(path, [:imports]) do
              {:ok, {_module, [{:imports, module_imports}]}} -> module_imports
              _unavailable -> []
            end

          _not_loaded ->
            []
        end
      end)
    end)
  end
end
