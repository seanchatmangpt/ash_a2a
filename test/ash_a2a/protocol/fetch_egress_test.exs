# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Protocol.FetchEgressTest do
  @moduledoc """
  Egress admission and redirect refusal for remote-derived fetches, against
  real loopback Bandit servers (`AshA2A.Test.EphemeralHttp`).
  """

  use ExUnit.Case, async: false

  alias AshA2A.Protocol.CardCache
  alias AshA2A.Protocol.Plug.OIDCDiscovery
  alias AshA2A.Test.EphemeralHttp

  defmodule Hits do
    @moduledoc false
    def start, do: Agent.start_link(fn -> 0 end, name: __MODULE__)
    def hit, do: Agent.update(__MODULE__, &(&1 + 1))
    def count, do: Agent.get(__MODULE__, & &1)
  end

  defmodule Target do
    @moduledoc "Second server: counts every request it receives."
    use Plug.Router
    plug(:match)
    plug(:dispatch)

    match _ do
      Hits.hit()
      Plug.Conn.send_resp(conn, 200, ~s({"keys":[]}))
    end
  end

  defmodule Redirector do
    @moduledoc "First server: redirects every request to the Target server."
    use Plug.Router
    plug(:match)
    plug(:dispatch)

    match _ do
      target = Application.fetch_env!(:ash_a2a, :fetch_egress_test_target)

      conn
      |> Plug.Conn.put_resp_header("location", target <> conn.request_path)
      |> Plug.Conn.send_resp(302, "")
    end
  end

  defmodule IdP do
    @moduledoc "OIDC provider: discovery document + JWKS on one loopback server."
    use Plug.Router
    plug(:match)
    plug(:dispatch)

    get "/.well-known/openid-configuration" do
      issuer = Application.fetch_env!(:ash_a2a, :fetch_egress_test_issuer)
      jwks_uri = Application.get_env(:ash_a2a, :fetch_egress_test_jwks_uri, issuer <> "/jwks")
      doc = %{"issuer" => issuer, "jwks_uri" => jwks_uri}

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(doc))
    end

    get "/jwks" do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"keys":[]}))
    end

    match _ do
      Plug.Conn.send_resp(conn, 404, "")
    end
  end

  @permissive [require_https: false, block_private_ips: false]
  @strict [require_https: true, block_private_ips: true]

  setup do
    previous = Application.get_env(:ash_a2a, :fetch_policy)

    on_exit(fn ->
      Application.put_env(:ash_a2a, :fetch_policy, previous)
      Application.delete_env(:ash_a2a, :fetch_egress_test_target)
      Application.delete_env(:ash_a2a, :fetch_egress_test_issuer)
      OIDCDiscovery.clear()
    end)

    OIDCDiscovery.clear()
    start_supervised!(%{id: Hits, start: {Hits, :start, []}})
    :ok
  end

  defp set_policy(policy), do: Application.put_env(:ash_a2a, :fetch_policy, policy)

  defp cache_dir do
    dir = Path.join(System.tmp_dir!(), "fetch-egress-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  describe "redirects" do
    test "card fetch does not follow a redirect to a second server" do
      target = EphemeralHttp.start!(Target)
      Application.put_env(:ash_a2a, :fetch_egress_test_target, target.base_url)
      redirector = EphemeralHttp.start!(Redirector)
      set_policy(@permissive)

      assert {:error, {:unexpected_status, 302}} =
               CardCache.fetch(redirector.base_url, cache_dir: cache_dir())

      assert Hits.count() == 0
    end

    test "OIDC discovery fetch does not follow a redirect to a second server" do
      target = EphemeralHttp.start!(Target)
      Application.put_env(:ash_a2a, :fetch_egress_test_target, target.base_url)
      redirector = EphemeralHttp.start!(Redirector)
      set_policy(@permissive)

      assert {:error, %{code: :discovery_error}} = OIDCDiscovery.discover(redirector.base_url)
      assert Hits.count() == 0
    end

    test "JWKS fetch does not follow a redirect from jwks_uri to a third server" do
      target = EphemeralHttp.start!(Target)
      Application.put_env(:ash_a2a, :fetch_egress_test_target, target.base_url)
      redirector = EphemeralHttp.start!(Redirector)
      idp = EphemeralHttp.start!(IdP)
      Application.put_env(:ash_a2a, :fetch_egress_test_issuer, idp.base_url)
      Application.put_env(:ash_a2a, :fetch_egress_test_jwks_uri, redirector.base_url <> "/jwks")
      on_exit(fn -> Application.delete_env(:ash_a2a, :fetch_egress_test_jwks_uri) end)
      set_policy(@permissive)

      assert {:error, %{code: :jwks_error}} = OIDCDiscovery.jwks(idp.base_url)
      assert Hits.count() == 0
    end
  end

  describe "strict policy" do
    test "refuses a loopback agent card URL before any request" do
      server = EphemeralHttp.start!(Target)
      set_policy(@strict)

      assert {:error, {:refused_webhook_scheme, _}} =
               CardCache.fetch(server.base_url, cache_dir: cache_dir())

      assert {:error, {:refused_webhook_private_address, _}} =
               CardCache.fetch(
                 "https://127.0.0.1:#{server.port}",
                 cache_dir: cache_dir()
               )

      assert Hits.count() == 0
    end

    test "refuses a loopback discovery issuer" do
      server = EphemeralHttp.start!(Target)
      set_policy(@strict)

      assert {:error, %{code: :discovery_error}} = OIDCDiscovery.discover(server.base_url)
      assert Hits.count() == 0
    end

    test "refuses a metadata-range jwks_uri from a permitted discovery document" do
      idp = EphemeralHttp.start!(IdP)
      Application.put_env(:ash_a2a, :fetch_egress_test_issuer, idp.base_url)
      Application.put_env(:ash_a2a, :fetch_egress_test_jwks_uri, "http://169.254.169.254/jwks")
      on_exit(fn -> Application.delete_env(:ash_a2a, :fetch_egress_test_jwks_uri) end)

      # The discovery host (loopback) is admitted by CIDR; the document's
      # jwks_uri is a different, unadmitted address and is refused on its own.
      set_policy(require_https: false, block_private_ips: true, allow_cidrs: ["127.0.0.0/8"])

      assert {:error, %{code: :jwks_error, detail: detail}} = OIDCDiscovery.jwks(idp.base_url)
      assert detail =~ "169.254.169.254"
    end
  end

  describe "opt-out" do
    test "permits loopback card fetch when the policy is relaxed for the module" do
      set_policy(card_cache: @permissive)
      server = EphemeralHttp.start!(Target)

      # Target serves non-card JSON: the fetch is admitted and reaches the
      # server (200), then fails card decoding -- not an admission refusal.
      assert {:error, {:invalid_card, _}} =
               CardCache.fetch(server.base_url, cache_dir: cache_dir())

      assert Hits.count() == 1
    end

    test "permits loopback discovery and JWKS when relaxed" do
      idp = EphemeralHttp.start!(IdP)
      Application.put_env(:ash_a2a, :fetch_egress_test_issuer, idp.base_url)
      set_policy(oidc_discovery: @permissive)

      assert {:ok, %{"keys" => []}} = OIDCDiscovery.jwks(idp.base_url)
    end
  end
end
