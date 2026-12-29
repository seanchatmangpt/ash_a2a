# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.ActuatorClient.Remote do
  @behaviour AshA2A.C2.ActuatorClient

  alias AshA2A.C2.Wire

  @profile_cnsa2 0x0014
  @profile_eu_nato_hybrid 0x0015
  @cnsa2_supported_groups [:mlkem1024, :secp384r1]
  @eu_nato_supported_groups [:x25519mlkem768, :mlkem1024, :secp384r1, :secp256r1]
  @tls13_aes256_gcm_ciphers [%{cipher: :aes_256_gcm, key_exchange: :any, mac: :aead, prf: :sha384}]

  @impl true
  def execute(effect, cert, ctx) do
    with {:ok, endpoint} <- endpoint(ctx),
         :ok <- verify_effect_digest(cert.effect_digest, effect.digest),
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

    with {:ok, profile} <- resolve_profile(ctx),
         {:ok, pinned} <- pinned(endpoint, plug?) do
      base =
        ([
           method: :post,
           json: body,
           receive_timeout: Map.get(ctx, :c2_receive_timeout, 5_000)
         ] ++ pinned)
        |> with_tls(profile)

      case Req.request(AshA2A.C2.RemoteOptions.build(base, ctx)) do
        {:ok, response} -> {:ok, %{response | body: json_body(response.body)}}
        {:error, _} -> {:error, :actuator_transport_refused}
      end
    end
  end

  defp with_tls(opts, profile) do
    tls_opts = tls_transport_opts(profile)

    Keyword.update(
      opts,
      :connect_options,
      [transport_opts: tls_opts],
      &Keyword.update(&1, :transport_opts, tls_opts, fn transport_opts ->
        Keyword.merge(transport_opts, tls_opts)
      end)
    )
  end

  defp tls_transport_opts(profile) do
    [
      verify: :verify_peer,
      depth: 4,
      versions: [:"tlsv1.3"],
      supported_groups: supported_groups(profile),
      ciphers: @tls13_aes256_gcm_ciphers
    ]
  end

  defp supported_groups(@profile_cnsa2), do: @cnsa2_supported_groups
  defp supported_groups(@profile_eu_nato_hybrid), do: @eu_nato_supported_groups

  defp resolve_profile(ctx) when is_map(ctx) do
    case {Map.get(ctx, :required_profile), Map.get(ctx, :crypto_profile)} do
      {nil, nil} ->
        {:ok, @profile_cnsa2}

      {required, nil} ->
        normalize_profile(required)

      {nil, crypto} ->
        normalize_profile(crypto)

      {required, crypto} ->
        case {normalize_profile(required), normalize_profile(crypto)} do
          {{:ok, norm}, {:ok, norm}} -> {:ok, norm}
          {{:ok, _}, {:ok, _}} -> {:error, :profile_mismatch}
          _ -> {:error, :c2_tls_config_invalid}
        end
    end
  end

  defp resolve_profile(_), do: {:error, :c2_tls_config_invalid}

  defp normalize_profile(p) when p in [@profile_cnsa2, :"0x0014", :cnsa2_nss, "cnsa2-nss"],
    do: {:ok, @profile_cnsa2}

  defp normalize_profile(p)
       when p in [@profile_eu_nato_hybrid, :"0x0015", :eu_nato_hybrid, "eu-nato-pqc2-hybrid"],
       do: {:ok, @profile_eu_nato_hybrid}

  defp normalize_profile(_), do: {:error, :c2_tls_config_invalid}

  defp verify_effect_digest(cert_digest, effect_digest)
       when is_binary(cert_digest) and is_binary(effect_digest) and
              byte_size(cert_digest) == 135 and byte_size(effect_digest) == 135 do
    if valid_sha512_digest?(cert_digest) and valid_sha512_digest?(effect_digest) and
         :crypto.hash_equals(cert_digest, effect_digest),
       do: :ok,
       else: {:error, :effect_digest_mismatch}
  end

  defp verify_effect_digest(_, _), do: {:error, :effect_digest_mismatch}

  defp valid_sha512_digest?(<<"sha512:", hex::binary-size(128)>>),
    do: Regex.match?(~r/\A[0-9a-f]{128}\z/, hex)

  defp valid_sha512_digest?(_), do: false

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

  defp decode(status, {:error, :malformed_response}) when status in 200..499,
    do: {:error, :malformed_response}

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
