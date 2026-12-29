defmodule AshA2A.Quarantine.WebProof do
  @moduledoc """
  GAP-03 WebProof hand-off: accepts a verified `WebProofAssertion`
  (`urn:fmam:pack:ash-host:class:WebProofAssertion` in `packs/ash_host.ttl`,
  read-only upstream) produced by the zkTLS / TLSNotary `B = 1` airlock.

  The hand-off carries exactly three keys:

  - `:aod` — the 64-byte `.aod` fossil;
  - `:receipt` — the 144-byte `QuarantineReceipt` in the fixed little-endian
    wire layout of `crates/fmam-abi/src/quarantine.rs`
    (`QuarantineReceipt::SIZE = 144`: validator kind `u8` in `1..=3`, canonical
    `conforms` `u8` in `0..=1`, `op_code u16`, `violation_count u32`,
    `lease_epoch u64`, then four 32-byte hashes: `ontology_hash`,
    `shape_hash`, `raw_json_hash`, `receipt_blake3`);
  - `:seal` — lowercase-hex SHA-256 over `aod <> receipt` produced by `seal/2`
    (the repository digest idiom, `:crypto.hash(:sha256, _)`).

  Admission rules, each refusing with the exact fmam-abi code:

  - both artifacts must be present and byte-exact in length (64 / 144) — a
    missing or wrong-length receipt is `:refused_witness_invalid`
    (`0xE503`);
  - the seal must reproduce over the presented pair — any single-bit tamper of
    the `.aod` or the receipt is `:refused_witness_invalid`;
  - the receipt must decode canonically (validator kind `1..=3`, conforms
    `0..=1`, no zero binding hashes, no `violation_count > 0` alongside
    `conforms == 1`) — violations are `:refused_witness_invalid`;
  - a receipt that itself reports `conforms == 0` (the artifact failed
    quarantine upstream) is a quarantine failure — `:refused_quarantine`
    (`0xE50A`).

  The authenticity of `receipt_blake3` itself is owned by the fmam verifier
  (`fmam_verify`); this gate treats the field as an opaque binding hash, as
  the fmam-abi wire contract does. Nothing here actuates
  (`SELECT != CONSTRUCT != DO`).
  """

  @moduledoc since: "26.11.30"

  @aod_size 64
  @receipt_size 144
  @refusal_statuses %{refused_witness_invalid: 0xE503, refused_quarantine: 0xE50A}
  @seal_format ~r/\A[0-9a-f]{64}\z/
  @validator_kinds %{1 => :shacl, 2 => :shex, 3 => :shacl_and_shex}
  @zero_hash :binary.copy(<<0>>, 32)

  @typedoc "Typed refusal, pinned to the fmam-abi refusal codes."
  @type refusal :: %{
          required(:code) => :refused_witness_invalid | :refused_quarantine,
          required(:status) => 0xE503 | 0xE50A,
          required(:reason) => String.t()
        }

  @typedoc "The WebProof hand-off presented by the zkTLS airlock."
  @type web_proof :: %{
          required(:aod) => binary(),
          required(:receipt) => binary(),
          required(:seal) => String.t()
        }

  @typedoc "A verified WebProofAssertion hand-off."
  @type verified :: %{
          required(:validator_kind) => :shacl | :shex | :shacl_and_shex,
          required(:conforms) => true,
          required(:op_code) => non_neg_integer(),
          required(:violation_count) => 0,
          required(:lease_epoch) => non_neg_integer(),
          required(:ontology_hash) => String.t(),
          required(:shape_hash) => String.t(),
          required(:raw_json_hash) => String.t(),
          required(:receipt_blake3) => String.t(),
          required(:seal) => String.t()
        }

  @doc """
  Produces the boundary seal for a WebProof pair: lowercase-hex SHA-256 over
  `aod <> receipt`. Refuses anything that is not exactly a 64-byte `.aod` plus
  a 144-byte `QuarantineReceipt`.
  """
  @doc since: "26.11.30"
  @spec seal(term(), term()) :: {:ok, String.t()} | {:refused, refusal()}
  def seal(aod, receipt)
      when is_binary(aod) and is_binary(receipt) and byte_size(aod) == @aod_size and
             byte_size(receipt) == @receipt_size do
    {:ok, digest(aod <> receipt)}
  end

  def seal(_aod, _receipt) do
    refuse(
      :refused_witness_invalid,
      "seal/2 requires a 64-byte .aod and a 144-byte QuarantineReceipt"
    )
  end

  @doc """
  Accepts a WebProof hand-off only when both artifacts are byte-exact, the
  seal reproduces, and the receipt verifies canonically with `conforms == 1`.
  Returns `{:ok, verified}` or `{:refused, refusal}`.
  """
  @spec accept(term(), keyword()) :: {:ok, verified()} | {:refused, refusal()}
  def accept(proof, _opts \\ [])

  def accept(%{aod: aod, receipt: receipt, seal: seal} = proof, _opts)
      when map_size(proof) == 3 and is_binary(aod) and is_binary(receipt) and is_binary(seal) do
    cond do
      byte_size(aod) != @aod_size ->
        refuse(:refused_witness_invalid, ".aod must be exactly 64 bytes, got #{byte_size(aod)}")

      byte_size(receipt) != @receipt_size ->
        refuse(
          :refused_witness_invalid,
          "QuarantineReceipt must be exactly 144 bytes, got #{byte_size(receipt)}"
        )

      not Regex.match?(@seal_format, seal) ->
        refuse(:refused_witness_invalid, "seal must be 64 lowercase hex characters")

      not (case digest(aod <> receipt) do
             expected ->
               is_binary(expected) and is_binary(seal) and
                 byte_size(expected) == byte_size(seal) and
                 :crypto.hash_equals(expected, seal)
           end) ->
        refuse(
          :refused_witness_invalid,
          "seal does not reproduce over the presented artifacts (tampered)"
        )

      true ->
        with {:ok, fields} <- decode_receipt(receipt) do
          verify_conformance(fields, seal)
        end
    end
  end

  def accept(_proof, _opts) do
    refuse(
      :refused_witness_invalid,
      "web proof must be a map with exactly :aod, :receipt and :seal"
    )
  end

  # --- receipt decode (fmam-abi little-endian wire layout) -------------------

  defp decode_receipt(
         <<validator_kind, conforms, op_code::little-size(16), violation_count::little-size(32),
           lease_epoch::little-size(64), ontology_hash::binary-size(32),
           shape_hash::binary-size(32), raw_json_hash::binary-size(32),
           receipt_blake3::binary-size(32)>>
       )
       when validator_kind in 1..3 and conforms in 0..1 do
    binding_hashes = [ontology_hash, shape_hash, raw_json_hash, receipt_blake3]

    if @zero_hash in binding_hashes do
      refuse(
        :refused_witness_invalid,
        "receipt carries zero binding hashes and cannot bind the artifact"
      )
    else
      {:ok,
       %{
         validator_kind: Map.fetch!(@validator_kinds, validator_kind),
         conforms: conforms,
         op_code: op_code,
         violation_count: violation_count,
         lease_epoch: lease_epoch,
         ontology_hash: ontology_hash,
         shape_hash: shape_hash,
         raw_json_hash: raw_json_hash,
         receipt_blake3: receipt_blake3
       }}
    end
  end

  defp decode_receipt(_receipt) do
    refuse(
      :refused_witness_invalid,
      "receipt is not a canonical QuarantineReceipt (validator kind or conforms out of range)"
    )
  end

  defp verify_conformance(%{conforms: conforms, violation_count: violation_count} = fields, seal) do
    cond do
      conforms == 0 ->
        refuse(
          :refused_quarantine,
          "receipt reports the artifact failed quarantine (conforms == 0)"
        )

      violation_count != 0 ->
        refuse(
          :refused_witness_invalid,
          "inconsistent receipt: conforms == 1 with #{violation_count} violations"
        )

      true ->
        {:ok,
         %{
           validator_kind: fields.validator_kind,
           conforms: true,
           op_code: fields.op_code,
           violation_count: 0,
           lease_epoch: fields.lease_epoch,
           ontology_hash: Base.encode16(fields.ontology_hash, case: :lower),
           shape_hash: Base.encode16(fields.shape_hash, case: :lower),
           raw_json_hash: Base.encode16(fields.raw_json_hash, case: :lower),
           receipt_blake3: Base.encode16(fields.receipt_blake3, case: :lower),
           seal: seal
         }}
    end
  end

  # --- helpers ---------------------------------------------------------------

  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp refuse(code, reason) do
    {:refused, %{code: code, status: Map.fetch!(@refusal_statuses, code), reason: reason}}
  end
end
