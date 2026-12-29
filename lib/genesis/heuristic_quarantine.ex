# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Genesis.HeuristicQuarantine do
  @moduledoc """
  Genesis heuristic-output quarantine (`0xE801`, CACP RW-12 / ARD-INV-12).

  Probabilistic/LLM outputs are quarantined until certified: nothing enters
  the admitted surface without a proof, and nothing vanishes without a trace
  (Slot 03 boundary law). One conjunctive law over the pinned `earl_outcome:`
  field:

  1. `:passed` backed by a well-formed `proof_digest:` (`"sha512:"` followed
     by 128 non-zero lowercase hex characters — SHA-512 ABI v2 form,
     matching the `0xE840` pin idiom) admits the output.
  2. Anything else — `:untested`, `:failed`, a missing proof, or a present
     but malformed proof digest — is a typed refusal, `{:error, :"0xE801"}`,
     and the output is HELD in quarantine, never silently dropped.

  Promotion: a quarantined output later presented with a valid proof digest
  admits and leaves quarantine; promotion is idempotent (promote twice =
  a single entry — the registry is a set, never a multiset).

  Purity contract: every function is a pure function of its arguments; no
  process state, no clock, no I/O.
  """

  @moduledoc since: "26.12.13"

  @refusal :"0xE801"
  @sha512_prefix "sha512:"
  @zero_hex_128 String.duplicate("0", 128)
  @hex_128_format ~r/\A[0-9a-f]{128}\z/

  @typedoc "Genesis typed refusal: uncertified heuristic output (RW-12 / ARD-INV-12)."
  @type quarantine_refusal :: {:error, :"0xE801"}

  @typedoc "Malformed-proof refusal carries the offending value as its reason."
  @type malformed_proof_refusal :: {:error, {:"0xE801", {:malformed_proof_digest, term()}}}

  @typedoc """
  The quarantine registry: the set of held outputs. Held outputs are never
  silently dropped — `quarantined/1` surfaces them until promoted.
  """
  @type registry :: MapSet.t(map())

  @doc """
  Certifies one heuristic output against the quarantine law.

  An output with `earl_outcome: :passed` backed by a well-formed
  `"sha512:"`-prefixed 128-char non-zero lowercase-hex `proof_digest:` admits
  (the output itself is returned).
  `:untested`/`:failed`, a missing proof, or a malformed proof digest is
  refused with the exact tuple `{:error, :"0xE801"}` (malformed proofs carry
  the offending value as the reason).

      iex> proof = "sha512:" <> String.duplicate("ab", 64)
      iex> AshA2A.Genesis.HeuristicQuarantine.admit(%{earl_outcome: :passed, proof_digest: proof})
      {:admit, %{earl_outcome: :passed, proof_digest: "sha512:abababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababababab"}}

      iex> AshA2A.Genesis.HeuristicQuarantine.admit(%{earl_outcome: :untested})
      {:error, :"0xE801"}

      iex> AshA2A.Genesis.HeuristicQuarantine.admit(%{earl_outcome: :passed, proof_digest: "ZZ"})
      {:error, {:"0xE801", {:malformed_proof_digest, "ZZ"}}}

  """
  @doc since: "26.12.13"
  @spec admit(map()) :: {:admit, map()} | quarantine_refusal() | malformed_proof_refusal()
  def admit(%{earl_outcome: :passed} = output) do
    case Map.fetch(output, :proof_digest) do
      {:ok, digest} ->
        if valid_digest?(digest),
          do: {:admit, output},
          else: {:error, {:"0xE801", {:malformed_proof_digest, digest}}}

      :error ->
        {:error, @refusal}
    end
  end

  def admit(%{earl_outcome: _outcome}), do: {:error, @refusal}
  def admit(_output), do: {:error, @refusal}

  @doc """
  The empty quarantine registry.
  """
  @doc since: "26.12.13"
  @spec empty() :: registry()
  def empty, do: MapSet.new()

  @doc """
  Records one output into the quarantine registry. An output that refuses is
  HELD (never silently dropped); an output that admits is never held.
  Pure: returns a new registry.
  """
  @doc since: "26.12.13"
  @spec record(registry(), map()) :: registry()
  def record(registry, output) do
    case admit(output) do
      {:admit, _} -> registry
      {:error, _reason} -> MapSet.put(registry, output)
    end
  end

  @doc """
  The held outputs: everything in the registry that the quarantine law still
  refuses. Nothing vanishes without a trace — a held output stays listed
  until it is promoted with a valid proof.
  """
  @doc since: "26.12.13"
  @spec quarantined(registry()) :: [map()]
  def quarantined(registry) do
    registry |> MapSet.to_list() |> Enum.filter(&(elem(admit(&1), 0) != :admit))
  end

  @doc """
  Promotion path: a quarantined output presented with a valid proof digest
  admits and leaves quarantine. The promoted payload is matched against held
  entries on their payload fields (everything except the certification
  fields), so the unproven original leaves quarantine together with its
  certified successor. Idempotent: promoting twice leaves a single entry
  (promote = removal from a set; a second promote is a no-op).

  Refuses with `{:error, :"0xE801"}` when the presented output does not
  admit — promotion without proof is not a path.
  """
  @doc since: "26.12.13"
  @spec promote(registry(), map()) :: {:ok, registry()} | quarantine_refusal()
  def promote(registry, output) do
    case admit(output) do
      {:admit, certified} ->
        payload_keys = certification_keys()

        held? = fn held ->
          Map.drop(held, payload_keys) == Map.drop(certified, payload_keys) or held == certified
        end

        {:ok, registry |> MapSet.reject(held?) |> MapSet.put(certified)}

      {:error, _reason} ->
        {:error, @refusal}
    end
  end

  @doc """
  The typed refusal code for uncertified heuristic output (`0xE801`).
  """
  @spec refusal_code() :: :"0xE801"
  def refusal_code, do: @refusal

  defp certification_keys, do: [:earl_outcome, :proof_digest]

  defp valid_digest?(<<@sha512_prefix, hex::binary-size(128)>>) do
    hex != @zero_hex_128 and Regex.match?(@hex_128_format, hex)
  end

  defp valid_digest?(_digest), do: false
end
