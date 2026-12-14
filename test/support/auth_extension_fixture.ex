defmodule Arbor.MCP.AuthExtensionFixture do
  @moduledoc false

  def config(opts \\ []) do
    idp_origin = token_origin(:idp, &token_response(:idp, &1, opts))
    as_origin = token_origin(:as, &token_response(:as, &1, opts))

    metadata = fn uri, _address, _options ->
      {issuer, origin} =
        if uri.host == "idp-contract.example",
          do: {"https://idp-contract.example", idp_origin},
          else: {"https://as-contract.example", as_origin}

      data =
        if uri.host == "mcp-contract.example" do
          %{
            "resource" => "https://mcp-contract.example/mcp",
            "authorization_servers" => ["https://as-contract.example"]
          }
        else
          %{
            "issuer" => issuer,
            "authorization_endpoint" => origin <> "/authorize",
            "token_endpoint" => origin <> "/token",
            "client_id_metadata_document_supported" => Keyword.get(opts, :cimd, false),
            "grant_types_supported" =>
              Keyword.get(opts, :grants, ["urn:ietf:params:oauth:grant-type:jwt-bearer"]),
            "authorization_grant_profiles_supported" =>
              Keyword.get(opts, :profiles, ["urn:ietf:params:oauth:grant-profile:id-jag"]),
            "token_endpoint_auth_methods_supported" =>
              Keyword.get(opts, :methods, [
                "client_secret_basic",
                "client_secret_post",
                "private_key_jwt"
              ]),
            "token_endpoint_auth_signing_alg_values_supported" => ["ES256"]
          }
        end

      {:ok, %{status: 200, headers: [], body: Jason.encode!(data)}}
    end

    %{
      resource_url: "https://mcp-contract.example/mcp",
      as_issuer: "https://as-contract.example",
      as_token_endpoint: as_origin <> "/token",
      idp_token_endpoint: idp_origin <> "/token",
      id_token: "id-token",
      idp_id_token: "id-token",
      client_id: "as-client",
      credential_issuer: "https://as-contract.example",
      idp_auth: %{
        issuer: "https://idp-contract.example",
        client_id: "idp-client",
        auth_method: :client_secret_basic,
        client_secret: "fake-idp-secret"
      },
      metadata_fetch: [
        http_client: metadata,
        dns_resolver: fn _host, _timeout -> {:ok, [{93, 184, 216, 34}]} end,
        allowed_endpoint_origins: [idp_origin, as_origin],
        allow_insecure_loopback: true
      ]
    }
  end

  # Bind once and read the assigned port from the live listener. Bypass 2.1
  # closes its probe socket before rebinding, racing other async tests.
  def token_origin(tag, response) do
    parent = self()
    unexpected = :counters.new(1, [])

    # Keep Bypass's unexpected-route check even in tests expecting an error.
    ExUnit.Callbacks.on_exit(fn ->
      if :counters.get(unexpected, 1) > 0 do
        ExUnit.Assertions.flunk("Unexpected request to #{tag} outside POST /token")
      end
    end)

    plug = fn
      %{method: "POST", request_path: "/token"} = conn, _ ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        params = URI.decode_query(body)
        send(parent, {tag, Plug.Conn.get_req_header(conn, "authorization"), params})
        {data, status} = response.(params)

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, Jason.encode!(data))

      conn, _ ->
        :counters.add(unexpected, 1, 1)
        Plug.Conn.send_resp(conn, 404, "Unexpected token endpoint request")
    end

    listener =
      ExUnit.Callbacks.start_supervised!(
        {Bandit,
         plug: plug,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]},
        id: make_ref()
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
    "http://localhost:#{port}"
  end

  defp token_response(:as, _params, opts) do
    default = %{"access_token" => "resource-token", "token_type" => "Bearer"}
    {Keyword.get(opts, :as_response, default), Keyword.get(opts, :as_status, 200)}
  end

  defp token_response(:idp, params, opts) do
    response =
      if params["subject_token_type"] == "urn:ietf:params:oauth:token-type:saml2" do
        %{
          "access_token" => "refresh-from-saml",
          "token_type" => Keyword.get(opts, :idp_token_type, "N_A"),
          "issued_token_type" =>
            Keyword.get(
              opts,
              :saml_issued_type,
              "urn:ietf:params:oauth:token-type:refresh_token"
            )
        }
      else
        %{
          "access_token" => "id-jag",
          "token_type" => Keyword.get(opts, :idp_token_type, "N_A"),
          "issued_token_type" =>
            Keyword.get(opts, :idp_issued_type, "urn:ietf:params:oauth:token-type:id-jag")
        }
      end

    response =
      if opts[:idp_token_type] == :omitted,
        do: Map.delete(response, "token_type"),
        else: response

    response =
      if opts[:idp_issued_type] == :omitted,
        do: Map.delete(response, "issued_token_type"),
        else: response

    {response, 200}
  end
end
