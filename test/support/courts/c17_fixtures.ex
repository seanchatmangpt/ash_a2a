# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.Fixtures.C17 do
  @moduledoc """
  Real-implementation fixtures for the C2 control-court
  (`test/courts/17_c2_control_court_test.exs`): effect/certificate/context builders, client
  behaviour implementations, HTTP plugs served through the real `Req` plug adapter, and a real
  unix-socket frame listener. No mocks, no sleeps.
  """

  alias AshA2A.C2.{Certificate, PreparedEffect}

  @nonce "0123456789abcdef0123"

  def nonce, do: @nonce
  def audience, do: "actuator.example"

  @doc "Control-plane effect (payload is NOT the actuator profile)."
  def effect, do: PreparedEffect.new("alice", "files.write", "doc-1", %{"bytes" => 3})

  @doc "Effect whose payload carries exactly the five actuator-profile keys."
  def actuator_effect(overrides \\ %{}) do
    payload =
      Map.merge(
        %{
          "effect_type" => "write",
          "consequence_class" => "low",
          "effect_instance_id" => "inst-1",
          "resource_bounds" => %{"max_bytes" => 10},
          "params" => %{"path" => "/x"}
        },
        overrides
      )

    PreparedEffect.new("alice", "files.write", "doc-1", payload)
  end

  @doc "Mediation context agreeing with `cert/2` defaults."
  def ctx(extra \\ %{}) do
    Map.merge(
      %{
        policy_epoch: 7,
        revocation_epoch: 3,
        generation: 5,
        principal: "alice",
        audience: audience(),
        now_ms: 1_500_000
      },
      extra
    )
  end

  @doc "Certificate bound to `effect` and agreeing with `ctx/1` defaults."
  def cert(%PreparedEffect{} = effect, overrides \\ %{}) do
    base = %{
      version: 1,
      effect_digest: effect.digest,
      principal: effect.principal,
      policy_epoch: 7,
      revocation_epoch: 3,
      generation: 5,
      nonce: @nonce,
      not_before_ms: 1_000_000,
      expires_at_ms: 2_000_000,
      audience: audience(),
      threshold: 1,
      signatures: [
        %{signer: "k1", kid: "k1", alg: "ML-DSA-87", nonce: @nonce, signature: <<1, 2, 3, 4>>}
      ]
    }

    struct!(Certificate, Map.merge(base, overrides))
  end

  defmodule AdmittingAuthority do
    @moduledoc false
    @behaviour AshA2A.C2.AuthorityClient

    @impl true
    def authorize(request, _ctx),
      do: {:ok, AshA2A.C2.AuthorityResponse.admit(AshA2A.Courts.Fixtures.C17.cert(request.effect))}
  end

  defmodule RefusingAuthority do
    @moduledoc false
    @behaviour AshA2A.C2.AuthorityClient

    @impl true
    def authorize(_request, _ctx), do: {:ok, AshA2A.C2.AuthorityResponse.refuse("policy_denied")}
  end

  defmodule UnreachableAuthority do
    @moduledoc false
    @behaviour AshA2A.C2.AuthorityClient

    @impl true
    def authorize(_request, _ctx), do: {:error, :authority_transport_refused}
  end

  defmodule ExecutingActuator do
    @moduledoc false
    @behaviour AshA2A.C2.ActuatorClient

    @impl true
    def execute(effect, cert, _ctx) do
      send(self(), {:actuated, effect.digest, cert.effect_digest})
      {:ok, %{"state" => "executed", "effect_digest" => effect.digest}}
    end
  end

  defmodule RefusingActuator do
    @moduledoc false
    @behaviour AshA2A.C2.ActuatorClient

    @impl true
    def execute(_effect, _cert, _ctx), do: {:error, {:actuator_refused, "stale_generation"}}
  end

  defmodule IssuingPolicy do
    @moduledoc false

    def admit(_request, ctx), do: Map.get(ctx, :policy_admit, :ok)

    def issue(request, _ctx), do: {:ok, AshA2A.Courts.Fixtures.C17.cert(request.effect)}
  end

  defmodule PdpPlug do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      pdp = Keyword.get(opts, :pdp, "https://pdp.example")
      endpoint = Keyword.get(opts, :endpoint, "https://pdp.example/access/v1/evaluation")

      if conn.method == "GET" do
        reply(conn, %{"policy_decision_point" => pdp, "access_evaluation_endpoint" => endpoint})
      else
        reply(conn, %{"decision" => Keyword.get(opts, :decision, true)})
      end
    end

    defp reply(conn, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(body))
    end
  end

  defmodule RemotePlug do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      {:ok, raw, conn} = read_body(conn)

      echo =
        case Jason.decode(raw) do
          {:ok, %{"effect_digest" => d}} -> d
          _ -> nil
        end

      status = Keyword.get(opts, :status, 200)

      case Keyword.get(opts, :body, %{}) do
        body when is_map(body) ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(Map.put(body, "echo", echo)))

        body when is_binary(body) ->
          conn
          |> put_resp_content_type("text/plain")
          |> send_resp(status, body)
      end
    end
  end

  defmodule FrameServer do
    @moduledoc """
    One-shot real unix-socket listener speaking `<<len::32, payload>>` frames. Sends
    `{:listening, path}` to the owner once bound, `{:frame, payload}` after reading the request
    frame, then replies with `reply` (a map is JSON-encoded, a binary is sent verbatim).
    """

    def start(owner, reply) do
      path = "/tmp/c17_" <> Integer.to_string(System.unique_integer([:positive])) <> ".sock"
      pid = spawn(fn -> serve(owner, path, reply) end)
      {path, pid}
    end

    defp serve(owner, path, reply) do
      File.rm(path)

      {:ok, listener} =
        :gen_tcp.listen(0, [
          :binary,
          packet: :raw,
          active: false,
          ifaddr: {:local, String.to_charlist(path)}
        ])

      send(owner, {:listening, path})
      {:ok, socket} = :gen_tcp.accept(listener, 5_000)
      {:ok, <<len::32>>} = :gen_tcp.recv(socket, 4, 5_000)
      {:ok, payload} = :gen_tcp.recv(socket, len, 5_000)
      send(owner, {:frame, payload})

      out = if is_binary(reply), do: reply, else: Jason.encode!(reply)
      :gen_tcp.send(socket, <<byte_size(out)::32, out::binary>>)
      :gen_tcp.close(socket)
      :gen_tcp.close(listener)
      File.rm(path)
    end
  end
end
