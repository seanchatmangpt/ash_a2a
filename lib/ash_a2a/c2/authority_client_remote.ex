# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.AuthorityClient.Remote do
  @behaviour AshA2A.C2.AuthorityClient

  alias AshA2A.C2.L07Tls.Transport
  alias AshA2A.C2.{AuthorityResponse, Wire}

  @profile_cnsa2 0x0014
  @profile_eu_nato_hybrid 0x0015

  @impl true
  def authorize(request, ctx) do
    with {:ok, profile} <- resolve_profile(ctx),
         {:ok, endpoint} <- endpoint(ctx, :authority_endpoint),
         {:ok, body} <- Wire.authority_request(request),
         {:ok, response} <- post(endpoint, body, ctx, profile),
         {:ok, result} <- decode(response.status, response.body, request, profile) do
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
  defp post(endpoint, body, ctx, profile) do
    plug? = Keyword.has_key?(AshA2A.C2.RemoteOptions.build([], ctx), :plug)

    with {:ok, pinned} <- pinned(endpoint, plug?) do
      base =
        ([method: :post, json: body, receive_timeout: timeout(ctx)] ++ pinned)
        |> with_profile_tls(profile)

      case Req.request(AshA2A.C2.RemoteOptions.build(base, ctx)) do
        {:ok, response} -> {:ok, %{response | body: json_body(response.body)}}
        {:error, _} -> {:error, :authority_transport_refused}
      end
    end
  end

  defp with_profile_tls(opts, profile) do
    tls_opts = [verify: :verify_peer, depth: 4, versions: [:"tlsv1.3"]] ++ Transport.profile_tls_opts(profile)

    Keyword.update(
      opts,
      :connect_options,
      [transport_opts: tls_opts],
      &Keyword.update(&1, :transport_opts, tls_opts, fn transport_opts ->
        Keyword.merge(transport_opts, tls_opts)
      end)
    )
  end

  defp resolve_profile(ctx) when is_map(ctx) do
    case {Map.get(ctx, :required_profile), Map.get(ctx, :crypto_profile)} do
      {nil, nil} ->
        {:ok, @profile_cnsa2}

      {req, nil} ->
        normalize_profile(req)

      {nil, prof} ->
        normalize_profile(prof)

      {req, prof} ->
        case {normalize_profile(req), normalize_profile(prof)} do
          {{:ok, norm}, {:ok, norm}} -> {:ok, norm}
          {{:ok, _}, {:ok, _}} -> {:error, :profile_mismatch}
          _ -> {:error, :c2_tls_config_invalid}
        end
    end
  end

  defp resolve_profile(_), do: {:error, :c2_tls_config_invalid}

  defp normalize_profile(p) when p in [@profile_cnsa2, :cnsa2_nss, "cnsa2-nss"],
    do: {:ok, @profile_cnsa2}

  defp normalize_profile(p)
       when p in [@profile_eu_nato_hybrid, :eu_nato_hybrid, "eu-nato-pqc2-hybrid"],
       do: {:ok, @profile_eu_nato_hybrid}

  defp normalize_profile(_), do: {:error, :c2_tls_config_invalid}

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
    case Wire.strict_json(body) do
      {:ok, decoded} -> decoded
      {:error, _} -> {:error, :malformed_response}
    end
  end

  defp json_body(body), do: body

  defp decode(status, {:error, :malformed_response}, _request, _profile) when status in 200..499,
    do: {:error, :malformed_response}

  defp decode(status, %{"decision" => "admit", "certificate" => cert}, request, profile)
       when status in 200..299 do
    with {:ok, decoded} <- Wire.decode_certificate(cert),
         :ok <- verify_effect_digest(decoded.effect_digest, request.effect_digest),
         true <- binds_request?(decoded, request) or {:error, :certificate_binding_mismatch},
         :ok <- admit_certificate_algs(decoded, profile) do
      {:ok, AuthorityResponse.admit(decoded)}
    end
  end

  defp decode(status, %{"decision" => "refuse", "reason" => reason}, _request, _profile)
       when status in 200..499,
       do: {:ok, AuthorityResponse.refuse(reason)}

  defp decode(_, _, _, _), do: {:error, :authority_transport_refused}

  defp verify_effect_digest(cert_digest, req_digest) do
    if valid_sha512_digest?(cert_digest) and valid_sha512_digest?(req_digest) and
         :crypto.hash_equals(cert_digest, req_digest) do
      :ok
    else
      {:error, :effect_digest_mismatch}
    end
  end

  defp valid_sha512_digest?(<<"sha512:", hex::binary-size(128)>>) do
    Regex.match?(~r/\A[0-9a-f]{128}\z/, hex)
  end

  defp valid_sha512_digest?(_), do: false

  defp admit_certificate_algs(%{signatures: sigs, alg: cert_alg}, profile)
       when is_list(sigs) and sigs != [] do
    with :ok <- admit_optional_alg(profile, cert_alg) do
      Enum.reduce_while(sigs, :ok, fn
        sig, :ok when is_map(sig) ->
          alg = Map.get(sig, :alg) || Map.get(sig, "alg") || cert_alg

          case Sa2aCrypto.Suite.admit(profile, alg, :verify) do
            :ok -> {:cont, :ok}
            {:error, _} = err -> {:halt, err}
          end

        _other, :ok ->
          {:halt, {:error, :malformed_certificate}}
      end)
    end
  end

  defp admit_certificate_algs(%{signatures: []}, _profile), do: {:error, :no_signatures}
  defp admit_certificate_algs(_, _profile), do: {:error, :malformed_certificate}

  defp admit_optional_alg(_profile, nil), do: :ok
  defp admit_optional_alg(profile, alg), do: Sa2aCrypto.Suite.admit(profile, alg, :verify)

  defp binds_request?(cert, request) do
    cert.principal == to_string(request.principal) and
      cert.policy_epoch == request.policy_epoch and
      cert.revocation_epoch == request.revocation_epoch and
      cert.generation == request.generation and
      cert.audience == request.audience
  end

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
