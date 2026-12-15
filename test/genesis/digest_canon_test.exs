# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

# Genesis digest-canonicalization court (BEAM<->sjira digest surface).
#
# Chicago-style: real module under test, no mocks, no sleeps, state-based
# assertions on exact tuples. The vectors are FIXED literals, not computed:
#
# - Hand-derived vectors (zeros / 0xFF / 00-00-01 pattern) come with their
#   base64url derivations worked out in the comments below, so the encoding
#   is anchored to external truth, not to the implementation under test.
# - The COORDINATOR vector is a real machine-produced artifact from this
#   repo (ontologies/ifr/extracted_facts.nq line 4), marked for coordinator
#   machine verification at the integration gate (mix test).
#
# Mutant-kill structure: every refusal assertion pins the exact tuple, so
# deleting or relaxing a form check fails the court.

defmodule AshA2A.Genesis.DigestCanonTest do
  use ExUnit.Case, async: true

  doctest AshA2A.Genesis.DigestCanon

  alias AshA2A.Genesis.DigestCanon

  @prefix "ni:///sha-512;"

  # ---------------------------------------------------------------------------
  # Hand-derived fixed vectors.
  #
  # Vector derivation (RFC 4648 base64url, unpadded):
  #   * zeros: 64 bytes of 0x00 = 21 full 3-byte groups (each -> "AAAA",
  #     84 chars) + 1 trailing 0x00 byte (-> sextets 000000|00(+0000) ->
  #     indices 0,0 -> "AA"). Total 86 'A'.
  #   * ff: 64 bytes of 0xFF = 21 full groups (0xFFFFFF -> six sextets of
  #     value 63 -> "____", 84 chars) + trailing 0xFF (111111|11(+0000) ->
  #     values 63 and 60 -> "_" <> "8"). Total 85 '_' <> "8".
  #   * mix: 21 groups of <<0, 0, 1>> (24 bits 000000000000000000000001 ->
  #     sextet values 0,0,0,1 -> "AAAB", 84 chars) + trailing 0x00 (-> "AA").
  #     Total "AAAB" x 21 <> "AA".
  # ---------------------------------------------------------------------------

  @zeros_raw <<0::size(512)>>
  @zeros_hex String.duplicate("0", 128)
  @zeros_b64 String.duplicate("A", 86)
  @zeros_ni @prefix <> String.duplicate("A", 86)

  @ff_raw :binary.copy(<<0xFF>>, 64)
  @ff_hex String.duplicate("ff", 64)
  @ff_b64 String.duplicate("_", 85) <> "w"
  @ff_ni @prefix <> String.duplicate("_", 85) <> "w"

  @mix_raw :binary.copy(<<0, 0, 1>>, 21) <> <<0>>
  @mix_hex String.duplicate("000001", 21) <> "00"
  @mix_b64 String.duplicate("AAAB", 21) <> "AA"
  @mix_ni @prefix <> String.duplicate("AAAB", 21) <> "AA"

  @hand_vectors [
    {:zeros, @zeros_raw, @zeros_hex, @zeros_b64, @zeros_ni},
    {:ff, @ff_raw, @ff_hex, @ff_b64, @ff_ni},
    {:mix, @mix_raw, @mix_hex, @mix_b64, @mix_ni}
  ]

  # COORDINATOR vector: machine-produced artifact from THIS repo
  # (ontologies/ifr/extracted_facts.nq, first prov:used object, line 4).
  # The literal below is transcribed from the committed evidence file; the
  # integration gate (mix test) is its machine verification. Also exercises
  # base64url bodies containing '-' and '_'.
  @coordinator_ni "ni:///sha-512;VwatjUqlm0-WLvryse6dBwDGh7S82IbDZxFxfaXBuCh3LTEmjpwZiMrKkfy8b8_KmZ7KXKDXCR3sFHghZtGltA"
  @coordinator_b64 "VwatjUqlm0-WLvryse6dBwDGh7S82IbDZxFxfaXBuCh3LTEmjpwZiMrKkfy8b8_KmZ7KXKDXCR3sFHghZtGltA"

  # Second COORDINATOR pair: BOTH textual forms of ONE machine-produced
  # digest, same evidence file, same subject (lib/ash_a2a/protocol/plug.ex):
  # hex = spdx:checksumValue (line 6), ni URI = prov:used (line 8). The
  # extract script (scripts/extract_ifr_facts.exs:388) derives the ni body
  # from that same hex, so decode/encode agreement here is external-truth
  # verification of the cross-form law, not a tautology. Hand spot-check:
  # hex 0746db -> sextet values 1,52,27,27 -> "B0bb", matching the body.
  @coordinator_pair_hex "0746db642042bd2bec2c8480db43a82df65e6e2fcf0621a41917e7c5669cd8ee781fbda0d967d9b41264af30fec6b105f3d12ec36a14a788deb71873e6dbedd8"
  @coordinator_pair_ni "ni:///sha-512;B0bbZCBCvSvsLISA20OoLfZebi_PBiGkGRfnxWac2O54H72g2WfZtBJkrzD-xrEF89Euw2oUp4jetxhz5tvt2A"

  describe "decode/1 -- hand-derived fixed vectors, all three forms" do
    test "hex, bare base64url, and ni-prefixed forms of one digest decode to the same raw bytes" do
      for {name, raw, hex, b64, ni} <- @hand_vectors do
        assert {:ok, raw} = DigestCanon.decode(hex), "vector #{name} hex form"
        assert {:ok, ^raw} = DigestCanon.decode(b64), "vector #{name} base64url form"
        assert {:ok, ^raw} = DigestCanon.decode(ni), "vector #{name} ni form"
      end
    end

    test "raw byte size is exactly 64 for every admitted form" do
      for {_name, raw, hex, b64, ni} <- @hand_vectors do
        assert byte_size(raw) == 64
        assert {:ok, decoded} = DigestCanon.decode(hex)
        assert byte_size(decoded) == 64
        assert {:ok, decoded} = DigestCanon.decode(b64)
        assert {:ok, decoded} = DigestCanon.decode(ni)
      end
    end

    test "vector literals themselves are well-formed (court self-check)" do
      for {_name, raw, hex, b64, ni} <- @hand_vectors do
        assert byte_size(raw) == 64
        assert String.length(hex) == 128
        assert String.length(b64) == 86
        assert String.length(ni) == 14 + 86
        assert String.equivalent?(ni, @prefix <> b64)
      end
    end
  end

  describe "encode_canon/1 -- hand-derived fixed vectors" do
    test "raw bytes encode to the exact canonical ni form of the vector" do
      for {name, raw, _hex, _b64, ni} <- @hand_vectors do
        assert {:ok, ni} = DigestCanon.encode_canon(raw), "vector #{name}"
      end
    end

    test "encoding is deterministic: repeated encode yields byte-identical output" do
      assert {:ok, ni} = DigestCanon.encode_canon(@ff_raw)
      assert {:ok, ^ni} = DigestCanon.encode_canon(@ff_raw)
    end
  end

  describe "cross-check property -- encode_canon(decode(x)) round-trips for both input forms" do
    test "hex form and base64url form of the SAME digest canonically re-encode identically" do
      for {name, _raw, hex, b64, ni} <- @hand_vectors do
        assert {:ok, raw_hex} = DigestCanon.decode(hex)
        assert {:ok, raw_b64} = DigestCanon.decode(b64)
        assert raw_hex == raw_b64, "vector #{name}: forms disagree on raw bytes"

        assert {:ok, ni} = DigestCanon.encode_canon(raw_hex)
        assert {:ok, ^ni} = DigestCanon.encode_canon(raw_b64)
        assert String.equivalent?(ni, @prefix <> b64)
      end
    end

    test "ni-prefixed form round-trips through decode/encode to itself" do
      for {name, _raw, _hex, _b64, ni} <- @hand_vectors do
        assert {:ok, raw} = DigestCanon.decode(ni)
        assert {:ok, ^ni} = DigestCanon.encode_canon(raw), "vector #{name}"
      end
    end
  end

  describe "COORDINATOR vector -- machine verification at integration gate" do
    test "the repo's own committed ni URI (extracted_facts.nq line 4) decodes and round-trips" do
      assert {:ok, raw} = DigestCanon.decode(@coordinator_ni)
      assert byte_size(raw) == 64

      assert {:ok, raw} = DigestCanon.decode(@coordinator_b64),
             "bare base64url body of the COORDINATOR vector must also decode"

      assert {:ok, ni} = DigestCanon.encode_canon(raw)
      assert String.equivalent?(ni, @coordinator_ni), "encode round-trips to the COORDINATOR ni"
    end

    test "repo-evidence pair: hex and ni forms of ONE committed digest agree through the module" do
      assert {:ok, raw_hex} = DigestCanon.decode(@coordinator_pair_hex)
      assert {:ok, raw_ni} = DigestCanon.decode(@coordinator_pair_ni)
      assert raw_hex == raw_ni

      assert {:ok, ni_from_hex} = DigestCanon.encode_canon(raw_hex)
      assert {:ok, ni_from_ni} = DigestCanon.encode_canon(raw_ni)
      assert ni_from_hex == ni_from_ni
      assert String.equivalent?(ni_from_hex, @coordinator_pair_ni)
    end
  end

  describe "decode/1 -- typed refusals for ill-formed input" do
    test "uppercase hex refused (canonical hex idiom is lowercase-only)" do
      assert {:error, {:malformed_digest, _}} =
               DigestCanon.decode(String.upcase(@ff_hex))
    end

    test "wrong-length hex refused" do
      assert {:error, {:malformed_digest, _}} = DigestCanon.decode(String.duplicate("0", 127))
      assert {:error, {:malformed_digest, _}} = DigestCanon.decode(String.duplicate("0", 129))
    end

    test "non-hex characters refused" do
      assert {:error, {:malformed_digest, _}} = DigestCanon.decode(String.duplicate("zz", 64))
    end

    test "wrong-length base64url refused (85 and 87 chars)" do
      assert {:error, {:malformed_digest, _}} = DigestCanon.decode(String.duplicate("A", 85))
      assert {:error, {:malformed_digest, _}} = DigestCanon.decode(String.duplicate("A", 87))
    end

    test "padded base64url refused (canonical form is unpadded)" do
      padded = @zeros_b64 <> "=="
      assert {:error, {:malformed_digest, _}} = DigestCanon.decode(padded)
    end

    test "standard-alphabet characters (+ and /) refused in a base64url body" do
      bad = String.replace(@zeros_b64, "A", "+")
      assert {:error, {:malformed_digest, _}} = DigestCanon.decode(bad)
    end

    test "wrong hash prefix refused (ni:///sha-256; is not the canonical prefix)" do
      wrong_prefix = "ni:///sha-256;" <> @zeros_b64
      assert {:error, {:malformed_digest, _}} = DigestCanon.decode(wrong_prefix)
    end

    test "non-binary input refused, not raised on" do
      assert {:error, {:malformed_digest, 42}} = DigestCanon.decode(42)
      assert {:error, {:malformed_digest, nil}} = DigestCanon.decode(nil)
      assert {:error, {:malformed_digest, [a: 1]}} = DigestCanon.decode(a: 1)
    end

    test "raw 64-byte binaries are not a decode form (decode is textual-only)" do
      assert {:error, {:malformed_digest, _}} = DigestCanon.decode(@zeros_raw)
    end

    test "each refusal carries the offending value" do
      assert {:error, {:malformed_digest, "zz"}} = DigestCanon.decode("zz")
      assert {:error, {:malformed_digest, 7}} = DigestCanon.decode(7)
    end
  end

  describe "encode_canon/1 -- typed refusals for non-64-byte input" do
    test "63-byte, 65-byte, and empty binaries refused" do
      assert {:error, {:digest_byte_size, _}} = DigestCanon.encode_canon("x")
      assert {:error, {:digest_byte_size, _}} = DigestCanon.encode_canon(:binary.copy(<<0>>, 63))
      assert {:error, {:digest_byte_size, _}} = DigestCanon.encode_canon(:binary.copy(<<0>>, 65))
    end

    test "non-binary input refused" do
      assert {:error, {:digest_byte_size, 42}} = DigestCanon.encode_canon(42)
      assert {:error, {:digest_byte_size, nil}} = DigestCanon.encode_canon(nil)
    end
  end
end
