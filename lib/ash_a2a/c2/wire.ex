# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.Wire do
  @moduledoc false

  alias AshA2A.C2.{AuthorityRequest, Certificate, PreparedEffect}

  def effect(%PreparedEffect{} = effect), do: PreparedEffect.portable_view(effect)

  def authority_request(%AuthorityRequest{} = request) do
    with {:ok, effect} <- effect(request.effect) do
      {:ok,
       %{
         "effect" => effect,
         "effect_digest" => request.effect_digest,
         "principal" => to_string(request.principal),
         "policy_epoch" => request.policy_epoch,
         "revocation_epoch" => request.revocation_epoch,
         "generation" => request.generation,
         "audience" => request.audience
       }}
    end
  end

  def certificate(%Certificate{} = cert) do
    %{
      "version" => cert.version,
      "effect_digest" => cert.effect_digest,
      "principal" => to_string(cert.principal),
      "policy_epoch" => cert.policy_epoch,
      "revocation_epoch" => cert.revocation_epoch,
      "generation" => cert.generation,
      "nonce" => cert.nonce,
      "not_before_ms" => cert.not_before_ms,
      "expires_at_ms" => cert.expires_at_ms,
      "audience" => cert.audience,
      "threshold" => cert.threshold,
      "signatures" => Enum.map(cert.signatures, &wire_signature/1)
    }
    |> put_optional("alg", cert.alg)
    |> put_optional("kid", cert.kid)
  end

  # Signature entries carry raw bytes in-process; JSON carries base64url. An entry without
  # a `signature` binary (opaque external evidence) passes through unchanged.
  defp wire_signature(%{} = entry) do
    entry
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
    |> case do
      %{"signature" => raw} = m when is_binary(raw) ->
        %{m | "signature" => Base.url_encode64(raw, padding: false)}

      m ->
        m
    end
  end

  defp wire_signature(other), do: other

  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)

  defp decode_signature(%{"signature" => b64} = m) when is_binary(b64) and b64 != "" do
    with {:ok, raw} <- Base.url_decode64(b64, padding: false),
         true <-
           byte_size(raw) > 0 and
             Base.url_encode64(raw, padding: false) == b64 and
             optional_binary?(m["signer"]) and
             optional_binary?(m["kid"]) and
             optional_binary?(m["alg"]) and
             optional_binary?(m["nonce"]) do
      {:ok,
       %{
         signer: m["signer"] || m["kid"],
         kid: m["kid"],
         alg: m["alg"],
         nonce: m["nonce"],
         signature: raw
       }}
    else
      :error -> :error
      false -> :error
    end
  end

  defp decode_signature(_), do: :error

  @doc """
  Decode certificate wire bytes with a strict JSON reader: a duplicate object key at any depth is
  `{:error, :duplicate_json_key}` (a parser that keeps the last or first duplicate would let two
  verifiers read different certificates from one byte string).
  """
  def decode_certificate(json) when is_binary(json) do
    case strict_json(json) do
      {:ok, %{} = wire} -> decode_certificate(wire)
      {:ok, _} -> {:error, :invalid_certificate_wire}
      {:error, _} = error -> error
    end
  end

  def decode_certificate(%{} = wire) do
    with {:fields,
          %{
            "version" => version,
            "effect_digest" => effect_digest,
            "principal" => principal,
            "policy_epoch" => policy_epoch,
            "revocation_epoch" => revocation_epoch,
            "generation" => generation,
            "nonce" => nonce,
            "not_before_ms" => not_before_ms,
            "expires_at_ms" => expires_at_ms,
            "audience" => audience,
            "threshold" => threshold,
            "signatures" => sigs
          }} <- {:fields, wire},
         {:types, true} <-
           {:types,
            pos_int?(version) and
              non_neg_int?(policy_epoch) and
              non_neg_int?(revocation_epoch) and
              non_neg_int?(generation) and
              non_neg_int?(not_before_ms) and
              pos_int?(expires_at_ms) and
              not_before_ms < expires_at_ms and
              pos_int?(threshold) and
              non_empty_binary?(effect_digest) and
              non_empty_binary?(principal) and
              non_empty_binary?(nonce) and
              non_empty_binary?(audience) and
              optional_binary?(wire["alg"]) and
              optional_binary?(wire["kid"]) and
              is_list(sigs) and sigs != []},
         {:ok, decoded} <- decode_signatures(sigs) do
      {:ok,
       struct!(Certificate, %{
         version: version,
         effect_digest: effect_digest,
         principal: principal,
         policy_epoch: policy_epoch,
         revocation_epoch: revocation_epoch,
         generation: generation,
         nonce: nonce,
         not_before_ms: not_before_ms,
         expires_at_ms: expires_at_ms,
         audience: audience,
         threshold: threshold,
         signatures: decoded,
         alg: wire["alg"],
         kid: wire["kid"]
       })}
    else
      {:fields, _bad} -> {:error, :invalid_certificate_wire}
      {:types, false} -> {:error, :invalid_certificate_wire}
      :error -> {:error, :invalid_certificate_wire}
      {:error, _reason} -> {:error, :invalid_certificate_wire}
    end
  end

  def decode_certificate(_), do: {:error, :invalid_certificate_wire}

  defp pos_int?(v), do: is_integer(v) and v > 0
  defp non_neg_int?(v), do: is_integer(v) and v >= 0
  defp non_empty_binary?(v), do: is_binary(v) and byte_size(v) > 0
  defp optional_binary?(v), do: is_nil(v) or non_empty_binary?(v)

  @doc false
  @spec strict_json(binary()) ::
          {:ok, term()} | {:error, :duplicate_json_key | :invalid_certificate_wire}
  def strict_json(json) when is_binary(json) do
    decoders = %{object_finish: &finish_object/2}

    try do
      case :json.decode(json, :ok, decoders) do
        {value, :ok, rest} ->
          if json_ws_only?(rest), do: {:ok, value}, else: {:error, :invalid_certificate_wire}
      end
    catch
      {:duplicate_json_key, _key} -> {:error, :duplicate_json_key}
      _, _ -> {:error, :invalid_certificate_wire}
    end
  end

  # RFC 8259 insignificant whitespace: space, tab, LF, CR only (never Unicode whitespace).
  defp json_ws_only?(<<>>), do: true
  defp json_ws_only?(<<c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r], do: json_ws_only?(rest)
  defp json_ws_only?(_), do: false

  defp finish_object(pairs, acc) do
    map =
      Enum.reduce(pairs, %{}, fn {k, v}, m ->
        if Map.has_key?(m, k), do: throw({:duplicate_json_key, k}), else: Map.put(m, k, v)
      end)

    {map, acc}
  end

  defp decode_signatures(sigs) do
    Enum.reduce_while(sigs, {:ok, []}, fn s, {:ok, acc} ->
      case decode_signature(s) do
        {:ok, d} -> {:cont, {:ok, [d | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      :error -> :error
    end
  end
end
