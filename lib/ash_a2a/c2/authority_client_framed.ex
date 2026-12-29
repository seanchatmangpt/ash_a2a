# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.AuthorityClient.Framed do
  @moduledoc """
  Control-plane client for the separate `authority_service` release (docs/reference/c2-wire-interop.md).

  Speaks the service's typed wire: one `<<len::32, json>>` frame per connection over a unix
  socket (`ctx.authority_socket`). Only the `"issue"` op exists. The effect is sent as the
  exact actuator-profile canonical bytes (`AshA2A.C2.ActuatorProfile.effect/2`); the service
  recomputes the digest from those bytes and decides the class from them.

  `ctx` keys: `:authority_socket` (path, required), `:approvals` (wire approvals, default `[]`),
  `:c2_receive_timeout` (ms, default 5000), `:c2_tls` (optional mutual-TLS map, see
  `AshA2A.C2.L07Tls.Transport`; when present the unix socket is never used). The certificate that comes back binds the ACTUATOR
  digest, which the framed actuator client re-derives before sending.
  """
  @behaviour AshA2A.C2.AuthorityClient

  alias AshA2A.C2.{ActuatorProfile, AuthorityResponse, Wire}
  alias AshA2A.C2.L07Tls.Transport

  @max_reply 1_048_576
  @default_profile 0x0014
  @cnsa2_profiles [0x0014, :cnsa2_nss, "cnsa2-nss", "NIST-CNSA-2.0-PQC"]
  @eu_nato_profiles [0x0015, :eu_nato_hybrid, "eu-nato-pqc2-hybrid", "EU-NATO-PQC2-HYBRID"]

  @impl true
  def authorize(request, ctx) do
    with {:ok, path} <- socket(ctx),
         {:ok, profile} <- resolve_profile(ctx),
         :ok <- validate_request_digest(request),
         {:ok, eff} <- ActuatorProfile.effect(request.effect, request.policy_epoch),
         {:ok, body} <-
           Jason.encode(%{
             "op" => "issue",
             "effect" => Base.url_encode64(eff.bytes, padding: false),
             "effect_digest" => eff.digest,
             "audience" => request.audience,
             "generation" => request.generation,
             "approvals" => Map.get(ctx, :approvals, [])
           }),
         {:ok, reply} <- call(path, ctx, body, Map.get(ctx, :c2_receive_timeout, 5_000)) do
      decode(reply, {eff.digest, request, profile})
    end
  end

  defp decode(%{"ok" => true, "certificate" => cert}, {digest, request, profile}) do
    with {:ok, c} <- ActuatorProfile.certificate_from_authority(cert),
         true <- hash_equals?(c.effect_digest, digest) or {:error, :effect_digest_mismatch},
         true <- binds_request?(c, request) or {:error, :certificate_binding_mismatch},
         :ok <- admit_certificate_algs(c, profile) do
      {:ok, AuthorityResponse.admit(c)}
    end
  end

  defp decode(%{"ok" => false, "refusal" => code}, _expected) when is_binary(code),
    do: {:ok, AuthorityResponse.refuse(code)}

  defp decode(_, _), do: {:error, :authority_transport_refused}

  defp binds_request?(cert, request) do
    cert.principal == to_string(request.principal) and
      cert.policy_epoch == request.policy_epoch and
      cert.revocation_epoch == request.revocation_epoch and
      cert.generation == request.generation and
      cert.audience == request.audience
  end

  # With `ctx.c2_tls` set the socket path is ignored and never used as a fallback.
  defp socket(%{c2_tls: _}), do: {:ok, nil}

  defp socket(ctx) do
    case Map.get(ctx, :authority_socket) do
      p when is_binary(p) and p != "" -> {:ok, p}
      _ -> {:error, {:missing_c2_endpoint, :authority_socket}}
    end
  end

  defp call(path, ctx, body, timeout) do
    case Transport.connect(path, ctx, [:binary, packet: :raw, active: false], timeout) do
      {:ok, s} ->
        try do
          exchange_frame(s, body, timeout)
        after
          Transport.close(s)
        end

      {:error, _} ->
        {:error, :authority_transport_refused}
    end
  end

  defp exchange_frame(s, body, timeout) do
    case Transport.send(s, <<byte_size(body)::32, body::binary>>) do
      :ok ->
        recv_reply(s, timeout)

      {:error, _reason} ->
        {:error, :authority_transport_refused}
    end
  end

  defp recv_reply(s, timeout) do
    case Transport.recv(s, 4, timeout) do
      {:ok, <<len::32>>} when len <= @max_reply ->
        recv_json_body(s, len, timeout)

      {:ok, <<_len::32>>} ->
        {:error, :authority_transport_refused}

      {:ok, _unexpected} ->
        {:error, :authority_transport_refused}

      {:error, _reason} ->
        {:error, :authority_transport_refused}
    end
  end

  defp recv_json_body(s, len, timeout) do
    case Transport.recv(s, len, timeout) do
      {:ok, resp} ->
        decode_json_map(resp)

      {:error, _reason} ->
        {:error, :authority_transport_refused}
    end
  end

  defp decode_json_map(resp) when is_binary(resp) do
    case Wire.strict_json(resp) do
      {:ok, %{} = m} -> {:ok, m}
      {:ok, _non_map} -> {:error, :authority_transport_refused}
      {:error, :duplicate_json_key} -> {:error, :duplicate_json_key}
      {:error, :invalid_certificate_wire} -> {:error, :authority_transport_refused}
    end
  end

  defp decode_json_map(_), do: {:error, :authority_transport_refused}

  defp resolve_profile(ctx) when is_map(ctx) do
    case {Map.get(ctx, :required_profile), Map.get(ctx, :crypto_profile)} do
      {nil, nil} ->
        {:ok, @default_profile}

      {req, nil} ->
        normalize_profile(req)

      {nil, cp} ->
        normalize_profile(cp)

      {req, cp} ->
        with {:ok, p1} <- normalize_profile(req),
             {:ok, p2} <- normalize_profile(cp) do
          if p1 == p2,
            do: {:ok, p1},
            else: {:error, {:"0xE820", {:conflicting_crypto_profiles, [req, cp]}}}
        end
    end
  end

  defp resolve_profile(other), do: {:error, {:"0xE820", {:unsupported_crypto_profile, other}}}

  defp normalize_profile(p) when p in @cnsa2_profiles, do: {:ok, 0x0014}
  defp normalize_profile(p) when p in @eu_nato_profiles, do: {:ok, 0x0015}
  defp normalize_profile(p), do: {:error, {:"0xE820", {:unsupported_crypto_profile, p}}}

  defp validate_request_digest(%{effect_digest: req_digest, effect: %{digest: eff_digest}}) do
    if valid_sha512_digest?(req_digest) and hash_equals?(req_digest, eff_digest) do
      :ok
    else
      {:error, :effect_digest_mismatch}
    end
  end

  defp validate_request_digest(_), do: {:error, :effect_digest_mismatch}

  defp valid_sha512_digest?(<<"sha512:", hex::binary-size(128)>>), do: lower_hex?(hex)
  defp valid_sha512_digest?(_), do: false

  defp lower_hex?(<<c, rest::binary>>) when c in ?0..?9 or c in ?a..?f, do: lower_hex?(rest)
  defp lower_hex?(<<>>), do: true
  defp lower_hex?(_), do: false

  defp admit_certificate_algs(%{alg: cert_alg, signatures: sigs}, profile)
       when is_list(sigs) and sigs != [] do
    with :ok <- admit_optional_alg(profile, cert_alg) do
      Enum.reduce_while(sigs, :ok, fn sig, :ok ->
        sig_alg = signature_alg(sig, cert_alg)

        case Sa2aCrypto.Suite.admit(profile, sig_alg, :verify) do
          :ok -> {:cont, :ok}
          {:error, _} = err -> {:halt, err}
        end
      end)
    end
  end

  defp admit_certificate_algs(%{signatures: []}, _profile), do: {:error, :no_signatures}
  defp admit_certificate_algs(_cert, _profile), do: {:error, :malformed_certificate}

  defp admit_optional_alg(_profile, nil), do: :ok
  defp admit_optional_alg(profile, alg), do: Sa2aCrypto.Suite.admit(profile, alg, :verify)

  defp signature_alg(sig, fallback) when is_map(sig) do
    Map.get(sig, :alg) || Map.get(sig, "alg") || fallback
  end

  defp signature_alg(_sig, _fallback), do: nil

  defp hash_equals?(a, b) when is_binary(a) and is_binary(b) and byte_size(a) == byte_size(b),
    do: :crypto.hash_equals(a, b)

  defp hash_equals?(_a, _b), do: false
end
