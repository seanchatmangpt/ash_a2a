defmodule AshA2A.Quarantine.WebProofTest do
  use ExUnit.Case, async: true

  alias AshA2A.Quarantine.WebProof

  # --- builders (real fmam-abi little-endian wire bytes) ------------------------

  defp hash32(bytes), do: :crypto.hash(:sha256, bytes)

  defp zero32, do: :binary.copy(<<0>>, 32)

  defp encode_receipt(opts \\ []) do
    validator_kind = Keyword.get(opts, :validator_kind, 3)
    conforms = Keyword.get(opts, :conforms, 1)
    op_code = Keyword.get(opts, :op_code, 0x041F)
    violations = Keyword.get(opts, :violation_count, 0)
    lease = Keyword.get(opts, :lease_epoch, 1_700_000_000_000_000_000)
    onto = Keyword.get(opts, :ontology_hash, hash32("ontology"))
    shape = Keyword.get(opts, :shape_hash, hash32("shape"))
    raw = Keyword.get(opts, :raw_json_hash, hash32("raw web transcript"))
    blake = Keyword.get(opts, :receipt_blake3, hash32("receipt-blake3-binding"))

    <<validator_kind, conforms, op_code::little-size(16), violations::little-size(32),
      lease::little-size(64), onto::binary-size(32), shape::binary-size(32), raw::binary-size(32),
      blake::binary-size(32)>>
  end

  defp build_proof(opts \\ []) do
    aod = Keyword.get(opts, :aod, :crypto.strong_rand_bytes(64))
    receipt = Keyword.get(opts, :receipt, encode_receipt(Keyword.get(opts, :receipt_opts, [])))
    {:ok, seal} = WebProof.seal(aod, receipt)
    proof = %{aod: aod, receipt: receipt, seal: seal}

    case Keyword.fetch(opts, :override) do
      {:ok, overrides} -> {aod, receipt, Map.merge(proof, overrides)}
      :error -> {aod, receipt, proof}
    end
  end

  defp flip_bit_at(bin, index) do
    <<prefix::binary-size(^index), byte, rest::binary>> = bin
    <<prefix::binary, :erlang.bxor(byte, 1), rest::binary>>
  end

  # Direct boundary seal (same digest primitive as WebProof.seal/2); used where
  # seal/2 lawfully refuses non-exact sizes.
  defp pair_seal(aod, receipt) do
    Base.encode16(:crypto.hash(:sha256, aod <> receipt), case: :lower)
  end

  defp assert_refused(result, code, status) do
    assert {:refused, %{code: ^code, status: ^status, reason: reason}} = result
    assert is_binary(reason)
    assert reason != ""
    :ok
  end

  # --- happy path ----------------------------------------------------------------

  test "a byte-exact sealed pair with a conforming receipt is accepted" do
    {_aod, _receipt, proof} = build_proof()

    assert {:ok, verified} = WebProof.accept(proof)
    assert verified.validator_kind == :shacl_and_shex
    assert verified.conforms == true
    assert verified.op_code == 0x041F
    assert verified.violation_count == 0
    assert verified.lease_epoch == 1_700_000_000_000_000_000
    assert verified.ontology_hash == Base.encode16(hash32("ontology"), case: :lower)
    assert verified.shape_hash == Base.encode16(hash32("shape"), case: :lower)
    assert verified.raw_json_hash == Base.encode16(hash32("raw web transcript"), case: :lower)

    assert verified.receipt_blake3 ==
             Base.encode16(hash32("receipt-blake3-binding"), case: :lower)

    assert verified.seal == proof.seal
  end

  test "validator kind decodes per the fmam-abi ValidatorKind tags" do
    for {tag, atom} <- [{1, :shacl}, {2, :shex}] do
      {_aod, _receipt, proof} = build_proof(receipt_opts: [validator_kind: tag])
      assert {:ok, verified} = WebProof.accept(proof)
      assert verified.validator_kind == atom
    end
  end

  test "seal/2 produces the repository digest primitive over aod <> receipt" do
    {aod, receipt, proof} = build_proof()

    assert proof.seal == Base.encode16(:crypto.hash(:sha256, aod <> receipt), case: :lower)
  end

  # --- byte-exactness refusals (0xE503) --------------------------------------------

  test "a wrong-length receipt is refused with 0xE503" do
    {aod, receipt, _proof} = build_proof()

    short = binary_part(receipt, 0, 143)

    assert_refused(
      WebProof.accept(%{aod: aod, receipt: short, seal: pair_seal(aod, short)}),
      :refused_witness_invalid,
      0xE503
    )

    long = receipt <> <<0>>

    assert_refused(
      WebProof.accept(%{aod: aod, receipt: long, seal: pair_seal(aod, long)}),
      :refused_witness_invalid,
      0xE503
    )
  end

  test "a missing receipt is refused with 0xE503" do
    {_aod, _receipt, proof} = build_proof()

    assert_refused(
      WebProof.accept(Map.delete(proof, :receipt)),
      :refused_witness_invalid,
      0xE503
    )
  end

  test "a wrong-length .aod is refused with 0xE503" do
    {aod, _receipt, _proof} = build_proof()
    short_aod = binary_part(aod, 0, 63)
    receipt = encode_receipt()

    assert_refused(
      WebProof.accept(%{aod: short_aod, receipt: receipt, seal: pair_seal(short_aod, receipt)}),
      :refused_witness_invalid,
      0xE503
    )
  end

  test "a tampered .aod (one bit, original seal) is refused with 0xE503" do
    {aod, _receipt, proof} = build_proof()
    tampered_aod = flip_bit_at(aod, 17)

    assert_refused(
      WebProof.accept(%{proof | aod: tampered_aod}),
      :refused_witness_invalid,
      0xE503
    )
  end

  test "a tampered receipt (one bit, original seal) is refused with 0xE503" do
    {_aod, receipt, proof} = build_proof()
    tampered_receipt = flip_bit_at(receipt, 40)

    assert_refused(
      WebProof.accept(%{proof | receipt: tampered_receipt}),
      :refused_witness_invalid,
      0xE503
    )
  end

  test "a seal over a different pair is refused with 0xE503" do
    {_aod1, _receipt1, proof1} = build_proof()
    {_aod2, receipt2, _proof2} = build_proof(receipt_opts: [op_code: 0x0701])

    assert_refused(
      WebProof.accept(%{proof1 | receipt: receipt2}),
      :refused_witness_invalid,
      0xE503
    )
  end

  test "an ill-formed seal and a non-map proof are refused with 0xE503" do
    {_aod, _receipt, proof} = build_proof()

    assert_refused(
      WebProof.accept(Map.put(proof, :seal, "zz-not-hex")),
      :refused_witness_invalid,
      0xE503
    )

    assert_refused(WebProof.accept("not a map"), :refused_witness_invalid, 0xE503)
    assert_refused(WebProof.accept(nil), :refused_witness_invalid, 0xE503)
  end

  # --- receipt canonicality refusals (0xE503) -----------------------------------------

  test "an out-of-range validator kind is refused with 0xE503" do
    for tag <- [0, 4] do
      {aod, receipt, _proof} = build_proof(receipt_opts: [validator_kind: tag])
      {:ok, seal} = WebProof.seal(aod, receipt)

      assert_refused(
        WebProof.accept(%{aod: aod, receipt: receipt, seal: seal}),
        :refused_witness_invalid,
        0xE503
      )
    end
  end

  test "a non-canonical conforms byte is refused with 0xE503" do
    {aod, receipt, _proof} = build_proof(receipt_opts: [conforms: 2])
    {:ok, seal} = WebProof.seal(aod, receipt)

    assert_refused(
      WebProof.accept(%{aod: aod, receipt: receipt, seal: seal}),
      :refused_witness_invalid,
      0xE503
    )
  end

  test "conforms == 1 with violations is refused with 0xE503" do
    {aod, receipt, _proof} = build_proof(receipt_opts: [violation_count: 1])
    {:ok, seal} = WebProof.seal(aod, receipt)

    assert_refused(
      WebProof.accept(%{aod: aod, receipt: receipt, seal: seal}),
      :refused_witness_invalid,
      0xE503
    )
  end

  test "a zeroed binding hash is refused with 0xE503" do
    for field <- [:ontology_hash, :shape_hash, :raw_json_hash, :receipt_blake3] do
      {aod, receipt, _proof} = build_proof(receipt_opts: [{field, zero32()}])
      {:ok, seal} = WebProof.seal(aod, receipt)

      assert_refused(
        WebProof.accept(%{aod: aod, receipt: receipt, seal: seal}),
        :refused_witness_invalid,
        0xE503
      )
    end
  end

  # --- quarantine failure (0xE50A) -------------------------------------------------

  test "a receipt reporting conforms == 0 is refused with 0xE50A" do
    {aod, receipt, _proof} = build_proof(receipt_opts: [conforms: 0])
    {:ok, seal} = WebProof.seal(aod, receipt)

    assert_refused(
      WebProof.accept(%{aod: aod, receipt: receipt, seal: seal}),
      :refused_quarantine,
      0xE50A
    )
  end

  # --- seal/2 guard ------------------------------------------------------------------

  test "seal/2 refuses artifacts that are not byte-exact" do
    assert_refused(
      WebProof.seal(:crypto.strong_rand_bytes(64), "short"),
      :refused_witness_invalid,
      0xE503
    )

    assert_refused(
      WebProof.seal(:crypto.strong_rand_bytes(63), encode_receipt()),
      :refused_witness_invalid,
      0xE503
    )
  end
end
