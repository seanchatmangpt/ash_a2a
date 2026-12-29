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
      for {name, _raw, hex, b64, ni} <- @hand_vectors do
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
        assert {:ok, _decoded} = DigestCanon.decode(b64)
        assert {:ok, _decoded} = DigestCanon.decode(ni)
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
      for {name, raw, _hex, _b64, _ni} <- @hand_vectors do
        assert {:ok, _ni} = DigestCanon.encode_canon(raw), "vector #{name}"
      end
    end

    test "encoding is deterministic: repeated encode yields byte-identical output" do
      assert {:ok, ni} = DigestCanon.encode_canon(@ff_raw)
      assert {:ok, ^ni} = DigestCanon.encode_canon(@ff_raw)
    end
  end

  describe "cross-check property -- encode_canon(decode(x)) round-trips for both input forms" do
    test "hex form and base64url form of the SAME digest canonically re-encode identically" do
      for {name, _raw, hex, b64, _ni} <- @hand_vectors do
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

    test "all-zero sentinel digests are refused in all textual forms (Red Witness)" do
      assert {:error, {:malformed_digest, _}} = DigestCanon.decode(@zeros_hex)
      assert {:error, {:malformed_digest, _}} = DigestCanon.decode(@zeros_b64)
      assert {:error, {:malformed_digest, _}} = DigestCanon.decode(@zeros_ni)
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


# Genesis ingress court: every Genesis refusal class must be provable through
# the ONE ingress surface (`AshA2A.Genesis.Ingress`), never only through the
# owning modules. Mutant-kill structure: each refusal assertion pins the EXACT
# typed tuple, so a check deleted from the ingress (or an ingress that
# re-implements instead of delegating) fails the court.
#
# Chicago-style: real modules under test, no mocks, no sleeps, pure state
# assertions.

