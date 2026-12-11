# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.PolicyRatchet do
  @moduledoc false
  # Pure scanners over source strings. Banned tokens are assembled from
  # fragments / the policy file so this file never matches its own scan.

  @doc "Parse simple `[section]` / `key = value` TOML into `%{\"section.key\" => value}`."
  def parse_policy(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> Enum.reduce({"", %{}}, fn line, {section, acc} ->
      line = String.trim(line)

      cond do
        line == "" or String.starts_with?(line, "#") ->
          {section, acc}

        match = Regex.run(~r/^\[([\w.]+)\]$/, line) ->
          {Enum.at(match, 1), acc}

        match = Regex.run(~r/^([\w]+)\s*=\s*(.+)$/, line) ->
          [_, key, raw] = match
          {section, Map.put(acc, section <> "." <> key, parse_value(String.trim(raw)))}

        true ->
          {section, acc}
      end
    end)
    |> elem(1)
  end

  defp parse_value("true"), do: true
  defp parse_value("false"), do: false

  defp parse_value("[" <> _ = raw) do
    ~r/"([^"]*)"/ |> Regex.scan(raw) |> Enum.map(&Enum.at(&1, 1))
  end

  defp parse_value("\"" <> _ = raw), do: raw |> String.trim("\"")

  defp parse_value(raw) do
    case Integer.parse(raw) do
      {n, ""} -> n
      _ -> raw
    end
  end

  @doc "Violations of banned mock libraries, as `{rule, line_no}`."
  def mock_violations(source, libs) do
    erlang_mock = ":" <> "me" <> "ck"

    lib_rules =
      for lib <- libs do
        q = Regex.escape(lib)

        [
          Regex.compile!("\\b(?:us" <> "e|imp" <> "ort|ali" <> "as)\\s+" <> q <> "\\b"),
          Regex.compile!("(?<![\\w.])" <> q <> "\\.[a-z_]")
        ]
      end

    rules = List.flatten(lib_rules) ++ [Regex.compile!(Regex.escape(erlang_mock) <> "\\b")]
    scan(source, :mock, rules)
  end

  @doc "Violations of banned sleep calls, as `{rule, line_no}`."
  def sleep_violations(source, calls) do
    rules = for call <- calls, do: Regex.compile!(Regex.escape(call) <> "\\s*\\(?")
    scan(source, :sleep, rules)
  end

  @doc "Violations of skip tags/options."
  def skip_violations(source) do
    sk = "sk" <> "ip"

    rules = [
      Regex.compile!("@(?:module)?tag\\s+:" <> sk),
      Regex.compile!("\\b" <> sk <> ":")
    ]

    scan(source, :skip, rules)
  end

  @doc "Hand-rolled test doubles: modules whose names carry a banned double marker."
  def double_violations(source, markers) do
    alt = markers |> Enum.map(&Regex.escape/1) |> Enum.join("|")
    scan(source, :double, [Regex.compile!("defmodule\\s+[\\w.]*(?:" <> alt <> ")")])
  end

  @doc "Count of global application-env mutations in the source."
  def env_mutation_count(source) do
    rule = Regex.compile!("Application\\.(?:put" <> "_env|put" <> "_all_env|delete" <> "_env)\\b")
    length(scan(source, :env, [rule]))
  end

  @doc "Violations of the Ash signals ban."
  def signal_violations(source) do
    scan(source, :ash_signal, [Regex.compile!("Ash" <> "\\." <> "Sig" <> "nal")])
  end

  @doc "True when the source has a test whose name contains the witness marker."
  def has_red_witness?(source) do
    Regex.match?(~r/^\s*test\s+"[^"]*red witness/im, source)
  end

  defp scan(source, tag, rules) do
    source
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {line, n} ->
      if Enum.any?(rules, &Regex.match?(&1, line)), do: [{tag, n}], else: []
    end)
  end
end

