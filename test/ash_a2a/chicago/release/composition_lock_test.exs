# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Chicago.Release.CompositionLockTest do
  @moduledoc """
  Qualifies `AshA2A.Chicago.Release.CompositionLock` Chicago style: real
  `build!/1` against this actual repository's own real `mix.lock` and
  `native/hddl_cli/Cargo.toml` -- zero mocks. Assertions are state-based (the
  real returned struct/map fields), never interaction-based.
  """

  use ExUnit.Case, async: true

  alias AshA2A.Chicago.Release.CompositionLock

  describe "schema/0, tracked/0, scope_disclosure/0" do
    test "reports the real §85 schema identity" do
      assert CompositionLock.schema() == "ash_a2a.chicago.release.composition_lock/1"
    end

    test "tracked/0 is the fixed load-bearing package set" do
      assert CompositionLock.tracked() == ~w(ash a2a ekv wasmex rdf)
    end

    test "the scope-disclosure text names autofde-lab as the out-of-scope primary integration court" do
      assert CompositionLock.scope_disclosure() =~ "autofde-lab"
      assert CompositionLock.scope_disclosure() =~ "BOUNDED TO ash_a2a's own"
    end
  end

  describe "build!/1 against this real repo's mix.lock and Cargo.toml" do
    setup do
      %{lock: CompositionLock.build!()}
    end

    defp mix_lock_entries do
      {:%{}, _meta, pairs} =
        Path.join(File.cwd!(), "mix.lock")
        |> File.read!()
        |> Code.string_to_quoted!(emit_warnings: false)

      Map.new(pairs, fn {key, value_ast} ->
        {normalize_lock_key(key), ast_tuple_elements(value_ast)}
      end)
    end

    defp normalize_lock_key(key) when is_atom(key), do: Atom.to_string(key)
    defp normalize_lock_key(key) when is_binary(key), do: key

    defp ast_tuple_elements({:{}, _meta, elements}) when is_list(elements), do: elements
    defp ast_tuple_elements({left, right}), do: [left, right]

    defp mix_lock_has_package?(name) do
      Map.has_key?(mix_lock_entries(), name)
    end

    test "tracked_dependencies pins real {version, checksum} for every tracked package present in mix.lock",
         %{lock: lock} do
      assert Map.keys(lock.tracked_dependencies) |> Enum.sort() ==
               Enum.sort(~w(ash a2a ekv wasmex rdf))

      # Current truth (v26.10.3): `a2a` is in `tracked/0` as a load-bearing
      # name but has NO mix.lock entry -- it is not a Hex dependency of this
      # repo (the A2A protocol types are in-tree under lib/ash_a2a/protocol/,
      # not a package). Only packages actually present in mix.lock can pin a
      # real {version, checksum}; build!/1 honestly reports nil/nil for the
      # rest (pinned explicitly by the mix.lock cross-check test below).
      for package <- ~w(ash a2a) do
        pin = lock.tracked_dependencies[package]

        if mix_lock_has_package?(package) do
          assert is_binary(pin["version"]), "#{package}: #{inspect(pin)}"
          assert is_binary(pin["checksum"]), "#{package}: #{inspect(pin)}"
        else
          assert pin == %{"version" => nil, "checksum" => nil},
                 "#{package}: absent from mix.lock must report nil/nil, got #{inspect(pin)}"
        end
      end
    end

    test "tracked_dependencies matches this repo's real mix.lock read independently via static AST inspection",
         %{lock: lock} do
      raw = mix_lock_entries()

      for package <- ~w(ash a2a ekv wasmex rdf) do
        entry = Map.get(raw, package)
        pin = lock.tracked_dependencies[package]

        case entry do
          nil ->
            assert pin == %{"version" => nil, "checksum" => nil}

          values when is_list(values) ->
            assert pin["version"] == Enum.at(values, 2)
            assert pin["checksum"] == List.last(values)
        end
      end
    end

    test "native_pins reports this real repo's real ferroplan git-rev pin", %{lock: lock} do
      # Expected values are read from the real Cargo.toml, not hard-coded:
      # the pin changes with every reviewed repin (e.g. 29134d7 -> e90928d,
      # ASH_A2A-26922-09), and the invariant under test is that the
      # composition lock's parsed pins MATCH the real manifest bytes.
      expected =
        "native/hddl_cli/Cargo.toml"
        |> File.read!()
        |> then(
          &Regex.scan(~r/(ferroplan(?:-hddl)?)\s*=\s*\{[^}]*rev\s*=\s*"([0-9a-f]{40})"/, &1)
        )
        |> Map.new(fn [_full, name, rev] -> {name, rev} end)

      assert expected["ferroplan"] =~ ~r/\A[0-9a-f]{40}\z/
      assert lock.native_pins["ferroplan"] == expected["ferroplan"]
      assert lock.native_pins["ferroplan-hddl"] == expected["ferroplan-hddl"]
    end

    test "mix_lock_sha256 is a real sha256 over the real mix.lock file, verified independently",
         %{lock: lock} do
      assert Regex.match?(~r/\A[0-9a-f]{64}\z/, lock.mix_lock_sha256)

      independent =
        File.cwd!()
        |> Path.join("mix.lock")
        |> File.read!()
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)

      assert lock.mix_lock_sha256 == independent
    end

    test "scope_disclosure travels with the built document verbatim", %{lock: lock} do
      assert lock.scope_disclosure == CompositionLock.scope_disclosure()
    end
  end

  describe "tracked_dependencies/2 and native_pins/1 record-never-invent on missing input" do
    test "an absent mix.lock yields nil version/checksum for every tracked package, never raises" do
      missing_lock =
        Path.join(
          System.tmp_dir!(),
          "sa2a-composition-lock-missing-#{System.unique_integer([:positive])}.lock"
        )

      pins = CompositionLock.tracked_dependencies(missing_lock, ~w(ash a2a))

      assert pins == %{
               "ash" => %{"version" => nil, "checksum" => nil},
               "a2a" => %{"version" => nil, "checksum" => nil}
             }
    end

    test "a package absent from a real mix.lock yields nil for that package only" do
      pins =
        CompositionLock.tracked_dependencies(
          Path.join(File.cwd!(), "mix.lock"),
          ["ash", "this_package_does_not_exist_in_any_lockfile"]
        )

      assert is_binary(pins["ash"]["version"])

      assert pins["this_package_does_not_exist_in_any_lockfile"] == %{
               "version" => nil,
               "checksum" => nil
             }
    end

    test "an unreadable native manifest yields nil for both ferroplan pins, never raises" do
      missing_manifest =
        Path.join(
          System.tmp_dir!(),
          "sa2a-composition-lock-missing-cargo-#{System.unique_integer([:positive])}.toml"
        )

      assert CompositionLock.native_pins(missing_manifest) == %{
               "ferroplan" => nil,
               "ferroplan-hddl" => nil
             }
    end
  end

  describe "to_map/1" do
    test "produces the §85 JSON-map shape with every field present" do
      map = CompositionLock.build!() |> CompositionLock.to_map()

      assert %{
               "schema" => "ash_a2a.chicago.release.composition_lock/1",
               "tracked_dependencies" => tracked,
               "native_pins" => native,
               "mix_lock_sha256" => mix_sha,
               "scope_disclosure" => disclosure
             } = map

      assert is_map(tracked)
      assert is_map(native)
      assert is_binary(mix_sha)
      assert disclosure =~ "autofde-lab"
    end
  end
end
