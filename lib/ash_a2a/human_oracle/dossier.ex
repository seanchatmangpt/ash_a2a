# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.HumanOracle.Dossier do
  @moduledoc """
  RFC-HOR-0001 Wave 2 -- Minimal Proof Dossier projector (768-byte boundary).

  Projects admitted oracle intent into the minimal dossier: a canonical
  JSON-ish ordered encoding (sorted keys, deterministic escaping, zero floats)
  padded into an EXACTLY 768-byte envelope. The boundary law is that the
  envelope byte size MUST be exactly 768: a payload that cannot meet the
  boundary refuses `:dossier_size_not_768`, and any attempt to attach an extra
  attachments list (private vault material) refuses `:dossier_vault_spill`
  before a single vault byte crosses the A2A seam (0xE549 semantics).

  The dossier digest is the canonical `AshA2A.Genesis.DigestCanon` SHA-512
  form: `ni:///sha-512;` + 86-char unpadded Base64url (100 characters total).

  Exact integers only: any floating-point fact refuses as BCR-E012/HOR-E
  class. Purity contract: every function is a pure function of its arguments;
  no process state, no clock, no I/O. Directly court-testable.
  """

  @moduledoc since: "26.12.15"

  alias AshA2A.Genesis.DigestCanon

  @dossier_bytes 768
  @header_magic "HOR-DOSSIER-V1|"
  # 15-byte magic + 4-byte big-endian payload length
  @header_bytes 19
  @max_payload_bytes @dossier_bytes - @header_bytes

  @typedoc "A projected minimal dossier with its exact 768-byte envelope."
  @type dossier :: %{
          required(:dossier) => map(),
          required(:canonical_encoding) => binary(),
          required(:envelope) => binary(),
          required(:dossier_digest) => DigestCanon.ni_digest(),
          required(:byte_length) => 768
        }

  @doc """
  Projects admitted-intent facts into the minimal 768-byte dossier envelope.

  Returns `{:ok, dossier}` with `byte_length: 768` and an `ni:///sha-512;`
  canonical digest, or a typed refusal:

    * `{:error, :dossier_vault_spill}` -- an attachments list (atom or string
      key in the facts, or `opts[:attachments]`) attempts to cross the seam.
    * `{:error, %{code: :bcr_e012, field: field, reason: :float_forbidden}}` --
      a floating-point fact anywhere in the projection.
    * `{:error, {:canonical_type_forbidden, value}}` --
      a value outside the canonical encoding grammar.
    * `{:error, :dossier_size_not_768}` -- `opts[:byte_size]` demands any
      boundary other than 768, or the canonical payload cannot fit inside it.

      iex> facts = %{entity_lei: "5493001KJTIIGC8Y1R12", statute_oid: "urn:oid:2.999", amount_minor_units: 25_000_000, clearance_rank: 1}
      iex> {:ok, dossier} = AshA2A.HumanOracle.Dossier.project(facts)
      iex> {dossier.byte_length, byte_size(dossier.envelope)}
      {768, 768}
      iex> byte_size(dossier.dossier_digest)
      100

  The projection is deterministic: the same facts always yield the same
  envelope bytes and the same digest.

      iex> AshA2A.HumanOracle.Dossier.project(%{entity_lei: "L", attachments: ["private_ledger.csv"]})
      {:error, :dossier_vault_spill}

      iex> {:error, refusal} = AshA2A.HumanOracle.Dossier.project(%{entity_lei: "L", amount_minor_units: 25_000_000.0})
      iex> {refusal.code, refusal.field, refusal.reason}
      {:bcr_e012, :amount_minor_units, :float_forbidden}

      iex> AshA2A.HumanOracle.Dossier.project(%{entity_lei: "L"}, byte_size: 767)
      {:error, :dossier_size_not_768}

  """
  @doc since: "26.12.15"
  @spec project(map(), keyword()) :: {:ok, dossier()} | {:error, term()}
  def project(facts, opts \\ [])

  def project(facts, opts) when is_map(facts) and is_list(opts) do
    boundary = Keyword.get(opts, :byte_size, @dossier_bytes)

    cond do
      vault_spill?(facts, opts) ->
        {:error, :dossier_vault_spill}

      true ->
        with :ok <- demand_boundary(boundary),
             :ok <- check_floats(facts),
             {:ok, normalized} <- normalize_keys(facts),
             {:ok, payload} <- canonical_encode(normalized) do
          seal(normalized, payload)
        end
    end
  end

  def project(_facts, _opts), do: {:error, :dossier_size_not_768}

  defp demand_boundary(768), do: :ok
  defp demand_boundary(_other), do: {:error, :dossier_size_not_768}

  defp seal(normalized, payload) do
    if byte_size(payload) > @max_payload_bytes do
      {:error, :dossier_size_not_768}
    else
      header = <<@header_magic::binary, byte_size(payload)::unsigned-big-32>>
      pad = :binary.copy(<<0>>, @max_payload_bytes - byte_size(payload))
      envelope = header <> payload <> pad

      {:ok, ni} = DigestCanon.encode_canon(:crypto.hash(:sha512, envelope))

      {:ok,
       %{
         dossier: normalized,
         canonical_encoding: payload,
         envelope: envelope,
         dossier_digest: ni,
         byte_length: @dossier_bytes
       }}
    end
  end

  defp vault_spill?(facts, opts) do
    vault_key?(facts, :attachments) or vault_key?(facts, "attachments") or
      Keyword.has_key?(opts, :attachments)
  end

  defp vault_key?(facts, key), do: Map.has_key?(facts, key)

  defp check_floats(facts) do
    facts
    |> Enum.find_value(fn {key, value} -> first_float(value, key) end)
    |> case do
      nil -> :ok
      field -> {:error, %{code: :bcr_e012, field: field, reason: :float_forbidden}}
    end
  end

  defp first_float(value, key) when is_float(value), do: key
  defp first_float(value, key) when is_list(value), do: Enum.find_value(value, &first_float(&1, key))

  defp first_float(value, _key) when is_map(value) do
    Enum.find_value(value, fn {k, v} -> first_float(v, k) end)
  end

  defp first_float(_value, _key), do: nil

  defp normalize_keys(facts) do
    pairs =
      Enum.map(facts, fn
        {key, value} when is_atom(key) and not is_boolean(key) -> {:ok, Atom.to_string(key), value}
        {key, value} when is_binary(key) -> {:ok, key, value}
        {key, _value} -> {:error, {:canonical_key_type_forbidden, key}}
      end)

    if error = Enum.find(pairs, &match?({:error, _}, &1)) do
      error
    else
      {:ok, Map.new(pairs, fn {:ok, k, v} -> {k, v} end)}
    end
  end

  # Canonical JSON-ish ordered encoding: keys sorted, strings escaped,
  # integers exact, no floats, deterministic byte-for-byte output.
  defp canonical_encode(facts) do
    entries =
      facts
      |> Enum.sort_by(fn {k, _v} -> k end)
      |> Enum.map(fn {k, v} ->
        case encode_value(v) do
          {:ok, encoded} -> {:ok, ["\"", escape_key(k), "\":", encoded]}
          {:error, reason} -> {:error, reason}
        end
      end)

    if Enum.any?(entries, &match?({:error, _}, &1)) do
      {:error, refusal} = Enum.find(entries, &match?({:error, _}, &1))
      {:error, refusal}
    else
      body = Enum.map(entries, fn {:ok, enc} -> enc end)
      {:ok, IO.iodata_to_binary(["{", Enum.intersperse(body, ","), "}"])}
    end
  end

  defp encode_value(value) when is_binary(value) do
    if String.valid?(value),
      do: {:ok, ["\"", escape(value), "\""]},
      else: {:error, {:canonical_type_forbidden, value}}
  end

  defp encode_value(value) when is_integer(value), do: {:ok, Integer.to_string(value)}
  defp encode_value(nil), do: {:ok, "null"}
  defp encode_value(true), do: {:ok, "true"}
  defp encode_value(false), do: {:ok, "false"}

  defp encode_value(value) when is_list(value) do
    encoded = Enum.map(value, &encode_value/1)

    if Enum.any?(encoded, &match?({:error, _}, &1)) do
      {:error, reason} = Enum.find(encoded, &match?({:error, _}, &1))
      {:error, reason}
    else
      {:ok, ["[", encoded |> Enum.map(fn {:ok, e} -> e end) |> Enum.intersperse(","), "]"]}
    end
  end

  defp encode_value(value) when is_map(value) do
    normalized = normalize_keys(value)

    case normalized do
      {:ok, map} ->
        entries =
          map
          |> Enum.sort_by(fn {k, _v} -> k end)
          |> Enum.map(fn {k, v} ->
            case encode_value(v) do
              {:ok, encoded} -> {:ok, ["\"", escape_key(k), "\":", encoded]}
              {:error, reason} -> {:error, reason}
            end
          end)

        if Enum.any?(entries, &match?({:error, _}, &1)) do
          {:error, reason} = Enum.find(entries, &match?({:error, _}, &1))
          {:error, reason}
        else
          body = Enum.map(entries, fn {:ok, e} -> e end)
          {:ok, ["{", Enum.intersperse(body, ","), "}"]}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp encode_value(value), do: {:error, {:canonical_type_forbidden, value}}

  defp escape_key(key), do: escape(key)

  defp escape(value) do
    value
    |> String.graphemes()
    |> Enum.map(&escape_grapheme/1)
    |> IO.iodata_to_binary()
  end

  defp escape_grapheme("\""), do: "\\\""
  defp escape_grapheme("\\"), do: "\\\\"
  defp escape_grapheme("\n"), do: "\\n"
  defp escape_grapheme("\r"), do: "\\r"
  defp escape_grapheme("\t"), do: "\\t"

  defp escape_grapheme(<<cp::utf8>> = _g) when cp < 0x20 do
    "\\u" <> String.pad_leading(Integer.to_string(cp, 16), 4, "0")
  end

  defp escape_grapheme(g), do: g
end
