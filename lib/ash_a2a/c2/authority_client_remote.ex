# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.AuthorityClient.Remote do
  @behaviour AshA2A.C2.AuthorityClient

  alias AshA2A.C2.{AuthorityResponse, Wire}

  @impl true
  def authorize(request, ctx) do
    with {:ok, endpoint} <- endpoint(ctx, :authority_endpoint),
         {:ok, body} <- Wire.authority_request(request),
         {:ok, response} <- post(endpoint, body, ctx),
         {:ok, result} <- decode(response.status, response.body) do
      {:ok, result}
    end
  end

  # The response is trusted for "admit": https only, no redirect follow, no retry.
  # `:c2_req_options` is filtered by `RemoteOptions` (only `:plug`, and only when
  # `:c2_allow_test_plug` is set) and merged FIRST, so `base` always wins. The
  # timeout comes only from `ctx[:c2_receive_timeout]`.
  # Outside the test-plug seam the endpoint is admitted through
  # `AshA2A.Egress.EndpointPolicy` (CWE-918: public addresses only, no userinfo)
  # and the connection is pinned to the admitted IP; the body is decoded here
  # (`decode_body: false`). A refusal is `{:error, {:c2_endpoint_refused, code}}`.
  defp post(endpoint, body, ctx) do
    plug? = Keyword.has_key?(AshA2A.C2.RemoteOptions.build([], ctx), :plug)

    with {:ok, pinned} <- pinned(endpoint, plug?) do
      base =
        [method: :post, json: body, receive_timeout: timeout(ctx)] ++ pinned

      case Req.request(AshA2A.C2.RemoteOptions.build(base, ctx)) do
        {:ok, response} -> {:ok, %{response | body: json_body(response.body)}}
        {:error, _} -> {:error, :authority_transport_refused}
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

  defp decode(status, %{"decision" => "admit", "certificate" => cert}) when status in 200..299 do
    with {:ok, decoded} <- Wire.decode_certificate(cert),
         do: {:ok, AuthorityResponse.admit(decoded)}
  end

  defp decode(status, %{"decision" => "refuse", "reason" => reason}) when status in 200..499,
    do: {:ok, AuthorityResponse.refuse(reason)}

  defp decode(_, _), do: {:error, :authority_transport_refused}

  defp endpoint(ctx, key) do
    case Map.fetch(ctx, key) do
      {:ok, "https://" <> _ = value} ->
        {:ok, value}

      {:ok, value} when is_binary(value) and value != "" ->
        {:error, {:c2_endpoint_not_https, key}}

      _ ->
        {:error, {:missing_c2_endpoint, key}}
    end
  end

  defp timeout(ctx), do: Map.get(ctx, :c2_receive_timeout, 5_000)
end
