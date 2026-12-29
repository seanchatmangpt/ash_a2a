# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ReceiptSealer do
  @moduledoc """
  Adds a digest (and optionally a signature) to a receipt, stored additively at
  `receipt.metadata[:seal]`.

  Defaults to OTP `:crypto` `:sha512` (`"alg" => "sha512"`, `"digest" => "sha512:" <> hex`).
  Legacy callers that explicitly pass `digest_alg: :sha256` receive unprefixed
  64-hex-char SHA-256 (`"alg" => "sha256"`).

  The hashed input is the lowercase hex of the deterministic external term
  encoding of the receipt with any prior `:seal` removed (`"input_encoding"`
  is recorded as `"hex"`).

  ## Options

    * `:digest_alg` -- `:sha512` (default; `:auto` aliases `:sha512`) or `:sha256`.
    * `:signer` -- `%{alg: suite_atom, public_key: binary, sign: (binary -> {:ok, sig} | any)}`
      where `alg` is a `AshA2A.C2.CryptoVerifier` suite (e.g. `:ml_dsa_87`). The
      signature over the digest value is attached only after
      `AshA2A.C2.CryptoVerifier.verify/4` returns `true`; otherwise
      `seal.signature_refused` carries the typed reason.
  """

  alias AshA2A.C2.CryptoVerifier
  alias AshA2A.Receipt

  @spec seal(Receipt.t(), keyword()) :: Receipt.t()
  def seal(%Receipt{} = receipt, opts \\ []) do
    {alg, digest_value} = digest(receipt, opts)

    base = %{"digest" => digest_value, "alg" => alg, "input_encoding" => "hex"}
    seal = Map.merge(base, signature_fields(Keyword.get(opts, :signer), digest_value))

    %{receipt | metadata: Map.put(receipt.metadata || %{}, :seal, seal)}
  end

  @doc "Returns `{alg_label, digest_value}` for the receipt (any prior seal excluded)."
  @spec digest(Receipt.t(), keyword()) :: {String.t(), String.t()}
  def digest(%Receipt{} = receipt, opts \\ []) do
    input = input(receipt)

    case Keyword.get(opts, :digest_alg, :sha512) do
      :sha512 -> sha512(input)
      :auto -> sha512(input)
      :sha256 -> sha256(input)
      other -> raise ArgumentError, "unsupported digest_alg: #{inspect(other)}"
    end
  end

  defp input(receipt) do
    metadata = Map.delete(receipt.metadata || %{}, :seal)

    %{receipt | metadata: metadata}
    |> :erlang.term_to_binary([:deterministic])
    |> Base.encode16(case: :lower)
  end

  defp sha512(input) do
    hex = :crypto.hash(:sha512, input) |> Base.encode16(case: :lower)
    {"sha512", "sha512:" <> hex}
  end

  defp sha256(input), do: {"sha256", :crypto.hash(:sha256, input) |> Base.encode16(case: :lower)}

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
