# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.ActuatorClient.Remote do
  @behaviour AshA2A.C2.ActuatorClient

  alias AshA2A.C2.Wire

  @impl true
  def execute(effect, cert, ctx) do
    with {:ok, endpoint} <- endpoint(ctx),
         {:ok, portable_effect} <- Wire.effect(effect),
         {:ok, response} <-
           post(
             endpoint,
             %{
               "effect" => portable_effect,
               "effect_digest" => effect.digest,
               "certificate" => Wire.certificate(cert)
             },
             ctx
           ),
         {:ok, result} <- decode(response.status, response.body) do
      {:ok, result}
    end
  end

  # The body carries the authority certificate: https only, no redirect follow,
  # no retry (the POST is non-idempotent). Only a safe transport subset of
  # `:c2_req_options` is filtered by `RemoteOptions` (only `:plug`, and only when
  # `:c2_allow_test_plug` is set) and merged FIRST so `base` always wins. The
  # timeout comes only from `ctx[:c2_receive_timeout]`.
  # Outside the test-plug seam the endpoint is admitted through
  # `AshA2A.Egress.EndpointPolicy` (CWE-918) and the connection pinned to the
  # admitted IP; refusal is `{:error, {:c2_endpoint_refused, code}}`.
  defp post(endpoint, body, ctx) do
    plug? = Keyword.has_key?(AshA2A.C2.RemoteOptions.build([], ctx), :plug)

    with {:ok, pinned} <- pinned(endpoint, plug?) do
      base =
        [
          method: :post,
          json: body,
          receive_timeout: Map.get(ctx, :c2_receive_timeout, 5_000)
        ] ++ pinned

      case Req.request(AshA2A.C2.RemoteOptions.build(base, ctx)) do
        {:ok, response} -> {:ok, %{response | body: json_body(response.body)}}
        {:error, _} -> {:error, :actuator_transport_refused}
      end
    end
  end

  defp pinned(endpoint, true), do: {:ok, [url: endpoint, redirect: false, retry: false]}

  defp pinned(endpoint, false) do
    case AshA2A.Egress.EndpointPolicy.admit(endpoint) do
      {:ok, admitted} ->
        {:ok,
         AshA2A.Egress.EndpointPolicy.request_options(admitted, "") ++
           [compressed: false, decode_body: false]}

      {:error, code, _detail} ->
        {:error, {:c2_endpoint_refused, code}}
    end
  end

  defp json_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      _ -> %{}
    end
  end

  defp json_body(body), do: body

  defp decode(status, %{"state" => "executed"} = receipt) when status in 200..299,
    do: {:ok, receipt}

  defp decode(status, %{"state" => "unknown_outcome"} = receipt) when status in 200..599,
    do: {:error, {:unknown_outcome, receipt}}

  defp decode(_, %{"refusal" => reason}), do: {:error, {:actuator_refused, reason}}
  defp decode(_, _), do: {:error, :actuator_transport_refused}

  defp endpoint(ctx) do
    case Map.fetch(ctx, :actuator_endpoint) do
      {:ok, "https://" <> _ = value} ->
        {:ok, value}

      {:ok, value} when is_binary(value) and value != "" ->
        {:error, {:c2_endpoint_not_https, :actuator_endpoint}}

      _ ->
        {:error, {:missing_c2_endpoint, :actuator_endpoint}}
    end
  end
end
