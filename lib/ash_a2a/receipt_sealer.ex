# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ReceiptSealer do
  @moduledoc """
  Adds a digest (and optionally a signature) to a receipt, stored additively at
  `receipt.metadata[:seal]`.

  The digest alg is always labelled honestly: `"blake3"` only when the
  in-process vendored graphlaw engine (`AshA2A.Semantic.GraphLawBridge`) is
  available and returned the value, otherwise `"sha256"` (OTP `:crypto`). No
  `b3sum` shell-out. Opt out of blake3 with `digest_alg: :sha256`.

  The hashed input is the lowercase hex of the deterministic external term
  encoding of the receipt with any prior `:seal` removed (`"input_encoding"`
  is recorded as `"hex"`).

  ## Options

    * `:digest_alg` -- `:auto` (default) or `:sha256`.
    * `:bridge` -- module with `available?/0`-style `available?/1` and
      `blake3_hex/2` (default `AshA2A.Semantic.GraphLawBridge`).
    * `:signer` -- `%{alg: suite_atom, public_key: binary, sign: (binary -> {:ok, sig} | any)}`
      where `alg` is a `AshA2A.C2.CryptoVerifier` suite (e.g. `:ml_dsa_65`). The
      signature over the digest hex is attached only after
      `AshA2A.C2.CryptoVerifier.verify/4` returns `true`; otherwise
      `seal.signature_refused` carries the typed reason.
  """

  alias AshA2A.C2.CryptoVerifier
  alias AshA2A.Receipt

  @default_bridge AshA2A.Semantic.GraphLawBridge

  @spec seal(Receipt.t(), keyword()) :: Receipt.t()
  def seal(%Receipt{} = receipt, opts \\ []) do
    {alg, hex} = digest(receipt, opts)

    base = %{"digest" => hex, "alg" => alg, "input_encoding" => "hex"}
    seal = Map.merge(base, signature_fields(Keyword.get(opts, :signer), hex))

    %{receipt | metadata: Map.put(receipt.metadata || %{}, :seal, seal)}
  end

  @doc "Returns `{alg_label, hex_digest}` for the receipt (any prior seal excluded)."
  @spec digest(Receipt.t(), keyword()) :: {String.t(), String.t()}
  def digest(%Receipt{} = receipt, opts \\ []) do
    input = input(receipt)

    case Keyword.get(opts, :digest_alg, :auto) do
      :sha256 -> sha256(input)
      _auto -> blake3_or_sha256(input, Keyword.get(opts, :bridge, @default_bridge))
    end
  end

  defp input(receipt) do
    metadata = Map.delete(receipt.metadata || %{}, :seal)

    %{receipt | metadata: metadata}
    |> :erlang.term_to_binary([:deterministic])
    |> Base.encode16(case: :lower)
  end

  defp sha256(input), do: {"sha256", :crypto.hash(:sha256, input) |> Base.encode16(case: :lower)}

  defp blake3_or_sha256(input, bridge) do
    with true <- bridge_available?(bridge),
         {:ok, hex} when is_binary(hex) <- safe_blake3(bridge, input) do
      {"blake3", String.downcase(hex)}
    else
      _ -> sha256(input)
    end
  end

  defp bridge_available?(bridge) do
    Code.ensure_loaded?(bridge) and function_exported?(bridge, :available?, 1) and
      bridge.available?([])
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp safe_blake3(bridge, input) do
    bridge.blake3_hex(input, [])
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp signature_fields(nil, _hex), do: %{}

  defp signature_fields(%{alg: alg, public_key: pub, sign: sign}, hex)
       when is_function(sign, 1) and is_binary(pub) do
    with {:ok, sig} when is_binary(sig) <- sign.(hex),
         true <- CryptoVerifier.verify(alg, hex, sig, pub) do
      %{"signature" => %{"alg" => suite_label(alg), "value" => Base.encode64(sig)}}
    else
      {:error, reason} -> %{"signature_refused" => inspect(reason)}
      other -> %{"signature_refused" => inspect(other)}
    end
  rescue
    error -> %{"signature_refused" => inspect(error.__struct__)}
  catch
    kind, _ -> %{"signature_refused" => inspect(kind)}
  end

  defp signature_fields(_other, _hex), do: %{"signature_refused" => "invalid_signer"}

  defp suite_label(alg) do
    case CryptoVerifier.suite_id(alg) do
      nil -> to_string(alg)
      id -> id
    end
  end
end
