# SPDX-FileCopyrightText: 2026 ash_a2a contributors
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.TckAssertScriptTest do
  @moduledoc """
  Court for `scripts/tck_assert.py` (real python3 subprocess, real fixture),
  plus doc/CI/version coherence checks owned by lane W13.
  """
  use ExUnit.Case, async: true

  @script Path.expand("../scripts/tck_assert.py", __DIR__)
  @fixture Path.expand("fixtures/tck/compatibility_sample.json", __DIR__)
  @root Path.expand("..", __DIR__)

  # V2611-530: python3 absence is a loud FAIL, never a silent pass; the TCK
  # expected-failures gate must actually execute.
  defp python do
    System.find_executable("python3") ||
      flunk("[LOUD_SKIP] python3 not on PATH: scripts/tck_assert.py gate not exercised")
  end

  defp run_script(path), do: System.cmd(python(), [@script, path], stderr_to_stdout: true)

  defp tmp_json(map) do
    path = Path.join(System.tmp_dir!(), "w13_tck_#{System.unique_integer([:positive])}.json")
    File.write!(path, Jason.encode!(map))
    on_exit(fn -> File.rm(path) end)
    path
  end

  test "fixture: SHOULD failure and not_tested do not fail; counts printed" do
    {out, status} = run_script(@fixture)
    assert status == 0, out
    assert out =~ "pass=2 fail=1 not_tested=1 skipped=1 manual=1 must_fail=0"
  end

  test "a failed MUST requirement exits 1" do
    path =
      tmp_json(%{"requirements" => [%{"id" => "X", "level" => "MUST", "status" => "FAILED"}]})

    {out, status} = run_script(path)
    assert {status, out =~ "must_fail=1"} == {1, true}
  end

  test "aggregate count schema with MUST failures exits 1, clean exits 0" do
    bad = tmp_json(%{"MUST" => %{"PASS" => 3, "FAILED" => 1}})
    ok = tmp_json(%{"MUST" => %{"PASS" => 3, "FAILED" => 0}, "SHOULD" => %{"FAILED" => 2}})

    {_, bad_status} = run_script(bad)
    {_, ok_status} = run_script(ok)
    assert bad_status == 1
    assert ok_status == 0
  end

  test "unrecognized schema and missing file fail closed (exit 2)" do
    junk = tmp_json(%{"hello" => "world"})

    {_, s1} = run_script(junk)
    {_, s2} = run_script("/nonexistent/compat.json")
    assert s1 == 2
    assert s2 == 2
  end

  describe "expected failures (scripts/tck_expected_failures.json)" do
    @expected Path.expand("../scripts/tck_expected_failures.json", __DIR__)
    @sha "104a7b4ae0d83f65c075e3793e322953a830eaba"

    defp report(statuses) do
      per =
        for {id, status} <- statuses, into: %{} do
          {id, %{"level" => "SHOULD", "status" => status, "errors" => []}}
        end

      tmp_json(%{"summary" => %{}, "per_requirement" => per})
    end

    defp run_expected(path, sha \\ @sha) do
      System.cmd(
        python(),
        [@script, path, "--expected-failures", @expected, "--tck-sha", sha],
        stderr_to_stdout: true
      )
    end

    test "the listed id failing is tolerated; the list names both requirements" do
      {out, status} =
        run_expected(report(%{"HTTP_JSON-SVC-001" => "FAIL", "CARD-DISC-001" => "PASS"}))

      assert status == 0, out
      assert out =~ "expected_fail=1 unexpected_fail=0"

      entry =
        @expected |> File.read!() |> Jason.decode!() |> Map.fetch!("expected_failures") |> hd()

      assert entry["id"] == "HTTP_JSON-SVC-001"
      assert entry["contradicts"] =~ "HTTP_JSON-ERR-001"
    end

    test "an unlisted failure fails, even when the listed one also fails" do
      {out, status} =
        run_expected(report(%{"HTTP_JSON-SVC-001" => "FAIL", "CARD-DISC-001" => "FAIL"}))

      assert status == 1 and out =~ "unexpected failure CARD-DISC-001"
    end

    test "a listed id that starts passing fails so the list cannot rot" do
      {out, status} = run_expected(report(%{"HTTP_JSON-SVC-001" => "PASS"}))
      assert status == 1 and out =~ "no longer fails"
    end

    test "on a TCK commit the entry does not name, the failure is unlisted" do
      {out, status} = run_expected(report(%{"HTTP_JSON-SVC-001" => "FAIL"}), "263b9cfa")
      assert status == 1 and out =~ "unexpected failure HTTP_JSON-SVC-001"
    end
  end

  test "TCK pin: ci.yml single variable is the one tck-suite.md cites" do
    ci = File.read!(Path.join(@root, ".github/workflows/ci.yml"))
    [_, sha] = Regex.run(~r/^\s+TCK_PIN_SHA:\s*"?([0-9a-f]{40})"?/m, ci)
    assert length(Regex.scan(~r/#{sha}/, ci)) == 1, "pin SHA must appear once in ci.yml"
    docs = File.read!(Path.join(@root, "docs/reference/tck-suite.md"))
    assert docs =~ "TCK_PIN_SHA"
    assert docs =~ binary_part(sha, 0, 8)
    refute ci =~ "requirements.txt"
    assert ci =~ "reports/compatibility.json"
    assert ci =~ "jsonrpc,http_json,grpc"
  end

  test "upstream spec release 1.0.1 is stated in conformance docs" do
    conf = File.read!(Path.join(@root, "docs/reference/a2a-v1-conformance.md"))
    claim = File.read!(Path.join(@root, "docs/reference/conformance-claim.md"))
    ready = File.read!(Path.join(@root, "docs/reference/a2a-v1_1-readiness.md"))
    for doc <- [conf, claim, ready], do: assert(doc =~ "v1.0.1")
    refute conf =~ "A2A v1.0.0**"
  end

  test "release version: mix.exs, README, tutorials, spec mapping, CITATION, CHANGELOG agree" do
    mix = File.read!(Path.join(@root, "mix.exs"))
    [_, version] = Regex.run(~r/@version "(\d+\.\d+\.\d+)"/, mix)

    assert File.read!(Path.join(@root, "README.md")) =~ ~s({:ash_a2a, "~> #{version}"})

    assert File.read!(Path.join(@root, "docs/tutorials/getting-started.md")) =~
             ~s("~> #{version}")

    for livemd <- Path.wildcard(Path.join(@root, "documentation/tutorials/*.livemd")) do
      assert File.read!(livemd) =~ ~s({:ash_a2a, "~> #{version}"}), livemd
    end

    assert File.read!(Path.join(@root, "CITATION.cff")) =~ ~s(version: "#{version}")

    assert File.read!(Path.join(@root, "docs/reference/a2a-spec-version-mapping.md")) =~
             "Version: v#{version}"

    changelog = File.read!(Path.join(@root, "CHANGELOG.md"))
    assert changelog =~ "## [#{version}] - "
    assert changelog =~ "## [Unreleased]"
  end

  test "court count claims match the census (files on disk minus exclusions)" do
    Code.ensure_loaded!(Mix.Tasks.AshA2a.V1ConformanceReport)
    listed = Mix.Tasks.AshA2a.V1ConformanceReport.v1_courts()
    excluded = Mix.Tasks.AshA2a.V1ConformanceReport.excluded_v1_files()

    on_disk =
      @root
      |> Path.join("test/ash_a2a_v1_*_test.exs")
      |> Path.wildcard()
      |> Enum.map(&Path.relative_to(&1, @root))

    assert Enum.sort(listed) == Enum.sort(on_disk -- excluded)

    n = length(listed)
    conf = File.read!(Path.join(@root, "docs/reference/a2a-v1-conformance.md"))
    tck = File.read!(Path.join(@root, "docs/reference/tck-suite.md"))
    assert conf =~ "#{n} court files"
    assert tck =~ "Court inventory (#{n} courts)"
  end
end