defmodule AshA2A.Courts.PolicyRatchetCourtTest do
  @moduledoc """
  Court C12: the repo test policy (`test_policy.toml`) is a ratchet.

  Counts, bans (mock libraries, sleep calls, skip tags, Ash signals) and the
  per-court red-witness requirement are enforced over the real file tree. The
  scanners are pure functions over strings, so the red witness feeds them
  violating source text directly.
  """

  use ExUnit.Case, async: true

  alias AshA2A.Courts.PolicyRatchet, as: R

  @root Path.expand("../..", __DIR__)

  defp policy, do: @root |> Path.join("test_policy.toml") |> File.read!() |> R.parse_policy()

  defp test_sources do
    for path <- Path.wildcard(Path.join(@root, "test/**/*.{ex,exs}")), File.regular?(path) do
      {Path.relative_to(path, @root), File.read!(path)}
    end
  end

  defp report(violations_by_file) do
    for {file, vs} <- violations_by_file, vs != [], do: {file, vs}
  end

  test "policy file parses with required keys" do
    p = policy()
    assert is_integer(p["budgets.max_test_files"])
    assert is_list(p["bans.mock_libraries"]) and p["bans.mock_libraries"] != []
    assert is_list(p["bans.sleep_calls"]) and p["bans.sleep_calls"] != []
    assert p["bans.ash_signals"] == true
  end

  test "test file count within max_test_files" do
    max = policy()["budgets.max_test_files"]
    count = length(Path.wildcard(Path.join(@root, "test/**/*_test.exs")))
    assert count <= max, "#{count} test files exceeds max_test_files=#{max}"
  end

  test "no banned mock library references under test/" do
    libs = policy()["bans.mock_libraries"]
    found = report(for {f, src} <- test_sources(), do: {f, R.mock_violations(src, libs)})
    assert found == []
  end

  test "no banned sleep calls under test/" do
    calls = policy()["bans.sleep_calls"]
    found = report(for {f, src} <- test_sources(), do: {f, R.sleep_violations(src, calls)})
    assert found == []
  end

  test "no skip tags under test/" do
    found = report(for {f, src} <- test_sources(), do: {f, R.skip_violations(src)})
    assert found == []
  end

  test "no Ash signal references in lib/ or mix.exs" do
    paths = Path.wildcard(Path.join(@root, "lib/**/*.ex")) ++ [Path.join(@root, "mix.exs")]

    found =
      report(for p <- paths, do: {Path.relative_to(p, @root), R.signal_violations(File.read!(p))})

    assert found == []
  end

  test "every test/courts file has a RED WITNESS test" do
    missing =
      for {f, src} <- test_sources(),
          String.starts_with?(f, "test/courts/"),
          String.ends_with?(f, "_test.exs"),
          not R.has_red_witness?(src),
          do: f

    assert missing == []
  end

  test "no hand-rolled Fake/Stub/Mock/Dummy doubles anywhere under test/" do
    markers = policy()["bans.double_markers"]
    found = report(for {f, src} <- test_sources(), do: {f, R.double_violations(src, markers)})
    assert found == []
  end

  test "global Application env mutations stay within the recorded budget" do
    budget = policy()["budgets.max_global_env_mutations"]
    count = test_sources() |> Enum.map(fn {_f, src} -> R.env_mutation_count(src) end) |> Enum.sum()
    assert count <= budget, "#{count} env mutations exceeds budget #{budget}"
  end

  test "RED WITNESS: scanners report violations on violating source strings" do
    p = policy()
    libs = p["bans.mock_libraries"]
    calls = p["bans.sleep_calls"]
    lib = hd(libs)
    call = hd(calls)

    bad_mock = "defmodule T do\n  " <> "us" <> "e " <> lib <> "\n  " <> lib <> ".expect(:a)\nend\n"
    assert [{:mock, 2}, {:mock, 3}] = R.mock_violations(bad_mock, libs)
    assert [{:mock, 1}] = R.mock_violations(":" <> "me" <> "ck.new(X)", libs)

    assert [{:sleep, 2}] = R.sleep_violations("x = 1\n" <> call <> "(10)\n", calls)

    sk = "sk" <> "ip"
    assert [{:skip, 1}] = R.skip_violations("@tag :" <> sk)
    assert [{:skip, 1}] = R.skip_violations("@moduletag :" <> sk)
    assert [{:skip, 1}] = R.skip_violations("test \"a\", %{" <> sk <> ": true}")

    dbl = "Fa" <> "ke"
    assert [{:double, 1}] = R.double_violations("defmodule X." <> dbl <> "Store do", [dbl])
    assert R.double_violations("defmodule X.RealStore do", [dbl]) == []

    assert R.env_mutation_count("Application." <> "put_" <> "env(:a, :b, 1)\nx = 1\n") == 1
    assert R.env_mutation_count("Application.get_env(:a, :b)") == 0

    assert [{:ash_signal, 1}] = R.signal_violations("use " <> "Ash" <> "." <> "Sig" <> "nal")

    refute R.has_red_witness?("test \"plain\" do\nend\n")
    assert R.has_red_witness?("  test \"x red witness y\" do\n  end\n")

    # clean source yields no violations
    assert R.mock_violations("defmodule Ok do\nend\n", libs) == []
    assert R.sleep_violations("defmodule Ok do\nend\n", calls) == []
    assert R.skip_violations("defmodule Ok do\nend\n") == []
  end
end