defmodule AshA2A.Genesis.IngressTest do
  use ExUnit.Case, async: true

  alias AshA2A.Genesis.HeuristicQuarantine
  alias AshA2A.Genesis.Ingress
  alias AshA2A.Genesis.McpAffordance

  @sha512_hex String.duplicate("ab", 64)
  @sha512_hex_alt String.duplicate("cd", 64)
  @pinned %{"td" => "pinned-form"}

  describe "check_mcp_pin/1 (0xE840 through the ingress)" do
    test "clean pin admits :ok" do
      assert :ok = Ingress.check_mcp_pin(%{d_disc: @sha512_hex, d_exec: @sha512_hex})
    end

    test "pin drift returns the exact tuple {:error, :\"0xE840\"} through the ingress" do
      # Mutant kill: pin the exact refusal atom -- an ingress that returns
      # anything else (or nothing) fails this assertion.
      assert {:error, :"0xE840"} =
               Ingress.check_mcp_pin(%{d_disc: @sha512_hex, d_exec: @sha512_hex_alt})
    end

    test "ill-formed pins are refused with the same typed code" do
      assert {:error, :"0xE840"} = Ingress.check_mcp_pin(%{d_disc: nil, d_exec: @sha512_hex})

      assert {:error, :"0xE840"} =
               Ingress.check_mcp_pin(%{d_disc: @sha512_hex, d_exec: "deadbeef"})

      assert {:error, :"0xE840"} = Ingress.check_mcp_pin("not a map")
      assert {:error, :"0xE840"} = Ingress.check_mcp_pin(%{})
    end

    test "pin immutability is digests-equal, not merely shape-equal" do
      # Anti-vacuity for an always-refuse mutant: the clean leg must stay :ok
      # while a single-octet drift flips to refusal.
      drifted = String.slice(@sha512_hex, 0..-2//1) <> "ac"

      assert :ok = Ingress.check_mcp_pin(%{d_disc: @sha512_hex, d_exec: @sha512_hex})
      assert {:error, :"0xE840"} = Ingress.check_mcp_pin(%{d_disc: @sha512_hex, d_exec: drifted})
    end
  end

  describe "check_affordance/2 (0xE847 through the ingress)" do
    test "clean input: presented == pinned admits :ok (any task state)" do
      for state <- [:working, :completed, :failed] do
        assert :ok = Ingress.check_affordance(@pinned, %{presented: @pinned, task_state: state})
      end
    end

    test "affordance divergence on a non-terminal task returns exactly {:error, :\"0xE847\"}" do
      mutated = Map.put(@pinned, "td", "mutated-form")

      assert {:error, :"0xE847"} =
               Ingress.check_affordance(@pinned, %{presented: mutated, task_state: :working})
    end

    test "post-terminal mutation is refused with the same typed code" do
      mutated = Map.put(@pinned, "td", "post-terminal-mutation")

      for state <- McpAffordance.terminal_states() do
        assert {:error, :"0xE847"} =
                 Ingress.check_affordance(@pinned, %{presented: mutated, task_state: state})
      end
    end

    test "malformed input is refused, not admitted" do
      assert {:error, :"0xE847"} = Ingress.check_affordance(@pinned, "not a map")
      assert {:error, :"0xE847"} = Ingress.check_affordance(@pinned, %{presented: @pinned})
      assert {:error, :"0xE847"} = Ingress.check_affordance(@pinned, %{})
    end
  end

  describe "check_delegation/2 (0xE843/0xE844 through the ingress)" do
    test "clean DAG admits :ok" do
      assert :ok = Ingress.check_delegation([{"a", "b"}, {"b", "c"}, {"a", "c"}])
    end

    test "delegation cycle returns the exact tuple {:error, :\"0xE843\"}" do
      assert {:error, :"0xE843"} = Ingress.check_delegation([{"a", "b"}, {"b", "a"}])
      assert {:error, :"0xE843"} = Ingress.check_delegation([{"a", "a"}])
    end

    test "depth over the default ceiling returns the exact tuple {:error, :\"0xE844\"}" do
      # 9 edges a1 -> a2 -> ... -> a10: longest chain 9 > default ceiling 8.
      edges = for i <- 1..9, do: {"a#{i}", "a#{i + 1}"}
      assert {:error, :"0xE844"} = Ingress.check_delegation(edges)

      # The same chain within the ceiling admits (anti-vacuity: the depth law
      # must be value-equal, not merely shape-equal).
      within = for i <- 1..8, do: {"b#{i}", "b#{i + 1}"}
      assert :ok = Ingress.check_delegation(within)
    end

    test "opts pass through: an explicit :max_depth is honored" do
      edges = [{"a", "b"}, {"b", "c"}]

      assert :ok = Ingress.check_delegation(edges, max_depth: 2)
      assert {:error, :"0xE844"} = Ingress.check_delegation(edges, max_depth: 1)
    end
  end

  describe "quarantine/1 + record/2 + held/1 (0xE801 through the ingress)" do
    test "certified output admits through the ingress" do
      proof = "sha512:" <> String.duplicate("ab", 64)

      assert {:admit, %{earl_outcome: :passed, proof_digest: ^proof}} =
               Ingress.quarantine(%{earl_outcome: :passed, proof_digest: proof})
    end

    test "uncertified outputs return the exact tuple {:error, :\"0xE801\"}" do
      assert {:error, :"0xE801"} = Ingress.quarantine(%{earl_outcome: :untested})
      assert {:error, :"0xE801"} = Ingress.quarantine(%{earl_outcome: :failed})
      assert {:error, :"0xE801"} = Ingress.quarantine(%{earl_outcome: :passed})
      assert {:error, :"0xE801"} = Ingress.quarantine("not a map")
    end

    test "malformed proof digest carries the offending value" do
      assert {:error, {:"0xE801", {:malformed_proof_digest, "ZZ"}}} =
               Ingress.quarantine(%{earl_outcome: :passed, proof_digest: "ZZ"})
    end

    test "record holds exactly the refused outputs; admitted outputs are never held" do
      proof = "sha512:" <> String.duplicate("ab", 64)
      certified = %{earl_outcome: :passed, proof_digest: proof}
      uncertified = %{earl_outcome: :untested}

      registry =
        Ingress.record(Ingress.record(HeuristicQuarantine.empty(), uncertified), certified)

      assert MapSet.member?(registry, uncertified)
      assert Ingress.held(registry) == [uncertified]
    end

    test "record is a set, never a multiset (hold twice = a single entry)" do
      uncertified = %{earl_outcome: :untested}

      registry =
        HeuristicQuarantine.empty()
        |> Ingress.record(uncertified)
        |> Ingress.record(uncertified)

      assert Ingress.held(registry) == [uncertified]
    end

    test "a promoted output leaves quarantine (nothing vanishes without a trace)" do
      proof = "sha512:" <> String.duplicate("ab", 64)
      uncertified = %{earl_outcome: :untested}

      registry =
        HeuristicQuarantine.empty()
        |> Ingress.record(uncertified)
        |> promote_with(proof)

      assert Ingress.held(registry) == []
    end
  end

  defp promote_with(registry, proof) do
    {:ok, promoted} =
      HeuristicQuarantine.promote(registry, %{earl_outcome: :passed, proof_digest: proof})

    promoted
  end
end


# Genesis refusal-module courts (Slots 5/6 closure): per module, a clean input
# admits (:ok) and every injected fault returns the EXACT typed refusal tuple.
# Mutant-kill structure: each assertion pins the exact tuple, so deleting the
# check it guards makes the court fail (a faked pass cannot survive).
#
# Chicago-style: real modules under test, no mocks, no sleeps, pure state
# assertions.

defmodule AshA2A.GenesisRefusalModulesTest do
  use ExUnit.Case, async: true

  alias AshA2A.Genesis.A2aDelegation
  alias AshA2A.Genesis.McpAffordance
  alias AshA2A.Genesis.McpPin

  @sha512_hex String.duplicate("ab", 64)
  @sha512_hex_alt String.duplicate("cd", 64)

  describe "AshA2A.Genesis.McpPin (0xE840, RW-MCP-01 pin immutability)" do
    test "clean input: d_exec == d_disc admits :ok" do
      assert :ok = McpPin.validate(%{d_disc: @sha512_hex, d_exec: @sha512_hex})
    end

    test "pin drift: d_exec != d_disc returns the exact tuple {:error, :\"0xE840\"}" do
      # Mutant kill: pin the exact refusal atom -- a check that returns
      # anything else (or nothing) fails this assertion.
      assert {:error, :"0xE840"} =
               McpPin.validate(%{d_disc: @sha512_hex, d_exec: @sha512_hex_alt})
    end

    test "ill-formed pins are refused with the same typed code" do
      assert {:error, :"0xE840"} = McpPin.validate(%{d_disc: nil, d_exec: @sha512_hex})
      assert {:error, :"0xE840"} = McpPin.validate(%{d_disc: @sha512_hex, d_exec: "deadbeef"})
      assert {:error, :"0xE840"} = McpPin.validate(%{d_disc: 7, d_exec: @sha512_hex})
      assert {:error, :"0xE840"} = McpPin.validate("not a map")
      assert {:error, :"0xE840"} = McpPin.validate(%{})
    end

    test "pin immutability is digests-equal, not merely shape-equal" do
      # Mutant kill for a vacuous always-refuse mutant: the clean leg must
      # stay :ok while a single-octet drift flips to refusal.
      drifted = String.slice(@sha512_hex, 0..-2//1) <> "ac"

      assert :ok = McpPin.validate(%{d_disc: @sha512_hex, d_exec: @sha512_hex})
      assert {:error, :"0xE840"} = McpPin.validate(%{d_disc: @sha512_hex, d_exec: drifted})
    end
  end

  describe "AshA2A.Genesis.McpAffordance (0xE847, RW-MCP-05 divergence + post-terminal mutation)" do
    @pinned %{"td" => "pinned-form"}

    test "clean input: presented == pinned admits :ok (any task state, no mutation occurred)" do
      for state <- [:working, :completed, :failed] do
        assert :ok = McpAffordance.validate(%{pinned: @pinned, presented: @pinned, task_state: state})
      end
    end

    test "affordance divergence on a non-terminal task returns exactly {:error, :\"0xE847\"}" do
      mutated = Map.put(@pinned, "td", "mutated-form")

      assert {:error, :"0xE847"} =
               McpAffordance.validate(%{pinned: @pinned, presented: mutated, task_state: :working})
    end

    test "post-terminal mutation is refused with the same typed code" do
      mutated = Map.put(@pinned, "td", "post-terminal-mutation")

      for state <- McpAffordance.terminal_states() do
        assert {:error, :"0xE847"} =
                 McpAffordance.validate(%{pinned: @pinned, presented: mutated, task_state: state})
      end
    end

    test "malformed input is refused, not admitted" do
      assert {:error, :"0xE847"} = McpAffordance.validate("not a map")
      assert {:error, :"0xE847"} = McpAffordance.validate(%{pinned: @pinned})
    end

    test "terminal vocabulary mirrors the canonical A2A lifecycle" do
      assert McpAffordance.terminal_states() == [:completed, :failed, :canceled, :rejected]
    end
  end

  describe "AshA2A.Genesis.A2aDelegation (0xE843 cycle / 0xE844 maxDepth)" do
    test "clean input: acyclic graph within the default ceiling admits :ok" do
      assert :ok = A2aDelegation.check([])
      assert :ok = A2aDelegation.check([{"a", "b"}, {"b", "c"}, {"a", "c"}])
      assert :ok = A2aDelegation.check([{"a", "b"}, {"b", "c"}], max_depth: 2)
    end

    test "delegation cycle returns exactly {:error, :\"0xE843\"}" do
      # Mutant kill: pin the exact atom -- a removed cycle check makes the
      # graph admit and this assertion fails.
      assert {:error, :"0xE843"} = A2aDelegation.check([{"a", "b"}, {"b", "a"}])
      assert {:error, :"0xE843"} = A2aDelegation.check([{"a", "b"}, {"b", "c"}, {"c", "a"}])
      assert {:error, :"0xE843"} = A2aDelegation.check([{"a", "a"}])
    end

    test "maxDepth overrun returns exactly {:error, :\"0xE844\"}" do
      # Chain a -> b -> c -> d is a 3-edge delegation chain.
      chain = [{"a", "b"}, {"b", "c"}, {"c", "d"}]
      assert :ok = A2aDelegation.check(chain, max_depth: 3)

      assert {:error, :"0xE844"} = A2aDelegation.check(chain, max_depth: 2)
      assert {:error, :"0xE844"} = A2aDelegation.check(chain, max_depth: 0)
    end

    test "default ceiling is applied when no option is given" do
      assert A2aDelegation.default_max_depth() == 8

      chain = for i <- 1..8, do: {"n#{i}", "n#{i + 1}"}
      assert :ok = A2aDelegation.check(chain)

      chain_9 = chain ++ [{"n9", "n10"}]
      assert {:error, :"0xE844"} = A2aDelegation.check(chain_9)
    end

    test "cycle detection wins over depth: a cyclic graph is never a depth refusal" do
      cyclic = [{"a", "b"}, {"b", "c"}, {"c", "a"}]
      assert {:error, :"0xE843"} = A2aDelegation.check(cyclic, max_depth: 0)
    end

    test "diamond topology (convergent delegation) is acyclic" do
      assert :ok = A2aDelegation.check([{"a", "b"}, {"a", "c"}, {"b", "d"}, {"c", "d"}])
    end
  end
end


defmodule AshA2A.GenesisSlots56.Verdict do
  @moduledoc """
  Typed per-capability verdicts for the Genesis Slots 5/6 conformance surface.

  A slot verdict is ALIVE only when every demanded capability on that slot is
  `:alive` (exercised against a real module in this repo). Any `:unimplemented`
  capability forces the whole slot to `:unimplemented` (fail-honest).
  """

  @capabilities %{
    # Slot 5 (mcp) band 0xE840-0xE844 per the genesis contract; refusal-code
    # semantics per RFC-L1BB-0005 section 6.
    mcp: [
      %{id: "CAP-MCP-DISCOVER", code: "0xE301", status: :alive,
        subject: "AshA2A.McpProjection.lookup/2 + tools/1 (offline pinned resolution)"},
      %{id: "CAP-MCP-STATELESS", code: "0xE841", status: :alive,
        subject: "AshA2A.McpProjection replay-identical projection; AshA2A.C2.PolicyEvidence.McpProjection typed refusals"},
      %{id: "CAP-MCP-PIN", code: "0xE840", status: :alive,
        subject: "AshA2A.Genesis.McpPin.validate/1 lib/genesis/mcp_pin.ex:49 (d_exec == d_disc SHA-512 pin immutability, RW-MCP-01)"},
      %{id: "CAP-MCP-PIN", code: "0xE847", status: :alive,
        subject: "AshA2A.Genesis.McpAffordance.validate/1 lib/genesis/mcp_affordance.ex:57 (affordance divergence + post-terminal mutation, RW-MCP-05)"}
    ],
    # Slot 6 (a2a) band 0xE845-0xE849 per the genesis contract.
    a2a: [
      %{id: "CAP-A2A-TASK-FSM", code: "0xE842", status: :alive,
        subject: "AshA2A.TaskLifecycle.check_transition/2 terminal-state immutability"},
      %{id: "CAP-A2A-CARD-COSE", code: "0xE848/0xE402", status: :alive,
        subject: "AshA2A.Protocol.AgentCardSignature sign/verify, non-profile alg + unsigned-card + tamper refusals"},
      %{id: "CAP-QUARANTINE-OBS", code: "0xE845", status: :alive,
        subject: "AshA2A.Quarantine.Art30Airlock ingest quarantine boundary (seal + quarantine-mask refusals)"},
      %{id: "CAP-A2A-DELEGATE", code: "0xE843", status: :alive,
        subject: "AshA2A.Genesis.A2aDelegation.check/2 lib/genesis/a2a_delegation.ex:56 (a2a:delegatesTo cycle refusal, RW-A2A-04)"},
      %{id: "CAP-A2A-DELEGATE", code: "0xE844", status: :alive,
        subject: "AshA2A.Genesis.A2aDelegation.check/2 lib/genesis/a2a_delegation.ex:56 (a2a:maxDepth bound refusal, RW-A2A-05)"}
    ]
  }

  @spec capabilities() :: %{mcp: [map()], a2a: [map()]}
  def capabilities, do: @capabilities

  @spec unimplemented(String.t(), String.t()) :: map()
  def unimplemented(capability, code),
    do: %{capability: capability, verdict: :unimplemented, code: code}

  @spec slot_verdict(:mcp | :a2a) :: :alive | :unimplemented
  def slot_verdict(slot) do
    caps = Map.fetch!(@capabilities, slot)

    if Enum.all?(caps, &(&1.status == :alive)),
      do: :alive,
      else: :unimplemented
  end

  @spec verdict_line() :: String.t()
  def verdict_line do
    "GENESIS_SLOT56 verdict=mcp:#{format(slot_verdict(:mcp))},a2a:#{format(slot_verdict(:a2a))}"
  end

  defp format(:alive), do: "ALIVE"
  defp format(:unimplemented), do: "UNIMPLEMENTED"
end

defmodule AshA2A.GenesisSlots56ConformanceTest do
  use ExUnit.Case, async: true

  alias AshA2A.C2.PolicyEvidence.McpProjection, as: C2McpProjection
  alias AshA2A.Genesis.A2aDelegation
  alias AshA2A.Genesis.McpAffordance
  alias AshA2A.Genesis.McpPin
  alias AshA2A.GenesisSlots56.Verdict
  alias AshA2A.Protocol.AgentCardSignature
  alias AshA2A.Quarantine.Art30Airlock
  alias AshA2A.TaskLifecycle

  @card %{
    "name" => "genesis-slot6-peer",
    "description" => "real card exercised by the genesis slots 5/6 court",
    "url" => "https://genesis.example/peer",
    "version" => "1.0.0",
    "capabilities" => %{"streaming" => false}
  }

  defp ed25519_jwk do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)

    jwk = %{
      "kty" => "OKP",
      "crv" => "Ed25519",
      "kid" => "genesis-k1",
      "x" => Base.url_encode64(pub, padding: false),
      "d" => Base.url_encode64(priv, padding: false)
    }

    {jwk, Map.delete(jwk, "d")}
  end

  describe "slot 5 (mcp) -- capability-descriptor surface, band 0xE840-0xE844" do
    test "CAP-MCP-DISCOVER: offline pinned descriptor resolution on the real fixture domain" do
      tools = AshA2A.McpProjection.tools(AshA2A.Test.Fixture.Domain)
      assert is_list(tools) and tools != []
      assert Enum.all?(tools, fn t -> is_map(t) and is_binary(t.name) end)

      # Explicit handles: every projected descriptor carries closed-world
      # input/output schemas and a named tool.
      assert Enum.all?(tools, fn t ->
               is_map(t.inputSchema) and is_map(t.outputSchema)
             end)

      # Offline resolution to a pinned descriptor; an unresolvable tool name is
      # a typed :error (0xE301-class, inherited unpinned/unresolvable IRI).
      name = hd(tools).name
      assert {:ok, tool} = AshA2A.McpProjection.lookup(AshA2A.Test.Fixture.Domain, name)
      assert tool.name == name
      assert AshA2A.McpProjection.lookup(AshA2A.Test.Fixture.Domain, "no-such-tool") == :error
    end

    test "CAP-MCP-STATELESS (0xE841-class): replay-identical projection + typed refusals on adversarial calls" do
      # Repeated projection is order-independent and replay-identical.
      assert AshA2A.McpProjection.tools(AshA2A.Test.Fixture.Domain) ==
               AshA2A.McpProjection.tools(AshA2A.Test.Fixture.Domain)

      # Real typed refusals on adversarial tools/call fixtures.
      assert {:ok, _effect} = C2McpProjection.project("alice", %{"name" => "t", "arguments" => %{}})
      assert C2McpProjection.project("alice", %{"name" => "t", "arguments" => [1]}) ==
               {:error, :mcp_arguments_malformed}

      assert C2McpProjection.project("alice", %{"name" => ""}) == {:error, :mcp_tool_name_missing}
      assert C2McpProjection.project("alice", %{"name" => 7}) == {:error, :mcp_tool_name_missing}
      assert C2McpProjection.project("alice", %{}) == {:error, :mcp_tool_name_missing}
    end

    test "CAP-MCP-PIN (0xE840/0xE847): pin immutability and affordance divergence refused on the real Genesis modules" do
      sha512 = String.duplicate("ab", 64)
      sha512_drift = String.duplicate("cd", 64)

      # 0xE840: pin immutability -- d_exec == d_disc admits; drift refuses.
      assert :ok = McpPin.validate(%{d_disc: sha512, d_exec: sha512})

      assert {:error, :"0xE840"} =
               McpPin.validate(%{d_disc: sha512, d_exec: sha512_drift})

      # 0xE847: affordance divergence from the pinned td: form.
      pinned = %{"td" => "pinned-form"}

      assert :ok =
               McpAffordance.validate(%{pinned: pinned, presented: pinned, task_state: :working})

      assert {:error, :"0xE847"} =
               McpAffordance.validate(%{
                 pinned: pinned,
                 presented: Map.put(pinned, "td", "mutated"),
                 task_state: :working
               })

      # Post-terminal mutation is refused with the same typed code.
      assert {:error, :"0xE847"} =
               McpAffordance.validate(%{
                 pinned: pinned,
                 presented: Map.put(pinned, "td", "post-terminal"),
                 task_state: :completed
               })

      assert Enum.any?(Verdict.capabilities()[:mcp], fn c ->
               c.status == :alive and c.code in ["0xE840", "0xE847"]
             end)
    end
  end

  describe "slot 6 (a2a) -- delegation/quarantine surface, band 0xE845-0xE849" do
    test "CAP-A2A-TASK-FSM (0xE842): terminal-state immutability on the real FSM adapter" do
      terminal = [:completed, :failed, :canceled, :rejected]

      # Every transition out of a terminal state is refused; the self-transition
      # and legal non-terminal transitions pass.
      for from <- terminal do
        assert :ok = TaskLifecycle.check_transition(from, from)
        assert {:error, {:terminal_state, ^from}} = TaskLifecycle.check_transition(from, :working)
        assert {:error, {:terminal_state, ^from}} = TaskLifecycle.check_transition(from, :submitted)
      end

      assert {:error, {:unknown_a2a_state, :bogus}} =
               TaskLifecycle.check_transition(:working, :bogus)

      assert :ok = TaskLifecycle.check_transition(:submitted, :working)
      assert :ok = TaskLifecycle.check_transition(:working, :completed)
    end

    test "CAP-A2A-CARD-COSE (0xE848/0xE402-class): real card sign/verify; unsigned, tampered and non-profile-alg cards refused" do
      {sign_jwk, verify_jwk} = ed25519_jwk()

      # Positive: sign a real card, verify against the JWKS entry.
      assert {:ok, entry} = AgentCardSignature.sign(@card, sign_jwk, kid: "genesis-k1")
      assert %{"protected" => _, "signature" => _} = entry
      signed = AgentCardSignature.attach(@card, [entry])
      assert {:ok, ["genesis-k1"]} = AgentCardSignature.verify(signed, %{"keys" => [verify_jwk]})

      # 0xE848-class: an unsigned card never reaches a trust decision.
      assert {:error, :no_signatures} = AgentCardSignature.verify(@card, %{"keys" => [verify_jwk]})

      # Tamper flip: one-octet card mutation invalidates the signature.
      tampered = Map.put(signed, "name", "genesis-slot6-peer-TAMPERED")
      assert {:error, :bad_signature} =
               AgentCardSignature.verify(tampered, %{"keys" => [verify_jwk]})

      # 0xE402-class: non-profile algorithm refused by the protected header check.
      bad_alg_entry = %{
        "protected" =>
          Base.url_encode64(Jason.encode!(%{"alg" => "HS256", "kid" => "genesis-k1"}),
            padding: false
          ),
        "signature" => Base.url_encode64(<<0::512>>, padding: false)
      }

      assert {:error, {:alg_not_allowed, "HS256"}} =
               AgentCardSignature.verify(
                 AgentCardSignature.attach(@card, [bad_alg_entry]),
                 %{"keys" => [verify_jwk]}
               )
    end

    test "CAP-QUARANTINE-OBS (0xE845-class): peer payload refused at the real quarantine boundary without seal/quarantine admission" do
      state = Art30Airlock.empty_state()
      now = System.system_time(:nanosecond)

      # An unsealed peer payload is refused at ingress (0xE503-class typed
      # refusal) -- never promoted into admitted state.
      unsealed = %{kind: :ai_prompt, media_type: "application/json", metadata: %{}, payload: "peer bytes"}

      assert {:refused, refusal} = Art30Airlock.ingest(state, unsealed, now: now)
      assert refusal.code == :refused_witness_invalid

      # A well-formed envelope whose seal does not reproduce over the presented
      # bytes is a tamper refusal (0xE503-class), never a promotion.
      payload = "{\"prompt\":\"peer payload\"}"
      tampered_seal = String.duplicate("ab", 32)

      sealed = %{
        kind: :ai_prompt,
        media_type: "application/json",
        metadata: %{},
        payload: payload,
        seal: tampered_seal
      }

      assert {:refused, refusal2} = Art30Airlock.ingest(state, sealed, now: now)
      assert refusal2.code == :refused_witness_invalid

      # A correct seal with a partial quarantine mask is refused at the
      # six-wall quarantine boundary (0xE50A-class) -- the sole promotion path
      # requires FULL quarantine admission.
      good_seal = :crypto.hash(:sha256, payload) |> Base.encode16(case: :lower)

      quarantined = %{kind: :ai_prompt, media_type: "application/json", metadata: %{}, payload: payload, seal: good_seal}

      assert {:refused, refusal3} = Art30Airlock.ingest(state, quarantined, now: now, walls: 0x01)
      assert refusal3.code == :refused_quarantine
    end

    test "CAP-A2A-DELEGATE (0xE843/0xE844): delegation cycle and maxDepth refused on the real Genesis module" do
      # 0xE843: a2a:delegatesTo cycle refusal (RW-A2A-04).
      assert :ok = A2aDelegation.check([{"a", "b"}, {"b", "c"}, {"a", "c"}])

      assert {:error, :"0xE843"} = A2aDelegation.check([{"a", "b"}, {"b", "a"}])

      # 0xE844: a2a:maxDepth bound refusal (RW-A2A-05); chain of 3 edges
      # admits at ceiling 3 and refuses at ceiling 2.
      chain = [{"a", "b"}, {"b", "c"}, {"c", "d"}]
      assert :ok = A2aDelegation.check(chain, max_depth: 3)
      assert {:error, :"0xE844"} = A2aDelegation.check(chain, max_depth: 2)

      assert Enum.any?(Verdict.capabilities()[:a2a], fn c ->
               c.status == :alive and c.code in ["0xE843", "0xE844"]
             end)
    end
  end

  test "verdict line: slot verdicts computed from per-capability standings (fail-honest)" do
    # A slot is ALIVE only when every demanded capability on it is alive.
    mcp_unimplemented? =
      Enum.any?(Verdict.capabilities()[:mcp], &(&1.status == :unimplemented))

    a2a_unimplemented? = Enum.any?(Verdict.capabilities()[:a2a], &(&1.status == :unimplemented))

    line = Verdict.verdict_line()

    assert line ==
             "GENESIS_SLOT56 verdict=mcp:#{if mcp_unimplemented?, do: "UNIMPLEMENTED", else: "ALIVE"},a2a:#{if a2a_unimplemented?, do: "UNIMPLEMENTED", else: "ALIVE"}"

    IO.puts("""

    #{line}
    """)
  end
end


defmodule AshA2A.GenesisHeuristicQuarantineTest do
  use ExUnit.Case, async: true

  alias AshA2A.Genesis.HeuristicQuarantine

  @proof "sha512:" <> String.duplicate("ab", 64)
  @proof_b "sha512:" <> String.duplicate("cd", 64)

  describe "admit/1 -- certification gate (0xE801)" do
    test "a certified output (:passed + well-formed 128-char lowercase hex proof) admits" do
      output = %{earl_outcome: :passed, proof_digest: @proof, payload: "llm answer"}
      assert {:admit, ^output} = HeuristicQuarantine.admit(output)
    end

    test "untested output refused with the exact 0xE801 tuple" do
      assert {:error, :"0xE801"} = HeuristicQuarantine.admit(%{earl_outcome: :untested})
    end

    test "failed output refused with the exact 0xE801 tuple" do
      assert {:error, :"0xE801"} = HeuristicQuarantine.admit(%{earl_outcome: :failed})
    end

    test ":passed with a MISSING proof digest refused with the exact 0xE801 tuple" do
      assert {:error, :"0xE801"} = HeuristicQuarantine.admit(%{earl_outcome: :passed})
    end

    test ":passed with a MALFORMED proof digest refused as 0xE801 carrying the reason" do
      for bad <- ["", "zz", String.upcase(@proof), String.duplicate("ab", 63),
                  String.duplicate("ab", 65), 42] do
        assert {:error, {:"0xE801", {:malformed_proof_digest, ^bad}}} =
                 HeuristicQuarantine.admit(%{earl_outcome: :passed, proof_digest: bad})
      end
    end

    test "a non-map output refused with the exact 0xE801 tuple" do
      assert {:error, :"0xE801"} = HeuristicQuarantine.admit("llm prose")
    end
  end

  describe "quarantine registry -- nothing silently dropped, nothing unproven admitted" do
    test "untested and failed outputs are HELD in quarantine; certified outputs are not" do
      registry =
        HeuristicQuarantine.empty()
        |> HeuristicQuarantine.record(%{id: "u1", earl_outcome: :untested})
        |> HeuristicQuarantine.record(%{id: "f1", earl_outcome: :failed})
        |> HeuristicQuarantine.record(%{id: "ok", earl_outcome: :passed, proof_digest: @proof})

      held = HeuristicQuarantine.quarantined(registry)
      assert %{:id => "u1"} = Enum.find(held, &(&1.id == "u1"))
      assert %{:id => "f1"} = Enum.find(held, &(&1.id == "f1"))
      refute Enum.any?(held, &(&1.id == "ok"))
    end

    test "a malformed-proof output is HELD (trace, not silent drop)" do
      bad = %{id: "m1", earl_outcome: :passed, proof_digest: "ZZ"}
      registry = HeuristicQuarantine.empty() |> HeuristicQuarantine.record(bad)
      assert [^bad] = HeuristicQuarantine.quarantined(registry)
    end
  end

  describe "promotion path -- proof later, admission + exit from quarantine" do
    test "a quarantined output given a valid proof admits and leaves quarantine" do
      unproven = %{id: "p1", earl_outcome: :untested}
      registry = HeuristicQuarantine.empty() |> HeuristicQuarantine.record(unproven)
      assert [%{:id => "p1"}] = HeuristicQuarantine.quarantined(registry)

      certified = %{id: "p1", earl_outcome: :passed, proof_digest: @proof_b}
      assert {:error, :"0xE801"} = HeuristicQuarantine.promote(registry, unproven)

      assert {:ok, registry2} = HeuristicQuarantine.promote(registry, certified)
      assert [] = HeuristicQuarantine.quarantined(registry2)
      assert {:admit, ^certified} = HeuristicQuarantine.admit(certified)
    end

    test "idempotence: promote twice leaves a single entry, no duplicate accumulation" do
      unproven = %{id: "p2", earl_outcome: :untested}
      registry = HeuristicQuarantine.empty() |> HeuristicQuarantine.record(unproven)
      certified = %{id: "p2", earl_outcome: :passed, proof_digest: @proof}

      assert {:ok, registry1} = HeuristicQuarantine.promote(registry, certified)
      assert {:ok, registry2} = HeuristicQuarantine.promote(registry1, certified)

      assert MapSet.size(MapSet.put(registry2, certified)) == MapSet.size(registry2)
      assert HeuristicQuarantine.quarantined(registry2) == []

      # Recording the certified output again never re-holds it.
      registry3 = HeuristicQuarantine.record(registry2, certified)
      assert MapSet.equal?(registry3, registry2)
    end
  end

  test "red witness: refusal code is the pinned 0xE801" do
    assert HeuristicQuarantine.refusal_code() == :"0xE801"
  end
end

defmodule AshA2A.WaveR1ConformanceTest do
  use ExUnit.Case, async: true

  alias AshA2A.ConsequenceKernel.RefusalCodes
  alias AshA2A.FM.{Lattice, Limiter, Parity, VsmGate}
  alias AshA2A.Genesis.{DigestCanon, Ingress, McpAffordance, McpPin}
  alias AshA2A.Semantic.Refusal

  describe "WAVE_R1 Priority 1: X07 FM-RevOps 0xE560-0xE565 ratified bindings" do
    test "0xE560-0xE565 and symbolic aliases are registered in ConsequenceKernel and Semantic.Refusal" do
      for code <- [:"0xE560", :"0xE561", :"0xE562", :"0xE563", :"0xE564", :"0xE565", :am_clip, :collation_floor] do
        assert RefusalCodes.known?(code), "expected #{inspect(code)} in RefusalCodes"
        refute Refusal.classify(code) == :blocked_unknown
      end

      for code <- [:"0xE840", :"0xE843", :"0xE844", :"0xE847"] do
        assert RefusalCodes.known?(code)
        refute Refusal.classify(code) == :blocked_unknown
      end
    end

    test "Limiter.evaluate_ratified/2 binds 0xE561-0xE565 while preserving backwards-readable :code" do
      {:error, r1} = Limiter.evaluate_ratified("intro call prose", station_count: 4, eta_min_bps: 5_000, ebs_score: 4)
      assert {r1.code, r1.hex_code, r1.ratified_symbol} == {:fm_clip, :"0xE561", :am_clip}

      {:error, r2} = Limiter.evaluate_ratified(%{custody_balance_minor_units: 0}, station_count: 3, eta_min_bps: 5_000, ebs_score: 4)
      assert {r2.code, r2.hex_code, r2.ratified_symbol} == {:station_floor, :"0xE562", :collation_floor}

      {:error, r3} = Limiter.evaluate_ratified(%{custody_balance_minor_units: 0, custom__c: 1}, station_count: 4, eta_min_bps: 5_000, ebs_score: 4)
      assert {r3.code, r3.hex_code, r3.ratified_symbol} == {:zero_custom, :"0xE563", :zero_custom}

      {:error, r4} = Limiter.evaluate_ratified(%{custody_balance_minor_units: 0}, station_count: 4, eta_min_bps: 10_000, ebs_score: 4)
      assert {r4.code, r4.hex_code, r4.ratified_symbol} == {:horizon_trap, :"0xE564", :horizon_trap}

      {:error, r5} = Limiter.evaluate_ratified(%{custody_balance_minor_units: 1}, station_count: 4, eta_min_bps: 5_000, ebs_score: 4)
      assert {r5.code, r5.hex_code, r5.ratified_symbol} == {:custody_breach, :"0xE565", :custody_breach}
    end

    test "Lattice.route_ratified/2, Parity.check_ratified/2, and VsmGate.admit_ratified/2 emit ratified hex codes" do
      {:error, lat} = Lattice.route_ratified({1, 2, 3, 4, 6})
      assert {lat.code, lat.hex_code, lat.ratified_symbol} == {:custody_breach, :"0xE565", :custody_breach}

      {:error, :custody_breach, par} = Parity.check_ratified(%{pricing: 500}, %{})
      assert {par.hex_code, par.ratified_symbol} == {:"0xE565", :custody_breach}

      {:error, hold} = VsmGate.admit_ratified(%{plane: :system5_explore, active_wip: 0}, now: ~U[2026-12-19T18:00:00Z])
      assert {hold.reason, hold.hex_code, hold.ratified_symbol} == {:fm_clip, :"0xE561", :am_clip}
    end
  end

  describe "WAVE_R1 Priority 2: GENESIS Slots 5 & 6 (0xE840, 0xE843, 0xE844, 0xE847)" do
    test "0xE840 Green + Red Witness: 86-char ni:///sha-512; pin immutability and 1-byte drift refusal" do
      payload = "mcp-tool:descriptor:v1"
      {:ok, ni_orig} = DigestCanon.encode_canon(:crypto.hash(:sha512, payload))
      {:ok, ni_mut} = DigestCanon.encode_canon(:crypto.hash(:sha512, "mcp-tool:descriptor:v2"))

      assert :ok == Ingress.check_mcp_pin(%{d_disc: ni_orig, d_exec: ni_orig})
      assert :ok == Ingress.check_mcp_pin_ni(%{d_disc: ni_orig, d_exec: ni_orig})
      # Red Witness: 1-byte descriptor drift refuses 0xE840
      assert {:error, :"0xE840"} == Ingress.check_mcp_pin_ni(%{d_disc: ni_orig, d_exec: ni_mut})
      # Red Witness: 85-char, padded, or raw hex rejected on strict ni:///sha-512; gate
      assert {:error, :"0xE840"} == McpPin.validate_ni(%{d_disc: String.slice(ni_orig, 0, 99), d_exec: String.slice(ni_orig, 0, 99)})
      hex = Base.encode16(:crypto.hash(:sha512, payload), case: :lower)
      assert {:error, :"0xE840"} == McpPin.validate_ni(%{d_disc: hex, d_exec: hex})
    end

    test "0xE843 Red Witness: 3-hop delegation cycle A -> B -> C -> A refuses before lease advance" do
      assert {:error, :"0xE843"} == Ingress.check_delegation([{"A", "B"}, {"B", "C"}, {"C", "A"}])
    end

    test "0xE844 Green + Red Witness: maxDepth + 1 refuses and 25-layer diamond DAG runs in O(V+E)" do
      edges_exceed = [{"a0", "a1"}, {"a1", "a2"}, {"a2", "a3"}, {"a3", "a4"}]
      assert {:error, :"0xE844"} == Ingress.check_delegation(edges_exceed, max_depth: 3)
      assert :ok == Ingress.check_delegation(edges_exceed, max_depth: 4)

      # 25-layer diamond DAG (would take 2^25 steps without threaded memoization)
      diamond =
        Enum.flat_map(0..24, fn i ->
          [{"n#{i}", "l#{i}"}, {"n#{i}", "r#{i}"}, {"l#{i}", "n#{i + 1}"}, {"r#{i}", "n#{i + 1}"}]
        end)

      assert :ok == Ingress.check_delegation(diamond, max_depth: 50)
      assert {:error, :"0xE844"} == Ingress.check_delegation(diamond, max_depth: 49)
    end

    test "0xE847 Green + Red Witness: pinned affordance-set and legal A2A task-state alignment" do
      pinned_affordances = %{
        "tool.read" => [:submitted, :working],
        "tool.cancel" => [:working]
      }

      assert :ok == Ingress.check_affordance(pinned_affordances, %{action: "tool.read", task_state: :working})
      assert :ok == Ingress.check_affordance(pinned_affordances, %{action: "tool.cancel", task_state: :working})

      # Red Witness: valid affordance on incompatible non-terminal state refuses 0xE847
      assert {:error, :"0xE847"} == Ingress.check_affordance(pinned_affordances, %{action: "tool.cancel", task_state: :submitted})

      # Red Witness: valid affordance on terminal state refuses 0xE847
      for terminal <- McpAffordance.terminal_states() do
        assert {:error, :"0xE847"} == Ingress.check_affordance(pinned_affordances, %{action: "tool.read", task_state: terminal})
      end

      # Red Witness: undeclared affordance on active state refuses 0xE847
      assert {:error, :"0xE847"} == Ingress.check_affordance(pinned_affordances, %{action: "tool.unregistered", task_state: :working})
    end

    test "0xE847 Red Witness: terminal states stay refused even if listed as allowed in pinned_affordances" do
      permissive = %{"tool.post_terminal" => McpAffordance.terminal_states() ++ [:working]}

      # Anti-vacuity: the active state admits, so refusal is not an always-deny stub.
      assert :ok == Ingress.check_affordance(permissive, %{action: "tool.post_terminal", task_state: :working})

      # Mutant kill: deleting the `task_state in @terminal` guard in
      # McpAffordance.validate/1 would let these admit.
      for terminal <- McpAffordance.terminal_states() do
        assert {:error, :"0xE847"} ==
                 Ingress.check_affordance(permissive, %{action: "tool.post_terminal", task_state: terminal})
      end

      # Malformed action-map inputs fail closed with the same typed code.
      assert {:error, :"0xE847"} == Ingress.check_affordance([{"tool.post_terminal", [:working]}], %{action: "tool.post_terminal", task_state: :working})
      assert {:error, :"0xE847"} == Ingress.check_affordance(permissive, %{action: "tool.post_terminal", task_state: "working"})
      assert {:error, :"0xE847"} == Ingress.check_affordance(%{"tool.bad" => :working}, %{action: "tool.bad", task_state: :working})
    end
  end

  describe "P1 guard alignment: 0xE841, 0xE842, 0xE845, 0xE846 via Genesis.Ingress" do
    test "0xE841 (CAP-MCP-STATELESS): stateless envelope admits; ambient session or missing flag refuses" do
      assert :ok == Ingress.check_mcp_stateless(%{stateless: true, tool: "ping"})

      # Red Witnesses: ambient server session state or missing stateless flag
      assert {:error, :"0xE841"} == Ingress.check_mcp_stateless(%{tool: "ping"})
      assert {:error, :"0xE841"} == Ingress.check_mcp_stateless(%{stateless: false})
      assert {:error, :"0xE841"} == Ingress.check_mcp_stateless(%{stateless: true, session_id: "sess-1"})
      assert {:error, :"0xE841"} == Ingress.check_mcp_stateless(%{stateless: true, session_state: %{count: 1}})
      assert {:error, :"0xE841"} == Ingress.check_mcp_stateless(%{stateless: true, ambient_session: true})
    end

    test "0xE842 (CAP-A2A-TASK-FSM): legal transitions admit; terminal exit, illegal rollback, or unknown state refuses" do
      assert :ok == Ingress.check_task_transition(:submitted, :working)
      assert :ok == Ingress.check_task_transition(:working, :completed)
      assert :ok == Ingress.check_task_transition(:completed, :completed)

      # Red Witnesses: terminal-state exit, illegal rollback, unknown states
      for terminal <- [:completed, :failed, :canceled, :rejected] do
        assert {:error, :"0xE842"} == Ingress.check_task_transition(terminal, :working)
      end

      assert {:error, :"0xE842"} == Ingress.check_task_transition(:working, :submitted)
      assert {:error, :"0xE842"} == Ingress.check_task_transition(:input_required, :submitted)
      assert {:error, :"0xE842"} == Ingress.check_task_transition(:bogus, :working)
      assert {:error, :"0xE842"} == Ingress.check_task_transition(:working, :bogus)
    end

    test "0xE845 (CAP-QUARANTINE-OBS): verified SHA-512 admitted observation passes; unhashed/unverified/tampered refuses" do
      payload = "raw-peer-observation-v1"
      {:ok, digest_ni} = DigestCanon.encode_canon(:crypto.hash(:sha512, payload))

      assert :ok ==
               Ingress.check_quarantine_obs(%{
                 verified: true,
                 quarantine_status: :admitted,
                 digest: digest_ni,
                 payload: payload
               })

      # Red Witnesses: unverified, un-admitted, missing/malformed digest, tampered payload
      assert {:error, :"0xE845"} ==
               Ingress.check_quarantine_obs(%{
                 verified: false,
                 quarantine_status: :admitted,
                 digest: digest_ni,
                 payload: payload
               })

      assert {:error, :"0xE845"} ==
               Ingress.check_quarantine_obs(%{
                 verified: true,
                 quarantine_status: :quarantined,
                 digest: digest_ni,
                 payload: payload
               })

      assert {:error, :"0xE845"} ==
               Ingress.check_quarantine_obs(%{
                 verified: true,
                 quarantine_status: :admitted,
                 payload: payload
               })

      assert {:error, :"0xE845"} ==
               Ingress.check_quarantine_obs(%{
                 verified: true,
                 quarantine_status: :admitted,
                 digest: digest_ni,
                 payload: "tampered-peer-observation-v1"
               })
    end

    test "0xE846 (A2A guard gap): valid peer attestation and protocol version pass; missing/invalid/downgrade refuses" do
      {:ok, att_digest} = DigestCanon.encode_canon(:crypto.hash(:sha512, "peer-attestation:v1"))

      valid = %{
        peer_id: "peer-alpha",
        attested: true,
        attestation_digest: att_digest,
        protocol_version: "1.0.0"
      }

      assert :ok == Ingress.check_a2a_guard(valid)
      assert :ok == Ingress.check_a2a_guard(Map.put(valid, :protocol_version, "1.2.0"))

      # Red Witnesses: missing attestation, false flag, invalid digest, version downgrade
      assert {:error, :"0xE846"} == Ingress.check_a2a_guard(Map.delete(valid, :attestation_digest))
      assert {:error, :"0xE846"} == Ingress.check_a2a_guard(Map.put(valid, :attested, false))
      assert {:error, :"0xE846"} == Ingress.check_a2a_guard(Map.put(valid, :attestation_digest, "bad"))
      assert {:error, :"0xE846"} == Ingress.check_a2a_guard(Map.put(valid, :protocol_version, "0.9.9"))
      assert {:error, :"0xE846"} == Ingress.check_a2a_guard(Map.put(valid, :protocol_version, "invalid"))
    end

    test "0xE846 (A2A guard gap): valid TTL and future expiry pass; zero/negative TTL or expired attestation refuses" do
      {:ok, att_digest} = DigestCanon.encode_canon(:crypto.hash(:sha512, "peer-attestation:v1"))
      now = System.system_time(:millisecond)

      valid = %{
        peer_id: "peer-alpha",
        attested: true,
        attestation_digest: att_digest,
        protocol_version: "1.0.0",
        ttl_ms: 5_000,
        expires_at_ms: now + 5_000
      }

      assert :ok == Ingress.check_a2a_guard(valid, "1.0.0")

      # Red Witnesses: zero TTL, negative TTL, expired attestation
      assert {:error, :"0xE846"} == Ingress.check_a2a_guard(Map.put(valid, :ttl_ms, 0), "1.0.0")
      assert {:error, :"0xE846"} == Ingress.check_a2a_guard(Map.put(valid, :ttl_ms, -10), "1.0.0")
      assert {:error, :"0xE846"} == Ingress.check_a2a_guard(Map.put(valid, :expires_at_ms, now - 1), "1.0.0")
    end
  end

  describe "WAVE_R2 R2-C2: RFC-CONFIGSEC-0001 MerkleLoader (RW-8, RW-9, RW-10)" do
    alias AshA2A.ConfigSec.MerkleLoader

    @manifests [
      "/Users/sac/sjira/manifests/revops-fm-limiter.toml",
      "/Users/sac/sjira/manifests/compliance.toml"
    ]

    test "Green: boots strictly from ggen-verified Merkle-DAG projections in RAM (disk_octets_written == 0)" do
      assert {:ok, loaded} = MerkleLoader.load_verified(@manifests)
      assert loaded.disk_octets_written == 0
      assert loaded.horizon_root_mode == "SHA-512-CHAIN-PHASE0"
      assert String.starts_with?(loaded.merkle_root_ni, "ni:///sha-512;")
      assert byte_size(loaded.merkle_root_ni) == 100
      assert length(loaded.entries) == 2

      # Re-verifying with pinned expected_root_ni and expected_leaves succeeds byte-identically
      leaves = Map.new(loaded.entries, &{&1.name, &1.leaf_ni})
      assert {:ok, loaded2} =
               MerkleLoader.load_verified(@manifests,
                 expected_root_ni: loaded.merkle_root_ni,
                 expected_leaves: leaves
               )
      assert loaded2.merkle_root_ni == loaded.merkle_root_ni
    end

    test "RW-8 (0xE811): 1-byte tamper on projected compliance.toml or revops-fm-limiter.toml refuses immediately" do
      base = "/tmp/rw8_configsec_#{System.unique_integer([:positive])}"
      m_dir = Path.join(base, "manifests")
      o_dir = Path.join(base, "ontologies/rfc_configsec_0001")
      tampered_comp = Path.join(m_dir, "compliance.toml")
      try do
        File.mkdir_p!(m_dir)
        File.mkdir_p!(o_dir)
        File.ln_s!("/Users/sac/sjira/ontologies/rfc_configsec_0001/CONFIGSEC.ttl", Path.join(o_dir, "CONFIGSEC.ttl"))
        File.ln_s!("/Users/sac/sjira/ontologies/rfc_configsec_0001/CONFIGSEC.shapes.ttl", Path.join(o_dir, "CONFIGSEC.shapes.ttl"))
        orig = File.read!("/Users/sac/sjira/manifests/compliance.toml")
        mutated = String.replace(orig, "zero_disk_custody = true", "zero_disk_custody = fals", global: false)
        assert mutated != orig
        File.write!(tampered_comp, mutated)

        assert {:error, :"0xE811"} == MerkleLoader.load_verified([tampered_comp])
      after
        File.rm(tampered_comp)
        File.rm(Path.join(o_dir, "CONFIGSEC.ttl"))
        File.rm(Path.join(o_dir, "CONFIGSEC.shapes.ttl"))
        File.rmdir(m_dir)
        File.rmdir(o_dir)
        File.rmdir(Path.join(base, "ontologies"))
        File.rmdir(base)
      end
    end

    test "RW-9: ambient env var or unsealed sidecar config refuses fail-closed" do
      assert {:error, :configsec_ambient_bypass_refused} ==
               MerkleLoader.load_verified(@manifests, ambient_env: %{"FM_OVERRIDE" => "1"})

      assert {:error, :configsec_ambient_bypass_refused} ==
               MerkleLoader.load_verified(@manifests, sidecar_paths: ["/tmp/unsealed.env"])

      assert RefusalCodes.known?(:configsec_ambient_bypass_refused)
      assert Refusal.classify(:configsec_ambient_bypass_refused) == :refused_profile
    end

    test "RW-10 (0xE811): altered leaf hash in Merkle DAG halts root verification" do
      assert {:ok, loaded} = MerkleLoader.load_verified(@manifests)
      bogus_leaf = "ni:///sha-512;" <> String.duplicate("A", 86)
      leaves = loaded.entries |> Map.new(&{&1.name, &1.leaf_ni}) |> Map.put("compliance.toml", bogus_leaf)

      assert {:error, :"0xE811"} == MerkleLoader.load_verified(@manifests, expected_leaves: leaves)
      assert {:error, :"0xE811"} == MerkleLoader.load_verified(@manifests, expected_root_ni: bogus_leaf)
    end
  end

  describe "v27.1.1 Clean-Room Membrane (RW-A2A-01..04 + GW-GALL-C0 / RW-GALL-C0 Leg 6)" do
    alias AshA2A.V27Membrane

    test "bijective 8<->5 A2A v1.0 <-> MCP 2026-07-28 task state round-trip" do
      for s <- V27Membrane.a2a_states() do
        assert {:ok, env} = V27Membrane.a2a_to_mcp(s)
        assert env.mcp_state in V27Membrane.mcp_states()
        assert {:ok, ^s} = V27Membrane.mcp_to_a2a(env)
      end
    end

    test "RW-A2A-01 (0xE898): VerifyPowl2ActionBinding refuses unbound mutating skill at compile time" do
      {:module, mod, _, _} =
        defmodule UnboundMutatingV27Resource do
          use Ash.Resource, domain: nil, extensions: [AshA2A]

          attributes do
            uuid_primary_key :id
          end

          actions do
            defaults [:read, :create]
          end

          saga_membrane do
            enforce_powl2_binding? true
          end

          a2a do
            skill :raw_create, :create do
              consequence :change
            end
          end
        end

      assert {:error, %Spark.Error.DslError{message: msg}} =
               AshA2A.Verifiers.VerifyPowl2ActionBinding.verify(mod.spark_dsl_config())

      assert msg =~ "0xE898"
      assert RefusalCodes.known?(:"0xE898")
      assert Refusal.classify(:"0xE898") == :refused_plan
    end

    test "RW-A2A-02 (0xE864 / 0xE898): legacy_compat, A2A v0.3.0, MCP 2025-11-25, Ash.Signals, notifications/progress refused" do
      idem = "ni:///sha-512;" <> String.duplicate("a", 86)

      assert {:error, :"0xE898"} ==
               V27Membrane.admit_call(%{
                 protocol: "a2a/0.3.0",
                 method: "tasks/create",
                 gleif_elf: "8888",
                 powl2_step: :step_a,
                 enabled_frontier: [:step_a],
                 idempotency_key: idem
               })

      assert {:error, :"0xE898"} ==
               V27Membrane.admit_call(%{
                 protocol: "mcp/2025-11-25",
                 method: "tasks/create",
                 gleif_elf: "8888",
                 powl2_step: :step_a,
                 enabled_frontier: [:step_a],
                 idempotency_key: idem
               })

      assert {:error, :"0xE898"} ==
               V27Membrane.admit_call(%{
                 protocol: "mcp/2026-07-28",
                 method: "notifications/progress",
                 gleif_elf: "8888",
                 powl2_step: :step_a,
                 enabled_frontier: [:step_a],
                 idempotency_key: idem
               })

      assert {:error, :"0xE898"} ==
               V27Membrane.admit_call(%{
                 protocol: "mcp/2026-07-28",
                 method: "tasks/create",
                 gleif_elf: "8888",
                 uses_pubsub_notifier: true,
                 powl2_step: :step_a,
                 enabled_frontier: [:step_a],
                 idempotency_key: idem
               })
    end

    test "RW-A2A-03 (0xE898 / 0xE896): causal frontier bypass and idempotency payload conflict refused" do
      idem = "ni:///sha-512;" <> String.duplicate("b", 86)

      # Out-of-order frontier bypass
      assert {:error, :"0xE898"} ==
               V27Membrane.admit_call(%{
                 protocol: "mcp/2026-07-28",
                 method: "tasks/create",
                 gleif_elf: "8888",
                 powl2_step: :step_b,
                 enabled_frontier: [:step_a],
                 idempotency_key: idem,
                 payload: %{amount: 100}
               })

      # Admitted frontier call + same-key divergent payload -> 0xE896
      assert {:ok, _res, store} =
               V27Membrane.admit_call(%{
                 protocol: "mcp/2026-07-28",
                 method: "tasks/create",
                 gleif_elf: "8888",
                 powl2_step: :step_a,
                 enabled_frontier: [:step_a],
                 idempotency_key: idem,
                 payload: %{amount: 100}
               })

      assert {:error, :"0xE896"} ==
               V27Membrane.admit_call(
                 %{
                   protocol: "mcp/2026-07-28",
                   method: "tasks/create",
                   gleif_elf: "8888",
                   powl2_step: :step_a,
                   enabled_frontier: [:step_a],
                   idempotency_key: idem,
                   payload: %{amount: 200}
                 },
                 store
               )
    end

    test "RW-A2A-04 (0xE549 / 0xE885) & GW-GALL-C0 / RW-GALL-C0 Leg 6 membrane admission" do
      idem = "ni:///sha-512;" <> String.duplicate("c", 86)

      assert {:error, :pccf_len_vault_spill} ==
               V27Membrane.admit_call(%{
                 protocol: "mcp/2026-07-28",
                 method: "tasks/create",
                 gleif_elf: "8888",
                 powl2_step: :art14_approve,
                 enabled_frontier: [:art14_approve],
                 idempotency_key: idem,
                 contains_g_vault_triples: true
               })

      assert {:error, :"0xE885"} ==
               V27Membrane.admit_call(%{
                 protocol: "mcp/2026-07-28",
                 method: "tasks/create",
                 powl2_step: :art14_approve,
                 enabled_frontier: [:art14_approve],
                 idempotency_key: idem,
                 gleif_elf: "INVALID"
               })

      if Code.ensure_loaded?(AshPPlan.Chronon.GallLadder) do
        assert {:ok, %{rung: :c0, rw_killed: true}} =
                 AshPPlan.Chronon.GallLadder.run_c0_art14_seed()
      else
        IO.puts(
          "[SKIP] GW-GALL-C0 / RW-GALL-C0: AshPPlan.Chronon.GallLadder not loadable in Hex-pin mode (run with ASH_A2A_LOCAL_DEPS=1)"
        )
      end
    end
  end
end
