# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.R2rmlCutoverCourtTest do
  @moduledoc """
  Cutover court for moving RDF canonicalization/SPARQL under `AshR2RML`.

    1. PIN PRESERVATION -- the four S12 digests must stay byte-stable through cutover.
    2. PARITY -- `AshR2RML.Graphlaw` (real GraphlawEx pool) yields the same canonical
       N-Quads bytes as `AshA2A.Semantic.CanonicalGraph`. The engine's own digest is a
       `blake3:` content id, a different hash than the S12 SHA-256, so parity is asserted
       on canonical bytes, and the S12 digest is recomputed from the engine's bytes.
    3. mix.exs dependency floors and banned HTTP/SPARQL-client deps (floors landed in
       mix.exs: ash >= 3.38.0, db_connection >= 2.10.3; mix.lock must resolve at/above them).
    4. No direct `SPARQL.` call in lib/ outside chicago fixtures.
  """

  use ExUnit.Case, async: true

  alias AshA2A.Semantic.CanonicalGraph

  @moduletag :r2rml_cutover

  @base "@prefix ex: <http://example.org/> .\nex:a ex:p ex:b .\nex:b ex:p ex:c .\n"
  @reordered "@prefix zz: <http://example.org/> .\nzz:b zz:p zz:c .\nzz:a zz:p zz:b .\n"
  @mutated "@prefix ex: <http://example.org/> .\nex:a ex:p ex:b .\nex:b ex:p ex:ZZZ .\n"
  @blank_b1 "@prefix ex: <http://example.org/> .\nex:a ex:p _:b1 .\n_:b1 ex:p ex:c .\n"
  @blank_zzz9 "@prefix ex: <http://example.org/> .\nex:a ex:p _:zzz9 .\n_:zzz9 ex:p ex:c .\n"

  @digest_base "09be9b797c5854a65e9568cbfeb7a9435e8ce690bb8c67a299ac7e7c3b4e2efa"
  @digest_mutated "dff591ad4525e7884f91a8ddc118890d55c17f1acd1155eaa8e3414ed3a21e34"
  @digest_blank "3c2f833bf34d489b97894abd575e4a8ac8d6b89564ee074ed45492402f278e5c"
  @digest_empty "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

  @root Path.expand("..", __DIR__)

  # Compile-time probe: is AshR2RML (and thus GraphlawEx) loadable at all?
  @r2rml_loaded Code.ensure_loaded?(AshR2RML.Graphlaw)
  @skip_reason if(@r2rml_loaded, do: false, else: "LOUD_SKIP: ash_r2rml not loaded")

  describe "pin preservation (byte-stability guard)" do
    test "the four pinned S12 digests are unchanged" do
      assert {:ok, @digest_base} = CanonicalGraph.canonical_digest(@base)
      assert {:ok, @digest_base} = CanonicalGraph.canonical_digest(@reordered)
      assert {:ok, @digest_mutated} = CanonicalGraph.canonical_digest(@mutated)
      assert {:ok, @digest_blank} = CanonicalGraph.canonical_digest(@blank_b1)
      assert {:ok, @digest_blank} = CanonicalGraph.canonical_digest(@blank_zzz9)
      assert {:ok, @digest_empty} = CanonicalGraph.canonical_digest("")
    end
  end

  describe "AshR2RML.Graphlaw parity with CanonicalGraph" do
    @describetag skip: @skip_reason

    for {name, ttl} <- [base: @base, mutated: @mutated, blank: @blank_b1] do
      @ttl ttl
      test "canonical N-Quads bytes agree for #{name}" do
        assert_graphlaw_available!()
        {:ok, graph} = CanonicalGraph.parse(@ttl)
        {:ok, expected} = CanonicalGraph.canonical_nquads(graph)

        # Hand the engine the NON-canonical N-Quads (original blank labels, unsorted
        # by canonical order) so it must do the canonicalization itself.
        raw = RDF.NQuads.write_string!(graph)

        assert {:ok, actual} = AshR2RML.Graphlaw.graph_canonicalize(raw)
        assert actual == expected

        # And the S12 SHA-256 digest recomputed over the engine's bytes is the pin.
        assert {:ok, digest} = CanonicalGraph.canonical_digest(@ttl)
        assert digest == :sha256 |> :crypto.hash(actual) |> Base.encode16(case: :lower)
      end
    end

    test "blank-node relabeling yields identical engine bytes" do
      assert_graphlaw_available!()
      {:ok, a} = CanonicalGraph.parse(@blank_b1)
      {:ok, b} = CanonicalGraph.parse(@blank_zzz9)

      assert {:ok, ca} = AshR2RML.Graphlaw.graph_canonicalize(RDF.NQuads.write_string!(a))
      assert {:ok, cb} = AshR2RML.Graphlaw.graph_canonicalize(RDF.NQuads.write_string!(b))
      assert ca == cb
    end
  end

  describe "mix.exs dependency law (floors landed; mix.lock must resolve at/above them)" do
    test "ash >= 3.38.0" do
      req = dep_requirement!(:ash)
      assert Version.match?("3.38.0", req), "ash requirement #{req} admits no 3.38.0"
      refute Version.match?("3.37.99", req), "ash floor below 3.38.0: #{req}"
    end

    test "db_connection >= 2.10.3" do
      req = dep_requirement!(:db_connection)
      assert Version.match?("2.10.3", req), "db_connection requirement #{req} admits no 2.10.3"
      refute Version.match?("2.10.2", req), "db_connection floor below 2.10.3: #{req}"
    end

    test "no :tesla / :hackney / :sparql_client dependency" do
      deps = mix_exs_code()

      for banned <- [:tesla, :hackney, :sparql_client] do
        refute Regex.match?(~r/\{\s*:#{banned}\s*,/, deps), "mix.exs declares :#{banned}"
      end
    end
  end

  describe "lib/ SPARQL boundary" do
    test "no direct SPARQL.* call outside chicago fixtures (only via AshR2RML)" do
      offenders =
        @root
        |> Path.join("lib/**/*.ex")
        |> Path.wildcard()
        |> Enum.reject(&(&1 =~ "chicago"))
        |> Enum.flat_map(fn file ->
          file
          |> File.stream!()
          |> Stream.with_index(1)
          |> Enum.flat_map(fn {line, n} ->
            code = line |> String.split("#", parts: 2) |> hd()

            if Regex.match?(~r/(?<![A-Za-z0-9_.])SPARQL\.[A-Za-z]/, code),
              do: ["#{Path.relative_to(file, @root)}:#{n}: #{String.trim(line)}"],
              else: []
          end)
        end)

      assert offenders == []
    end
  end

  defp assert_graphlaw_available! do
    available =
      try do
        AshR2RML.Graphlaw.available?()
      catch
        _, _ -> false
      end

    if not available do
      flunk(
        "LOUD_SKIP: GraphlawEx.Pool has no live member (start :ash_r2rml and set " <>
          "GRAPHLAW_WASM_PATH or run mix graphlaw_ex.fetch); parity NOT verified"
      )
    end
  end

  defp mix_exs_code do
    @root
    |> Path.join("mix.exs")
    |> File.read!()
    |> String.split("\n")
    |> Enum.map_join("\n", fn line -> line |> String.split("#", parts: 2) |> hd() end)
  end

  defp dep_requirement!(name) do
    code = mix_exs_code()

    case Regex.run(~r/\{\s*:#{name}\s*,\s*"([^"]+)"/, code) do
      [_, req] -> req
      nil -> flunk("mix.exs does not declare {:#{name}, \"<requirement>\"}")
    end
  end
end
